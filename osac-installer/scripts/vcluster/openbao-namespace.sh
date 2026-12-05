#!/usr/bin/env bash
# openbao-namespace.sh -- create or delete one vcluster E2E run's
# namespace in the shared outer OpenBao (OSAC-8709).
#
# A run's slice of the shared OpenBao is a namespace named after the run,
# holding the JWT auth mount, the lifecycle policy and the JWT auth
# config/role that trust the run's Keycloak realm. Without them the
# fulfillment service cannot provision a tenant's OpenBao namespace.
#
# An OpenBao namespace is internal state of the shared pod, not a
# Kubernetes object, so every command runs inside the pod (namespace
# osac-infra, container server) through the `bao` CLI, and the root
# token is parsed from the pod's bootstrap file by a shell pipeline
# entirely within the exec: it never reaches this runner, a command
# line or a log.
#
# Usage:
#   openbao-namespace.sh create <run>
#   openbao-namespace.sh delete <run>
#
# Environment:
#   REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
#   CLUSTER_DOMAIN     the outer cluster's ingress domain (required,
#                      create: builds the run's Keycloak issuer URL)
#   VCLUSTER_OUT_DIR   the run's output directory (default:
#                      <osac-installer>/.vcluster-runs/<run>)
#
# The run name is 1-12 lowercase letters and digits, with no '-': the
# OpenBao namespace and the JWT role references are named after it.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
INSTALLER_DIR="$(cd -- "${SCRIPT_DIR}/../.." >/dev/null && pwd)"
# shellcheck source=../lib.sh
source "${SCRIPT_DIR}/../lib.sh"

# ── Logging (stderr only) ─────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; }
info() { echo -e "${BLUE}[i]${NC} $*" >&2; }

die() { err "$*"; exit 1; }

# ── Constants ─────────────────────────────────────────────────────────
# The shared OpenBao, deployed by make install-infra on the outer
# cluster. Its pods carry app=openbao, the Vault-compatible `bao` CLI
# runs in the `server` container, the root token sits in the bootstrap
# file the chart writes into the pod, and the CA bundle that signs the
# Keycloak route is mounted next to it.
OPENBAO_NAMESPACE="osac-infra"
OPENBAO_POD_SELECTOR="app=openbao"
OPENBAO_CONTAINER="server"
OPENBAO_BOOTSTRAP_FILE="/vault/data/bootstrap.json"
OPENBAO_CA_BUNDLE_FILE="/vault/ca/bundle.pem"
# The auth mount path and the policy/role names the fulfillment
# service's OpenBao client expects (fulfillment-service internal/vault).
OPENBAO_AUTH_PATH="jwt"
OPENBAO_POLICY="lifecycle"
OPENBAO_ROLE="lifecycle"
OPENBAO_BOUND_AUDIENCE="osac-api"
OPENBAO_TOKEN_TTL="1h"

# ── Arguments and globals ─────────────────────────────────────────────
ACTION=""
RUN=""
# VCLUSTER_OUT_DIR intentionally has no initializer: an empty assignment
# here would clobber the caller's environment value.
OPENBAO_POD=""

usage() {
    cat <<EOF
Usage:
  openbao-namespace.sh create <run>
  openbao-namespace.sh delete <run>

Environment:
  REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
  CLUSTER_DOMAIN     the outer cluster's ingress domain (required, create)
  VCLUSTER_OUT_DIR   the run's output directory (default:
                     <osac-installer>/.vcluster-runs/<run>)
EOF
}

parse_arguments() {
    [[ $# -eq 2 ]] || { usage >&2; die "Exactly two arguments are required: $(basename "$0") <create|delete> <run>."; }
    ACTION="$1"
    RUN="$2"
    case "${ACTION}" in
        create|delete) ;;
        *) die "Unknown action '${ACTION}': use create or delete." ;;
    esac
    [[ "${RUN}" =~ ^[a-z0-9]{1,12}$ ]] \
        || die "Run name '${RUN}' must be 1-12 lowercase letters and digits, with no '-'."
}

require_environment() {
    : "${REMOTE_KUBECONFIG:?ERROR: REMOTE_KUBECONFIG (the outer cluster kubeconfig) is required}"
    [[ -f "${REMOTE_KUBECONFIG}" ]] \
        || die "REMOTE_KUBECONFIG (${REMOTE_KUBECONFIG}) is not a file."
    if [[ "${ACTION}" == "create" ]]; then
        : "${CLUSTER_DOMAIN:?ERROR: CLUSTER_DOMAIN (the ingress domain of the outer cluster) is required}"
    fi
}

# ── Pod discovery and exec ────────────────────────────────────────────
# Find the shared OpenBao pod: the running one (the shared deployment
# has a single server pod; a not-yet-ready one cannot serve `bao`).
find_openbao_pod() {
    OPENBAO_POD="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${OPENBAO_NAMESPACE}" \
        get pods --selector "${OPENBAO_POD_SELECTOR}" --field-selector status.phase=Running \
        -o go-template='{{range .items}}{{.metadata.name}}{{"\n"}}{{end}}' \
        | sed '/^$/d' | head -n 1)" \
        || die "Cannot list OpenBao pods (${OPENBAO_POD_SELECTOR}) in namespace ${OPENBAO_NAMESPACE}."
    [[ -n "${OPENBAO_POD}" ]] \
        || die "No running pod matches ${OPENBAO_POD_SELECTOR} in namespace ${OPENBAO_NAMESPACE}. Is the shared OpenBao installed on the outer cluster?"
    log "Using OpenBao pod ${OPENBAO_POD} in namespace ${OPENBAO_NAMESPACE}."
}

# Run a shell script inside the OpenBao pod. The arguments after the
# script reach it as positional parameters; the script itself arrives on
# stdin (kubectl exec -i). Everything the script does -- including
# parsing the root token out of the bootstrap file -- happens inside the
# pod.
openbao_exec() {
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${OPENBAO_NAMESPACE}" \
        exec -i "${OPENBAO_POD}" --container "${OPENBAO_CONTAINER}" -- sh -s "$@"
}

# ── Create ────────────────────────────────────────────────────────────
# Wire the run's OpenBao namespace: create it when absent, enable JWT
# auth at path jwt (verified by type: a tolerated "already exists" is
# not enough), write the lifecycle policy, and point the JWT auth at the
# run's Keycloak realm with the role the fulfillment service logs in
# through. "Already exists" is tolerated only where a re-run legitimately
# finds its own earlier output (the namespace and the auth mount);
# anything unexpected fails.
create_namespace() {
    openbao_exec "${RUN}" \
        "https://keycloak-keycloak.${CLUSTER_DOMAIN}/realms/${RUN}" \
        "${OPENBAO_BOOTSTRAP_FILE}" \
        "${OPENBAO_CA_BUNDLE_FILE}" \
        "${OPENBAO_AUTH_PATH}" \
        "${OPENBAO_POLICY}" \
        "${OPENBAO_ROLE}" \
        "${OPENBAO_BOUND_AUDIENCE}" \
        "${OPENBAO_TOKEN_TTL}" <<'BAOEOF' >&2 \
        || die "OpenBao wiring for ${RUN} failed inside pod ${OPENBAO_POD} (namespace ${OPENBAO_NAMESPACE}); see the error above."
set -e

RUN="$1"
ISSUER="$2"
BOOTSTRAP_FILE="$3"
CA_BUNDLE_FILE="$4"
AUTH_PATH="$5"
POLICY_NAME="$6"
ROLE_NAME="$7"
AUDIENCE="$8"
TOKEN_TTL="$9"

export BAO_ADDR=https://127.0.0.1:8200
export BAO_SKIP_VERIFY=true

[ -r "${BOOTSTRAP_FILE}" ] || { echo "missing ${BOOTSTRAP_FILE} in the OpenBao pod" >&2; exit 1; }
[ -r "${CA_BUNDLE_FILE}" ] || { echo "missing ${CA_BUNDLE_FILE} in the OpenBao pod" >&2; exit 1; }

# The root token stays inside the pod: it is parsed from the bootstrap
# file and exported only for the bao calls below.
BAO_TOKEN="$(sed -n 's/.*"root_token": *"\([^"]*\)".*/\1/p' "${BOOTSTRAP_FILE}")"
[ -n "${BAO_TOKEN}" ] || { echo "no root_token in ${BOOTSTRAP_FILE}" >&2; exit 1; }
export BAO_TOKEN

# Namespace: create when absent. The list output includes a header and
# entries carry a trailing slash, so the check matches the bare name.
if bao namespace list 2>/dev/null | sed 's:/$::' | grep -qx "${RUN}"; then
    echo "OpenBao namespace ${RUN} already exists."
else
    bao namespace create "${RUN}"
    bao namespace list | sed 's:/$::' | grep -qx "${RUN}" \
        || { echo "namespace ${RUN} did not appear after creation" >&2; exit 1; }
fi

# JWT auth at path jwt, verified by type.
if bao auth list -namespace="${RUN}" 2>/dev/null | grep -q "^${AUTH_PATH}/"; then
    echo "JWT auth already enabled at ${AUTH_PATH} in namespace ${RUN}."
else
    bao auth enable -namespace="${RUN}" -path="${AUTH_PATH}" jwt
fi
bao read -namespace="${RUN}" -format=json "sys/auth/${AUTH_PATH}" \
    | grep -Eq '"type"[[:space:]]*:[[:space:]]*"jwt"' \
    || { echo "auth mount ${AUTH_PATH} in namespace ${RUN} is not of type jwt" >&2; exit 1; }

# The lifecycle policy the fulfillment service's OpenBao client uses.
POLICY_FILE=/tmp/lifecycle-policy.hcl
cat > "${POLICY_FILE}" <<'POLICY'
path "sys/namespaces/*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "sys/namespaces" { capabilities = ["list"] }
path "+/sys/mounts/*" { capabilities = ["create", "read", "update", "delete", "sudo"] }
path "+/sys/mounts" { capabilities = ["read", "list"] }
path "+/sys/policies/*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "+/sys/auth/*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
path "+/auth/*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }
POLICY
bao policy write -namespace="${RUN}" "${POLICY_NAME}" "${POLICY_FILE}" >/dev/null
rm -f "${POLICY_FILE}"

# The JWT auth trusts the run's realm; the role binds the audience the
# fulfillment service requests. The CA bundle is the one mounted in the
# pod, which signs the Keycloak route's certificate.
bao write -namespace="${RUN}" "auth/${AUTH_PATH}/config" \
    oidc_discovery_url="${ISSUER}" \
    oidc_discovery_ca_pem=@"${CA_BUNDLE_FILE}" \
    default_role="${POLICY_NAME}" >/dev/null
bao write -namespace="${RUN}" "auth/${AUTH_PATH}/role/${ROLE_NAME}" \
    role_type=jwt \
    bound_audiences="${AUDIENCE}" \
    user_claim=sub \
    policies="${POLICY_NAME}" \
    token_ttl="${TOKEN_TTL}" >/dev/null
echo "Configured JWT auth for issuer ${ISSUER} with role ${ROLE_NAME} in namespace ${RUN}."
BAOEOF
    log "OpenBao share for run ${RUN} is ready (namespace ${RUN})."
}

# ── Delete ────────────────────────────────────────────────────────────
# Exit 0 when the run's namespace is absent from the shared OpenBao, 1
# when it is still listed. Any other failure (pod unreachable, listing
# error) fails the delete: a namespace left behind keeps the run's
# secrets and auth mounts in the shared store. The root token is parsed
# inside the pod, exactly like in the create phase.
openbao_namespace_absent() {
    local rc=0
    openbao_exec "${RUN}" "${OPENBAO_BOOTSTRAP_FILE}" <<'BAOEOF' >&2 || rc=$?
set -e

RUN="$1"
BOOTSTRAP_FILE="$2"

export BAO_ADDR=https://127.0.0.1:8200
export BAO_SKIP_VERIFY=true

[ -r "${BOOTSTRAP_FILE}" ] || { echo "missing ${BOOTSTRAP_FILE} in the OpenBao pod" >&2; exit 1; }
BAO_TOKEN="$(sed -n 's/.*"root_token": *"\([^"]*\)".*/\1/p' "${BOOTSTRAP_FILE}")"
[ -n "${BAO_TOKEN}" ] || { echo "no root_token in ${BOOTSTRAP_FILE}" >&2; exit 1; }
export BAO_TOKEN

rc=0
out="$(bao namespace list 2>&1)" || rc=$?
if [ "${rc}" -ne 0 ]; then
    # bao exits 2 both on an error and when no namespace exists at all;
    # only the latter means absent.
    case "${out}" in *"No namespaces found"*) exit 0 ;; esac
    printf '%s\n' "${out}" >&2
    echo "cannot list OpenBao namespaces" >&2
    exit 1
fi
if printf '%s\n' "${out}" | sed 's:/$::' | grep -qx "${RUN}"; then
    exit 1
fi
exit 0
BAOEOF
    return "${rc}"
}

delete_namespace() {
    # An absent namespace is success: a run that never reached its
    # OpenBao wiring has nothing to delete.
    if openbao_namespace_absent; then
        log "OpenBao namespace ${RUN} does not exist; nothing to delete."
        return 0
    fi
    openbao_exec "${RUN}" "${OPENBAO_BOOTSTRAP_FILE}" <<'BAOEOF' >&2 \
        || die "Deleting OpenBao namespace ${RUN} failed inside pod ${OPENBAO_POD} (namespace ${OPENBAO_NAMESPACE}); see the error above."
set -e

RUN="$1"
BOOTSTRAP_FILE="$2"

export BAO_ADDR=https://127.0.0.1:8200
export BAO_SKIP_VERIFY=true

[ -r "${BOOTSTRAP_FILE}" ] || { echo "missing ${BOOTSTRAP_FILE} in the OpenBao pod" >&2; exit 1; }
BAO_TOKEN="$(sed -n 's/.*"root_token": *"\([^"]*\)".*/\1/p' "${BOOTSTRAP_FILE}")"
[ -n "${BAO_TOKEN}" ] || { echo "no root_token in ${BOOTSTRAP_FILE}" >&2; exit 1; }
export BAO_TOKEN

bao namespace delete "${RUN}"
BAOEOF
    # OpenBao deletes a namespace in the background and keeps listing it
    # until the deletion ends: wait for it.
    retry_until 120 5 openbao_namespace_absent \
        || die "OpenBao namespace ${RUN} is still listed 120s after the delete. Check the shared OpenBao pod ${OPENBAO_POD}."
    log "Deleted OpenBao namespace ${RUN}."
}

# ── Main ──────────────────────────────────────────────────────────────
main() {
    parse_arguments "$@"
    require_environment
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"

    find_openbao_pod
    case "${ACTION}" in
        create) create_namespace ;;
        delete) delete_namespace ;;
    esac
}

main "$@"
