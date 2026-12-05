#!/usr/bin/env bash
# overlay.sh -- render the per-run values overlay for one vcluster run.
#
# Writes $VCLUSTER_OUT_DIR/instance-values.yaml, the THIN overlay that
# carries only what is named after the run: the run's instance id, its
# event topic prefix, its Keycloak realm and credentials, its run-prefixed
# secret names and its AAP organization. Everything every vcluster run
# shares lives in values/vcluster-ci/ (instance.yaml plus the per-suite
# layers another shard maintains); this file never duplicates it.
#
# After rendering it prints the `make install-osac` command that consumes
# the overlay. The command is also re-printed by vcluster-run.sh's summary;
# both come from the same function, so they cannot drift.
#
# Usage:
#   RUN=<run> CLUSTER_DOMAIN=<domain> [SUITE=vmaas] \
#   REMOTE_KUBECONFIG=<outer kubeconfig> \
#       overlay.sh render <run>
#
# Environment:
#   RUN                  the run name (or the positional argument)
#   CLUSTER_DOMAIN       the outer cluster's ingress domain (required)
#   SUITE                vmaas, bmaas or caas (default: vmaas); selects the
#                        bmf.* keys bmaas/caas runs need
#   REMOTE_KUBECONFIG    outer cluster kubeconfig; only used to resolve the
#                        shared AAP controller route when AAP_CONTROLLER_URL
#                        is unset, but the printed install command needs it
#   AAP_CONTROLLER_URL   shared AAP controller URL (default: the osac-aap
#                        route in the outer cluster's osac namespace)
#   AAP_INSTANCE         shared AAP instance name (default: osac-aap); only
#                        feeds the printed command's aap.aap.instance.name
#   VCLUSTER_OUT_DIR     output directory (default:
#                        <osac-installer>/.vcluster-runs/<run>)
#   VCLUSTER_EXTRA_VALUES
#                        optional extra values file appended to the printed
#                        command as a second --values: the documented escape
#                        hatch for CI/lab-specific blocks (for example the
#                        CaaS hosted-cluster config). Such values are never
#                        baked into this repository.
#   AAP_LICENSE_FILE     included in the printed command when set
#
# The run name must be 1-12 lowercase letters and digits, with no '-'.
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

# The run's Keycloak realm, served by the shared outer Keycloak under the
# run's name. Built from CLUSTER_DOMAIN, the same domain the printed make
# command carries (a vcluster has no ingresses.config for the Makefile to
# read).
realm_issuer_url() {
    echo "https://keycloak-keycloak.${CLUSTER_DOMAIN}/realms/${RUN}"
}

# Resolve the shared AAP controller URL from its outer OpenShift route
# unless the caller passed one. The AAP operator names the platform gateway
# route after the AnsibleAutomationPlatform CR. Idempotent: a value already
# resolved (or supplied) is kept.
ensure_aap_controller_url() {
    [[ -n "${AAP_CONTROLLER_URL:-}" ]] && return 0
    [[ -n "${REMOTE_KUBECONFIG:-}" ]] \
        || die "AAP_CONTROLLER_URL is unset and REMOTE_KUBECONFIG is not set either: pass the shared AAP's controller URL or the outer cluster's kubeconfig."
    local route_host
    if ! route_host="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" -n osac \
        get route osac-aap -o jsonpath='{.spec.host}')"; then
        die "Cannot read route osac-aap in namespace osac of the outer cluster. Pass AAP_CONTROLLER_URL explicitly."
    fi
    [[ -n "${route_host}" ]] \
        || die "Route osac-aap in namespace osac has no host. Pass AAP_CONTROLLER_URL explicitly."
    AAP_CONTROLLER_URL="https://${route_host}"
    log "Shared AAP controller URL is ${AAP_CONTROLLER_URL} (route osac-aap in osac)."
}

# Validate the shared inputs and normalize the globals both the render and
# the printed command use.
overlay_validate() {
    local run="$1"
    [[ "${run}" =~ ^[a-z0-9]{1,12}$ ]] \
        || die "Run name '${run}' must be 1-12 lowercase letters and digits, with no '-'."
    RUN="${run}"
    SUITE="${SUITE:-vmaas}"
    case "${SUITE}" in
        vmaas|bmaas|caas) ;;
        *) die "SUITE must be vmaas, bmaas or caas (got '${SUITE}')." ;;
    esac
    [[ -n "${CLUSTER_DOMAIN:-}" ]] \
        || die "CLUSTER_DOMAIN is required: the outer cluster's ingress domain."
    [[ -n "${REMOTE_KUBECONFIG:-}" ]] \
        || die "REMOTE_KUBECONFIG is required: install-osac in vcluster-ci mode needs the outer cluster's kubeconfig."
    [[ -f "${REMOTE_KUBECONFIG}" ]] \
        || die "REMOTE_KUBECONFIG (${REMOTE_KUBECONFIG}) is not a file."
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"
    AAP_INSTANCE="${AAP_INSTANCE:-osac-aap}"
    if [[ -n "${VCLUSTER_EXTRA_VALUES:-}" ]]; then
        [[ -f "${VCLUSTER_EXTRA_VALUES}" ]] \
            || die "VCLUSTER_EXTRA_VALUES (${VCLUSTER_EXTRA_VALUES}) is not a file; unset it or point it at an existing values file."
    fi
    ensure_aap_controller_url
}

# Write $VCLUSTER_OUT_DIR/instance-values.yaml.
overlay_render() {
    local run="$1"
    overlay_validate "${run}"
    mkdir -p "${VCLUSTER_OUT_DIR}"
    local issuer
    issuer="$(realm_issuer_url)"

    cat >"${VCLUSTER_OUT_DIR}/instance-values.yaml" <<EOF
# Per-run values overlay for the osac chart, generated by
# scripts/vcluster/overlay.sh for run ${RUN} (suite: ${SUITE}).
# Pass it to 'make install-osac' through EXTRA_HELM_ARGS (see the printed
# command). Everything shared between vcluster runs lives in
# values/vcluster-ci/; only run-named values are here.
global:
  instanceId: ${RUN}
  # MUST stay non-empty: Helm's \`default "osac.events."\` treats the empty
  # string as unset, so an empty prefix would silently point every run at
  # the shared install's osac.events. topics while the run's KafkaUser
  # ACLs cover only ${RUN}.events. -- breaking the publisher and the
  # metering consumers.
  eventTopicPrefix: "${RUN}.events."
service:
  auth:
    issuerUrl: ${issuer}
    controllerCredentials:
      - secret:
          name: ${RUN}-fulfillment-controller-credentials
          items:
            - key: client-id
              param: client-id
            - key: client-secret
              param: client-secret
  idp:
    credentials:
      - secret:
          name: ${RUN}-fulfillment-controller-credentials
          items:
            - key: client-id
              param: client-id
            - key: client-secret
              param: client-secret
  database:
    # The chart creates these Secrets itself at install time; the overlay
    # only points the connection at the run-prefixed names so concurrent
    # runs never share a database secret.
    connection:
      - secret:
          name: ${RUN}-db-config
          items:
            - key: url
              param: url
      - secret:
          name: ${RUN}-db-client-cert
          items:
            - key: tls.crt
              param: sslcert
            - key: tls.key
              param: sslkey
            - key: ca.crt
              param: sslrootcert
  kafka:
    connection:
      - secret:
          name: ${RUN}-fulfillment-service-kafka
          items:
            - key: brokers
              param: brokers
            - key: user
              param: user
            - key: password
              param: password
  vault:
    # Per-run OpenBao namespace (openbao-namespace.sh creates it) and the
    # run's realm; the vault client authenticates with the same run client
    # as the auth and idp blocks.
    namespace: ${RUN}
    keycloakIssuerUrl: ${issuer}
    credentials:
      - secret:
          name: ${RUN}-fulfillment-controller-credentials
          items:
            - key: client-secret
              param: client-secret
metering:
  database:
    connection:
      - secret:
          name: ${RUN}-db-metering-config
          items:
            - key: url
              param: url
      - secret:
          name: ${RUN}-db-metering-client-cert
          items:
            - key: tls.crt
              param: sslcert
            - key: tls.key
              param: sslkey
            - key: ca.crt
              param: sslrootcert
ui:
  auth:
    oidcIssuerURL: ${issuer}
    serviceAccount:
      credentialsSecret: ${RUN}-osac-ui-backend-credentials
operator:
  fulfillment:
    credentials:
      secretName: ${RUN}-fulfillment-controller-credentials
  aap:
    # Jobs launch in the run's own AAP organization (aap-org.sh creates it);
    # the chart default "osac" is the outer install's shared organization.
    organization: ${RUN}
    templatePrefix: ${RUN}
    # The shared AAP by its outer route: the chart's in-cluster default does
    # not resolve inside a vcluster, and the operator's client wants the
    # /api/controller path.
    url: ${AAP_CONTROLLER_URL}/api/controller
aap:
  controllerUrl: ${AAP_CONTROLLER_URL}
  configAsCode:
    # The container groups launch this run's job pods in the vcluster with
    # the credential aap-org.sh registered from aap-token.
    jobCredential: ${RUN}-vcluster
EOF

    # The b and c suites run the BMF operator against the run's virtual
    # bare-metal hosts, in the outer <run>-hosts namespace the CI workflow
    # owns. Only bmaas also enables the cluster fulfillment instance group;
    # the caas-specific settings live in values/vcluster-ci/caas.yaml. The
    # instance-group keys continue the aap: mapping above (same indent), so
    # the file keeps exactly one top-level aap key.
    if [[ "${SUITE}" == "bmaas" ]]; then
        cat >>"${VCLUSTER_OUT_DIR}/instance-values.yaml" <<EOF
  instanceGroups:
    clusterFulfillment:
      enabled: true
EOF
    fi
    if [[ "${SUITE}" == "bmaas" || "${SUITE}" == "caas" ]]; then
        cat >>"${VCLUSTER_OUT_DIR}/instance-values.yaml" <<EOF
bmf:
  metal3:
    enabled: true
    namespace: ${RUN}-hosts
  env:
    aapUrl: ${AAP_CONTROLLER_URL}/api/controller
    aapTemplatePrefix: ${RUN}
  secretAPI:
    issuerUrl: ${issuer}
    credentialsSecret: ${RUN}-fulfillment-controller-credentials
EOF
    fi

    log "Wrote the per-run values overlay to ${VCLUSTER_OUT_DIR}/instance-values.yaml."
}

# Print (stderr) the exact install command for this run. EXTRA_HELM_ARGS is
# expanded by install-osac after the Makefile's own --set flags, and Helm
# lets the later --set win, so the run's issuer URL must be repeated here:
# the Makefile's default points at realms/osac and --set beats any values
# file. aap.aap.instance.name keeps the chart's <instance>-admin-password
# lookup aligned with the secret bootstrap-vcluster.sh copied.
overlay_print_install_command() {
    local run="$1"
    overlay_validate "${run}"
    local extra_helm_args
    extra_helm_args="--values ${VCLUSTER_OUT_DIR}/instance-values.yaml"
    extra_helm_args="${extra_helm_args} --set service.externalHostname=fulfillment-api-${RUN}.${CLUSTER_DOMAIN}"
    extra_helm_args="${extra_helm_args} --set service.internalHostname=fulfillment-internal-api-${RUN}.${CLUSTER_DOMAIN}"
    extra_helm_args="${extra_helm_args} --set ui.externalHostname=osac-ui-${RUN}.${CLUSTER_DOMAIN}"
    extra_helm_args="${extra_helm_args} --set ui.auth.oidcIssuerURL=$(realm_issuer_url)"
    extra_helm_args="${extra_helm_args} --set aap.aap.instance.name=${AAP_INSTANCE}"
    if [[ -n "${VCLUSTER_EXTRA_VALUES:-}" ]]; then
        extra_helm_args="${extra_helm_args} --values ${VCLUSTER_EXTRA_VALUES}"
    fi

    local command
    command="make -C ${INSTALLER_DIR} install-osac PLATFORM=openshift PROFILE=vcluster-ci NS=osac"
    command="${command} KUBECONFIG=${VCLUSTER_OUT_DIR}/kubeconfig"
    command="${command} REMOTE_KUBECONFIG=${REMOTE_KUBECONFIG}"
    command="${command} CLUSTER_DOMAIN=${CLUSTER_DOMAIN}"
    if [[ -n "${AAP_LICENSE_FILE:-}" ]]; then
        command="${command} AAP_LICENSE_FILE=${AAP_LICENSE_FILE}"
    fi
    command="${command} EXTRA_HELM_ARGS=\"${extra_helm_args}\""
    echo "${command}" >&2
}

# ── Dispatch (only when executed, not sourced) ───────────────────────────────
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    usage() {
        cat >&2 <<EOF
Usage:
  RUN=<run> CLUSTER_DOMAIN=<domain> [SUITE=<vmaas|bmaas|caas>] \
  REMOTE_KUBECONFIG=<outer kubeconfig> $0 render <run>

Renders $VCLUSTER_OUT_DIR/instance-values.yaml and prints the install
command that consumes it.
EOF
    }
    case "${1:-}" in
        render)
            [[ $# -eq 2 ]] || { usage; exit 2; }
            overlay_render "$2"
            overlay_print_install_command "$2"
            ;;
        -h|--help)
            usage
            ;;
        *)
            usage
            exit 2
            ;;
    esac
fi
