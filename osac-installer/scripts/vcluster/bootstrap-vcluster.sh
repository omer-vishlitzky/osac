#!/usr/bin/env bash
# bootstrap-vcluster.sh -- prepare the inside of one run's vcluster for the
# OSAC install.
#
# Everything the osac chart needs inside the vcluster before `make
# install-osac` can run:
#   - the osac and osac-kafka namespaces (the release namespace and the one
#     the metering pods' initContainers read Kafka secrets from);
#   - the ClusterRoleBinding that maps system:admin, the user the E2E
#     suites act as, to cluster-admin inside the vcluster;
#   - cert-manager, at the version the installer itself pins, so the chart
#     can issue the database client certificates;
#   - the shared CI certificate authority (secret default-ca plus the
#     default-ca ClusterIssuer), the shared CA bundle ConfigMap and the
#     openshift-service-ca.crt ConfigMap copied from the outer cluster --
#     the syncer rewrites the SA-volume projection name, so that ConfigMap
#     must exist in the vcluster before the install's first hook pod;
#   - the AAP admin password the osac-aap subchart's jobs read;
#   - the <run>-aap ServiceAccount, its cluster-admin binding and its
#     one-year token (vcluster Secret plus $VCLUSTER_OUT_DIR/aap-token),
#     which the shared AAP uses to launch the run's job pods inside the
#     vcluster and which the sibling aap-org.sh reads from the output dir.
#
# Usage:
#   KUBECONFIG=<vcluster kubeconfig> \
#   REMOTE_KUBECONFIG=<outer kubeconfig> \
#       bootstrap-vcluster.sh create <run>
#       bootstrap-vcluster.sh delete <run>
#
# Environment:
#   KUBECONFIG         kubeconfig of the run's vcluster (required; defaults
#                      to $VCLUSTER_OUT_DIR/kubeconfig, where
#                      vcluster-runtime.sh writes it)
#   REMOTE_KUBECONFIG  kubeconfig of the outer cluster (required for create;
#                      the shared CA, CA bundle, service CA and AAP admin
#                      password are copied from it)
#   VCLUSTER_OUT_DIR   where aap-token is written (default:
#                      <osac-installer>/.vcluster-runs/<run>)
#   AAP_INSTANCE       shared AAP instance name (default: osac-aap); the
#                      outer <AAP_INSTANCE>-admin-password secret is copied
#                      into the vcluster under the same name
#   AAP_NAMESPACE      outer namespace of the shared AAP (default: osac)
#
# The run name must be 1-12 lowercase letters and digits, with no '-'.
# `create` fails loudly on the first missing input. `delete` removes only
# the cluster-scoped RBAC and the token Secret: namespace contents die
# with the vcluster, and delete-cluster may already have run, so NotFound
# and unreachable-cluster outcomes are success/warning there.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
INSTALLER_DIR="$(CDPATH= cd -- "${SCRIPT_DIR}/../.." >/dev/null && pwd)"
# shellcheck source=../lib.sh
source "${SCRIPT_DIR}/../lib.sh"

# ── Logging (stderr only, kind-runtime style) ────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; }

die() {
    err "$*"
    exit 1
}

usage() {
    cat >&2 <<EOF
Usage:
  KUBECONFIG=<vcluster kubeconfig> REMOTE_KUBECONFIG=<outer kubeconfig> \
      $0 create <run>
  KUBECONFIG=<vcluster kubeconfig> $0 delete <run>

The run name must be 1-12 lowercase letters and digits, with no '-'.
EOF
}

# ── Constants ────────────────────────────────────────────────────────────────
# cert-manager version matching the installer's pinned dependency
# (install-infra's osac-deps). Bump both together.
CERT_MANAGER_VERSION="v1.20.0"
CERT_MANAGER_CHART="oci://quay.io/jetstack/charts/cert-manager"

# Outer-cluster namespaces, fixed by `make install-infra PLATFORM=openshift
# PROFILE=vmaas-ci NS=osac`: the shared CI certificate authority lives in
# cert-manager, the CA bundle, the service CA and the shared AAP in osac.
OUTER_CERT_MANAGER_NAMESPACE="cert-manager"
OUTER_OSAC_NAMESPACE="osac"
AAP_INSTANCE="${AAP_INSTANCE:-osac-aap}"
AAP_NAMESPACE="${AAP_NAMESPACE:-osac}"

# Destination namespaces inside the vcluster: osac is the release namespace
# the printed make command installs into, osac-kafka holds the metering
# Kafka secrets the metering pods' initContainers read by local API.
VCLUSTER_OSAC_NAMESPACE="osac"
VCLUSTER_KAFKA_NAMESPACE="osac-kafka"

# One year, the duration the verified lab artifact validated for the AAP
# service account token.
AAP_TOKEN_DURATION="8760h"

# ── Arguments ────────────────────────────────────────────────────────────────
RUN=""

parse_args() {
    if [[ "${1:-}" != "create" && "${1:-}" != "delete" ]]; then
        usage
        exit 2
    fi
    COMMAND="$1"
    shift
    if [[ $# -ne 1 ]]; then
        usage
        exit 2
    fi
    RUN="$1"
    [[ "${RUN}" =~ ^[a-z0-9]{1,12}$ ]] \
        || die "Run name '${RUN}' must be 1-12 lowercase letters and digits, with no '-'."
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"
    # The vcluster kubeconfig defaults to the file vcluster-runtime.sh
    # writes for this run; every kubectl call passes it explicitly anyway.
    KUBECONFIG="${KUBECONFIG:-${VCLUSTER_OUT_DIR}/kubeconfig}"
}

require_create_env() {
    [[ -n "${REMOTE_KUBECONFIG:-}" ]] \
        || die "REMOTE_KUBECONFIG is required: point it at the outer cluster's kubeconfig."
    [[ -f "${REMOTE_KUBECONFIG}" ]] \
        || die "REMOTE_KUBECONFIG (${REMOTE_KUBECONFIG}) is not a file."
    [[ -f "${KUBECONFIG}" ]] \
        || die "The vcluster kubeconfig ${KUBECONFIG} is not a file. Did vcluster-runtime.sh create-cluster ${RUN} run?"
}

# ── Helpers ──────────────────────────────────────────────────────────────────
# Both kubeconfigs are passed explicitly on every call so the two clusters
# can never be confused; the outer one reads, the vcluster one writes.
outer_kubectl() {
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" "$@"
}

vc_kubectl() {
    kubectl --kubeconfig "${KUBECONFIG}" "$@"
}

# Print one data key of an outer secret, base64-encoded as the API returns
# it. Fails loudly when the secret is missing.
read_outer_secret_key() {
    local namespace="$1" secret_name="$2" key="$3"
    outer_kubectl -n "${namespace}" get secret "${secret_name}" \
        -o jsonpath="{.data.${key//./\\.}}"
}

# Copy every data key of an outer secret into a vcluster namespace under a
# given name, through files in WORK_DIR (never through argv or logs beyond
# the key names).
copy_secret_verbatim() {
    local source_namespace="$1" source_secret="$2" destination_namespace="$3" destination_secret="$4"
    local keys key key_file
    local -a create_args=()
    # The go-template must reach kubectl unexpanded, hence the single quotes.
    # shellcheck disable=SC2016
    keys="$(outer_kubectl -n "${source_namespace}" get secret "${source_secret}" \
        -o go-template='{{range $key, $value := .data}}{{$key}} {{end}}')" \
        || die "Secret ${source_secret} is missing in namespace ${source_namespace} of the outer cluster."
    [[ -n "${keys}" ]] || die "Secret ${source_secret} in ${source_namespace} has no data keys."
    local -a key_list
    read -r -a key_list <<<"${keys}"
    for key in "${key_list[@]}"; do
        key_file="${WORK_DIR}/${source_secret}.${key}"
        read_outer_secret_key "${source_namespace}" "${source_secret}" "${key}" \
            | base64 -d >"${key_file}" \
            || die "Key '${key}' of secret ${source_secret} in ${source_namespace} is not valid base64."
        [[ -s "${key_file}" ]] \
            || die "Key '${key}' of secret ${source_secret} in ${source_namespace} is empty."
        create_args+=(--from-file="${key}=${key_file}")
    done
    vc_kubectl -n "${destination_namespace}" create secret generic "${destination_secret}" \
        "${create_args[@]}" --dry-run=client -o yaml \
        | vc_kubectl -n "${destination_namespace}" apply -f -
    log "Created secret ${destination_secret} in vcluster namespace ${destination_namespace}."
}

# Copy one key of an outer ConfigMap into a vcluster ConfigMap.
copy_configmap_key() {
    local source_namespace="$1" source_configmap="$2" key="$3" \
        destination_namespace="$4" destination_configmap="$5"
    local value_file="${WORK_DIR}/${source_configmap}.${key}"
    outer_kubectl -n "${source_namespace}" get configmap "${source_configmap}" \
        -o jsonpath="{.data.${key//./\\.}}" >"${value_file}" \
        || die "ConfigMap ${source_configmap} is missing in namespace ${source_namespace} of the outer cluster."
    [[ -s "${value_file}" ]] \
        || die "Key '${key}' of ConfigMap ${source_configmap} in ${source_namespace} is empty."
    vc_kubectl -n "${destination_namespace}" create configmap "${destination_configmap}" \
        --from-file="${key}=${value_file}" --dry-run=client -o yaml \
        | vc_kubectl -n "${destination_namespace}" apply -f -
    log "Created configmap ${destination_configmap} in vcluster namespace ${destination_namespace}."
}

# ── create steps ─────────────────────────────────────────────────────────────
create_namespaces() {
    local namespace
    for namespace in "${VCLUSTER_OSAC_NAMESPACE}" "${VCLUSTER_KAFKA_NAMESPACE}"; do
        vc_kubectl create namespace "${namespace}" --dry-run=client -o yaml \
            | vc_kubectl -n "${namespace}" apply -f -
    done
    log "Namespaces ${VCLUSTER_OSAC_NAMESPACE} and ${VCLUSTER_KAFKA_NAMESPACE} exist in the vcluster."
}

bind_system_admin() {
    # The E2E suites act as system:admin, OpenShift's admin user. A vcluster
    # has no such user, so bind it to cluster-admin there.
    vc_kubectl create clusterrolebinding osac-e2e-system-admin \
        --clusterrole=cluster-admin --user=system:admin \
        --dry-run=client -o yaml \
        | vc_kubectl apply -f -
    log "Bound system:admin to cluster-admin in the vcluster."
}

install_cert_manager() {
    helm upgrade --install cert-manager "${CERT_MANAGER_CHART}" \
        --version "${CERT_MANAGER_VERSION}" \
        --kubeconfig "${KUBECONFIG}" \
        --namespace cert-manager --create-namespace \
        --set crds.enabled=true --wait --timeout 5m
    log "cert-manager ${CERT_MANAGER_VERSION} is installed in the vcluster."
}

copy_certificate_authority() {
    # The CI certificate authority the osac chart issues the database client
    # certificates from (its Certificate objects in workload-db-secrets). The
    # outer copy is secret default-ca in cert-manager, created by the
    # osac-infra chart's ca-issuer template. The copy lands in the vcluster's
    # cert-manager namespace — the namespace cert-manager reads ClusterIssuer
    # CA secrets from (verified in the POC; a copy into the release namespace
    # leaves the issuer NotReady).
    copy_secret_verbatim "${OUTER_CERT_MANAGER_NAMESPACE}" default-ca \
        cert-manager default-ca

    vc_kubectl apply -f - <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: default-ca
spec:
  ca:
    secretName: default-ca
EOF

    # Prove the issuer can actually sign with the copied CA before OSAC
    # depends on it.
    vc_kubectl wait --for=condition=Ready clusterissuer/default-ca \
        --timeout=120s
    log "ClusterIssuer default-ca is Ready in the vcluster."
}

create_aap_service_account() {
    # The shared AAP launches the run's job pods inside the vcluster as this
    # service account. aap-org.sh reads the token from
    # $VCLUSTER_OUT_DIR/aap-token and registers it as the run's AAP
    # credential, so a token that cannot be minted is fatal.
    vc_kubectl -n "${VCLUSTER_OSAC_NAMESPACE}" create serviceaccount "${RUN}-aap" \
        --dry-run=client -o yaml \
        | vc_kubectl -n "${VCLUSTER_OSAC_NAMESPACE}" apply -f -

    vc_kubectl create clusterrolebinding "${RUN}-aap" \
        --clusterrole=cluster-admin \
        --serviceaccount="${VCLUSTER_OSAC_NAMESPACE}:${RUN}-aap" \
        --dry-run=client -o yaml \
        | vc_kubectl apply -f -

    local aap_token
    aap_token="$(vc_kubectl -n "${VCLUSTER_OSAC_NAMESPACE}" create token "${RUN}-aap" \
        --duration "${AAP_TOKEN_DURATION}")" \
        || die "Could not mint a ${AAP_TOKEN_DURATION} token for service account ${RUN}-aap in the vcluster."
    [[ -n "${aap_token}" ]] \
        || die "kubectl create token for ${RUN}-aap returned an empty token."

    vc_kubectl -n "${VCLUSTER_OSAC_NAMESPACE}" create secret generic "${RUN}-aap-vcluster-token" \
        --from-literal="token=${aap_token}" --dry-run=client -o yaml \
        | vc_kubectl -n "${VCLUSTER_OSAC_NAMESPACE}" apply -f -

    mkdir -p "${VCLUSTER_OUT_DIR}"
    # Secret-bearing file: mode 600, and the token is never echoed.
    (umask 077 && printf '%s' "${aap_token}" >"${VCLUSTER_OUT_DIR}/aap-token")
    chmod 600 "${VCLUSTER_OUT_DIR}/aap-token"
    log "ServiceAccount ${RUN}-aap and its token are ready (token file: ${VCLUSTER_OUT_DIR}/aap-token)."
}

cmd_create() {
    require_create_env
    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf -- "${WORK_DIR}"' EXIT

    create_namespaces
    bind_system_admin
    install_cert_manager
    copy_certificate_authority
    copy_configmap_key "${OUTER_OSAC_NAMESPACE}" ca-bundle bundle.pem \
        "${VCLUSTER_OSAC_NAMESPACE}" ca-bundle
    # OpenShift injects an openshift-service-ca.crt projection into every
    # pod's service-account volume; the syncer rewrites the referenced
    # ConfigMap name on the host copy, so the vcluster must have the same
    # ConfigMap or every AAP job pod stays in ContainerCreating. It must
    # exist BEFORE the install: the install's hooks are the first pods that
    # need it.
    copy_configmap_key "${OUTER_OSAC_NAMESPACE}" openshift-service-ca.crt service-ca.crt \
        "${VCLUSTER_OSAC_NAMESPACE}" openshift-service-ca.crt
    copy_secret_verbatim "${AAP_NAMESPACE}" "${AAP_INSTANCE}-admin-password" \
        "${VCLUSTER_OSAC_NAMESPACE}" "${AAP_INSTANCE}-admin-password"
    create_aap_service_account
    log "vcluster bootstrap for run ${RUN} is complete."
}

# ── delete ───────────────────────────────────────────────────────────────────
# Remove only the objects that outlive nothing else: the two
# ClusterRoleBindings, the ServiceAccount and the token Secret. Namespace
# contents die with the vcluster, and vcluster-run.sh down calls
# delete-cluster first, so the vcluster API may already be gone: NotFound
# counts as success and an unreachable API as a warning, never a failure.
vc_delete_best_effort() {
    local resource="$1" name="$2" namespace="${3:-}"
    local -a ns_args=()
    [[ -n "${namespace}" ]] && ns_args=(-n "${namespace}")
    local output
    if output="$(vc_kubectl "${ns_args[@]+"${ns_args[@]}"}" delete "${resource}" "${name}" 2>&1)"; then
        log "Deleted ${resource} ${name} from the vcluster."
        return 0
    fi
    case "${output}" in
        *"NotFound"*)
            log "${resource} ${name} is already gone."
            ;;
        *"Unable to connect"*|*"refused"*|*"no such host"*|*"i/o timeout"*|*"context deadline"*)
            warn "Could not delete ${resource} ${name}: the vcluster is unreachable (delete-cluster may have run first)."
            ;;
        *)
            warn "Could not delete ${resource} ${name}: ${output}"
            ;;
    esac
    return 0
}

cmd_delete() {
    if [[ ! -f "${KUBECONFIG:-}" ]]; then
        warn "The vcluster kubeconfig ${KUBECONFIG:-<unset>} is not a file; nothing to delete inside the vcluster."
        return 0
    fi
    vc_delete_best_effort clusterrolebinding osac-e2e-system-admin
    vc_delete_best_effort clusterrolebinding "${RUN}-aap"
    vc_delete_best_effort serviceaccount "${RUN}-aap" "${VCLUSTER_OSAC_NAMESPACE}"
    vc_delete_best_effort secret "${RUN}-aap-vcluster-token" "${VCLUSTER_OSAC_NAMESPACE}"
    log "vcluster bootstrap cleanup for run ${RUN} is complete."
}

# ── Dispatch ─────────────────────────────────────────────────────────────────
# COMMAND and VCLUSTER_OUT_DIR are set in parse_args from the arguments and
# the environment; pre-declaring them here would clobber the caller's
# exported values with empty strings.
parse_args "$@"
case "${COMMAND}" in
    create) cmd_create ;;
    delete) cmd_delete ;;
esac
