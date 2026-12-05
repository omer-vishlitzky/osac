#!/usr/bin/env bash
# publish-routes.sh -- publish the run's four component routes on the OUTER
# cluster, in namespace vc-<run>.
#
# The osac chart (values/vcluster-ci, service.remoteRoutes) renders the
# routes; this script renders the chart with the run's overlay, keeps only
# the Route documents, applies them against the outer cluster and then
# reconciles each route's backend with the service the vcluster syncer
# actually created. The syncer names a synced service
# <service>-x-<vcluster namespace>-x-<vcluster name>, so before the install
# the backend is that predicted name, and after the install it is
# discovered by listing the namespace's services and preferring the -x-
# suffixed match.
#
# Run with --pre-install BEFORE `make install-osac`: the console-proxy
# fetches its JWKS through the run's external hostname and blocks
# helm --wait until the route answers, so a route-less fresh install
# deadlocks. A route pointing at a not-yet-existing service is fine there,
# and no Admitted wait runs (routes cannot admit before their backends
# exist). Run it again without --pre-install after the install to
# reconcile the backends and wait until the router has admitted the routes.
#
# Both modes are idempotent: every step applies or patches, nothing is
# deleted and re-created.
#
# Usage:
#   REMOTE_KUBECONFIG=<outer kubeconfig> CLUSTER_DOMAIN=<domain> \
#   [SUITE=<vmaas|bmaas|caas>] \
#       publish-routes.sh create <run> [--pre-install]
#
# Environment:
#   RUN                  the run name (or the positional argument)
#   REMOTE_KUBECONFIG    kubeconfig of the outer cluster (required)
#   CLUSTER_DOMAIN       the outer cluster's ingress domain (required)
#   SUITE                vmaas, bmaas or caas (default: vmaas); selects the
#                        chart's values layering
#   VCLUSTER_OUT_DIR     the run's output directory holding
#                        instance-values.yaml (default:
#                        <osac-installer>/.vcluster-runs/<run>)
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

# ── Constants ────────────────────────────────────────────────────────────────
# The run-identity label every run-owned outer object carries.
INSTANCE_LABEL_KEY="osac.openshift.io/instance"

# The in-vcluster namespace of the OSAC release. The chart's services sync
# into the host namespace as <service>-x-osac-x-<run>; the install uses
# NS=osac, so this is not configurable.
VCLUSTER_OSAC_NAMESPACE="osac"

# Route name (== chart service stem == hostname stem), service port, TLS
# termination and, for edge routes, the insecure edge termination policy.
# The fulfillment APIs are gRPC passthrough; the UI and the metering echo
# adapter are edge routes so the router terminates TLS and redirects plain
# HTTP. These shapes are the pinned chart interface this script verifies.
ROUTE_SPECS=(
    "fulfillment-api|external-api|passthrough|"
    "fulfillment-internal-api|internal-api|passthrough|"
    "osac-ui|http|edge|Redirect"
    "osac-metering-echo-adapter|http|edge|Redirect"
)

# How long to wait for the router to admit a route (60 attempts, 2s apart).
ROUTE_ADMIT_ATTEMPTS=60
ROUTE_ADMIT_INTERVAL=2

# ── Arguments and globals ────────────────────────────────────────────────────
RUN=""
PRE_INSTALL="false"

usage() {
    cat >&2 <<EOF
Usage:
  REMOTE_KUBECONFIG=<outer kubeconfig> CLUSTER_DOMAIN=<domain> \
      $0 create <run> [--pre-install]

Options:
  --pre-install  publish with predicted (syncer-named) backends before the
                 install, without waiting for admission

Applies the chart-rendered Routes for the run in namespace vc-<run> on the
outer cluster, reconciles their backends and (without --pre-install) waits
until the router admits them.
EOF
}

parse_args() {
    local command="${1:-}"
    [[ "${command}" == "create" ]] || { usage; exit 2; }
    shift
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --pre-install)
                PRE_INSTALL="true"
                shift
                ;;
            *)
                [[ -z "${RUN}" ]] || die "Exactly one run name is required."
                RUN="$1"
                shift
                ;;
        esac
    done
    [[ -n "${RUN}" ]] || { usage; exit 2; }
}

require_env() {
    [[ "${RUN}" =~ ^[a-z0-9]{1,12}$ ]] \
        || die "Run name '${RUN}' must be 1-12 lowercase letters and digits, with no '-'."
    SUITE="${SUITE:-vmaas}"
    case "${SUITE}" in
        vmaas|bmaas|caas) ;;
        *) die "SUITE must be vmaas, bmaas or caas (got '${SUITE}')." ;;
    esac
    [[ -n "${REMOTE_KUBECONFIG:-}" ]] \
        || die "REMOTE_KUBECONFIG is required: point it at the outer cluster's kubeconfig."
    [[ -f "${REMOTE_KUBECONFIG}" ]] \
        || die "REMOTE_KUBECONFIG (${REMOTE_KUBECONFIG}) is not a file."
    [[ -n "${CLUSTER_DOMAIN:-}" ]] \
        || die "CLUSTER_DOMAIN is required: the outer cluster's ingress domain."
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"
    [[ -f "${VCLUSTER_OUT_DIR}/instance-values.yaml" ]] \
        || die "The per-run overlay ${VCLUSTER_OUT_DIR}/instance-values.yaml is missing. Run overlay.sh render ${RUN} first."
    # helm template runs from osac-installer (its -f values are relative to
    # it), so an output directory given relative to the caller's cwd must be
    # made absolute first.
    case "${VCLUSTER_OUT_DIR}" in
        /*) ;;
        *) VCLUSTER_OUT_DIR="${PWD}/${VCLUSTER_OUT_DIR}" ;;
    esac
    HOST_NAMESPACE="vc-${RUN}"
}

outer_kubectl() {
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" "$@"
}

# ── Rendering ────────────────────────────────────────────────────────────────
# Render the osac chart with the same values layering install-osac uses
# (suite profile, the vcluster-ci profile, the per-suite vcluster layer and
# the run's overlay) plus the remote-route values the chart's Route
# documents consume. Only kind: Route documents are kept.
render_routes() {
    local routes_file="$1"
    local rendered
    rendered="$(mktemp)"
    if ! (cd "${INSTALLER_DIR}" && helm template osac charts/osac \
        -f "values/${SUITE}-ci/instance.yaml" \
        -f values/vcluster-ci/instance.yaml \
        -f "values/vcluster-ci/${SUITE}.yaml" \
        -f "${VCLUSTER_OUT_DIR}/instance-values.yaml" \
        --set-string "global.instanceId=${RUN}" \
        --set-string "global.clusterDomain=${CLUSTER_DOMAIN}" \
        --set "service.externalHostname=fulfillment-api-${RUN}.${CLUSTER_DOMAIN}" \
        --set "service.internalHostname=fulfillment-internal-api-${RUN}.${CLUSTER_DOMAIN}" \
        --set "ui.externalHostname=osac-ui-${RUN}.${CLUSTER_DOMAIN}" \
        --set service.remoteRoutes.enabled=true \
        --set-string "service.remoteRoutes.namespace=${HOST_NAMESPACE}" \
        >"${rendered}"); then
        rm -f "${rendered}"
        die "helm template of the osac chart failed for run ${RUN}; check the chart and the values layers."
    fi
    # Keep whole YAML documents whose kind is Route, joined by --- so the
    # result stays one valid apply input.
    awk '
        /^---$/ {
            if (doc != "" && is_route) {
                if (!first) print "---"
                printf "%s", doc
                first = 0
            }
            doc = ""; is_route = 0
            next
        }
        { doc = doc $0 "\n" }
        /^kind: Route[[:space:]]*$/ { is_route = 1 }
        END {
            if (doc != "" && is_route) {
                if (!first) print "---"
                printf "%s", doc
            }
        }
    ' "${rendered}" >"${routes_file}"
    rm -f "${rendered}"
    local route_count
    route_count="$(awk '/^kind: Route[[:space:]]*$/ { n++ } END { print n + 0 }' "${routes_file}")"
    [[ "${route_count}" -gt 0 ]] \
        || die "The chart rendered no Route documents for run ${RUN}; the values/vcluster-ci remoteRoutes support is missing or disabled."
    log "Rendered ${route_count} Route document(s) for run ${RUN}."
}

# ── Route shape verification and backend reconciliation ─────────────────────
# The syncer's name for a chart service, used before the install when the
# service does not exist yet: vcluster names a synced object
# <name>-x-<vcluster namespace>-x-<vcluster name>.
syncer_service_name() {
    local component="$1"
    echo "${component}-x-${VCLUSTER_OSAC_NAMESPACE}-x-${RUN}"
}

# Resolve the host-namespace Service a route must point at. The chart's
# service syncs in under a syncer-generated name, so prefer the -x-
# suffixed match over the bare chart name. Fails loudly when no service
# exists (post-install mode) or when the match is ambiguous.
resolve_service() {
    local component="$1"
    local names name match=""
    names="$(outer_kubectl -n "${HOST_NAMESPACE}" get services \
        -o go-template='{{range .items}}{{.metadata.name}}{{"\n"}}{{end}}')" \
        || die "Cannot list services in namespace ${HOST_NAMESPACE} of the outer cluster."
    for name in ${names}; do
        if [[ "${name}" == "${component}-x-"* ]]; then
            [[ -z "${match}" ]] \
                || die "Services in namespace ${HOST_NAMESPACE} match ${component} ambiguously (${match}, ${name})."
            match="${name}"
        fi
    done
    if [[ -n "${match}" ]]; then
        RESOLVED_SERVICE="${match}"
        return 0
    fi
    for name in ${names}; do
        if [[ "${name}" == "${component}" ]]; then
            RESOLVED_SERVICE="${name}"
            return 0
        fi
    done
    return 1
}

route_jsonpath() {
    local route="$1" jsonpath="$2"
    outer_kubectl -n "${HOST_NAMESPACE}" get route "${route}" -o jsonpath="${jsonpath}"
}

# Verify one applied route against the pinned shape: hostname, TLS
# termination, target port and (edge routes) the insecure policy.
verify_route_shape() {
    local route="$1" port="$2" termination="$3" insecure_policy="$4"
    local expected_host value
    expected_host="${route}-${RUN}.${CLUSTER_DOMAIN}"
    value="$(route_jsonpath "${route}" '{.spec.host}')" \
        || die "Cannot read route ${route} in namespace ${HOST_NAMESPACE}."
    [[ "${value}" == "${expected_host}" ]] \
        || die "Route ${route} has host '${value}', expected '${expected_host}'."
    value="$(route_jsonpath "${route}" '{.spec.tls.termination}')" \
        || die "Cannot read the TLS termination of route ${route}."
    [[ "${value}" == "${termination}" ]] \
        || die "Route ${route} terminates '${value}', expected '${termination}'."
    value="$(route_jsonpath "${route}" '{.spec.port.targetPort}')" \
        || die "Cannot read the target port of route ${route}."
    [[ "${value}" == "${port}" ]] \
        || die "Route ${route} targets port '${value}', expected '${port}'."
    if [[ -n "${insecure_policy}" ]]; then
        value="$(route_jsonpath "${route}" '{.spec.tls.insecureEdgeTerminationPolicy}')" \
            || die "Cannot read the insecure edge termination policy of route ${route}."
        [[ "${value}" == "${insecure_policy}" ]] \
            || die "Route ${route} has insecure policy '${value}', expected '${insecure_policy}'."
    fi
}

# Point the route at the service, patching only when the backend differs.
reconcile_route_backend() {
    local route="$1" service="$2"
    local current
    current="$(route_jsonpath "${route}" '{.spec.to.name}')" \
        || die "Cannot read the backend of route ${route}."
    if [[ "${current}" == "${service}" ]]; then
        return 0
    fi
    outer_kubectl -n "${HOST_NAMESPACE}" patch route "${route}" --type merge \
        -p "{\"spec\":{\"to\":{\"name\":\"${service}\"}}}" >/dev/null \
        || die "Cannot point route ${route} at service ${service}."
    log "Route ${route} now targets service ${service}."
}

# Wait until the router has admitted a route: an unadmitted route answers
# nothing, and the console-proxy depends on this gate. A read that fails
# with NotFound re-applies the rendered manifest and keeps waiting; any
# other read failure is fatal.
wait_for_route_admitted() {
    local route="$1" attempt admitted
    for attempt in $(seq 1 "${ROUTE_ADMIT_ATTEMPTS}"); do
        if admitted="$(route_jsonpath "${route}" \
            '{.status.ingress[0].conditions[?(@.type=="Admitted")].status}' 2>&1)"; then
            :
        elif [[ "${admitted}" == *"NotFound"* ]]; then
            log "Route ${route} disappeared; re-applying the rendered manifest."
            outer_kubectl apply -f - <"${ROUTES_FILE}" >/dev/null \
                || die "Cannot re-apply the routes for run ${RUN}."
            admitted=""
        else
            die "Cannot read route ${route} in namespace ${HOST_NAMESPACE}: ${admitted}"
        fi
        if [[ "${admitted}" == "True" ]]; then
            return 0
        fi
        log "Waiting for route ${route} to be admitted (attempt ${attempt}/${ROUTE_ADMIT_ATTEMPTS})..."
        sleep "${ROUTE_ADMIT_INTERVAL}"
    done
    die "Route ${route} in namespace ${HOST_NAMESPACE} did not report Admitted=True within $((ROUTE_ADMIT_ATTEMPTS * ROUTE_ADMIT_INTERVAL))s (last observed: '${admitted}'). Check the OpenShift router's logs and that the route's hostname is not served by another route."
}

# ── Main ─────────────────────────────────────────────────────────────────────
main() {
    parse_args "$@"
    require_env

    WORK_DIR="$(mktemp -d)"
    trap 'rm -rf -- "${WORK_DIR}"' EXIT
    ROUTES_FILE="${WORK_DIR}/routes.yaml"

    render_routes "${ROUTES_FILE}"
    outer_kubectl apply -f - <"${ROUTES_FILE}" >/dev/null \
        || die "Cannot apply the routes for run ${RUN} to namespace ${HOST_NAMESPACE}."

    while IFS='|' read -r route port termination insecure_policy; do
        [[ -n "${route}" ]] || continue
        # Every applied route is marked as run-owned so a run's objects are
        # findable by label as well as by namespace.
        outer_kubectl -n "${HOST_NAMESPACE}" label route "${route}" \
            "${INSTANCE_LABEL_KEY}=${RUN}" --overwrite >/dev/null \
            || die "Cannot label route ${route} with ${INSTANCE_LABEL_KEY}=${RUN}."
        verify_route_shape "${route}" "${port}" "${termination}" "${insecure_policy}"
        if [[ "${PRE_INSTALL}" == "true" ]]; then
            # The services do not exist yet; the syncer's documented naming
            # is the best available backend, and a route to a missing
            # service is fine at this stage.
            reconcile_route_backend "${route}" "$(syncer_service_name "${route}")"
        else
            if ! resolve_service "${route}"; then
                die "No service for ${route} in namespace ${HOST_NAMESPACE}: the install has not created it. Publish the routes with --pre-install before the install."
            fi
            reconcile_route_backend "${route}" "${RESOLVED_SERVICE}"
        fi
    done < <(printf '%s\n' "${ROUTE_SPECS[@]}")

    if [[ "${PRE_INSTALL}" == "true" ]]; then
        log "Routes for run ${RUN} published pre-install in namespace ${HOST_NAMESPACE} (predicted backends, no admission wait)."
        log "Run this command again without --pre-install after install-osac to reconcile the backends and wait for admission."
    else
        local route
        for route in fulfillment-api fulfillment-internal-api osac-ui osac-metering-echo-adapter; do
            wait_for_route_admitted "${route}"
        done
        log "Routes for run ${RUN} are published and admitted in namespace ${HOST_NAMESPACE}."
    fi
}

HOST_NAMESPACE=""
ROUTES_FILE=""
main "$@"
