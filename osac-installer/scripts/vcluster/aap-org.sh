#!/usr/bin/env bash
# aap-org.sh -- create (or clean up) one vcluster E2E run's slice of the
# shared outer AAP (OSAC-8709).
#
# create pre-creates the run's AAP organization and vcluster credential
# directly, before the chart's config-as-code runs: the config-as-code
# dispatches its creates asynchronously and collects failures for the end
# of the play, so under AAP load a failed cold create turns into a
# half-installed run. Creating both here, synchronously and fail-loud,
# means the config-as-code only performs idempotent updates on existing
# objects. A re-run with a fresh vcluster also repairs a credential that
# still holds a previous incarnation's token.
#
# delete removes only the run's periodic schedules: while a dead run's
# schedules keep launching error jobs in the shared AAP every few
# minutes, the run's organization and job templates deliberately survive
# the teardown -- the shared AAP still references them, and deleting an
# organization the shared install points at is more destructive than
# leaving it for the nightly fresh outer cluster.
#
# Usage:
#   aap-org.sh create <run>
#   aap-org.sh delete <run>
#
# Environment:
#   REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
#   AAP_CONTROLLER_URL external AAP controller URL (optional; by default
#                      read from the outer route <AAP_INSTANCE> in
#                      namespace osac)
#   AAP_INSTANCE       shared AAP instance name (default: osac-aap; the
#                      operator names the route and the admin-password
#                      secret after it)
#   VCLUSTER_OUT_DIR   the run's output directory (default:
#                      <osac-installer>/.vcluster-runs/<run>; create
#                      reads the aap-token file from it)
#
# The run name is 1-12 lowercase letters and digits, with no '-': the
# organization, credential and schedules are named after it, and the
# schedule cleanup matches names by the "<run>-" prefix, so a run whose
# name contained '-' could not be told apart from another run's objects.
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
# The shared AAP's namespace on the outer cluster, where the operator
# put the platform gateway route, the API token secret and the admin
# password secret, and where trust-manager wrote the shared CA bundle.
AAP_NAMESPACE="osac"
AAP_INSTANCE="${AAP_INSTANCE:-osac-aap}"
AAP_API_TOKEN_SECRET="osac-aap-api-token"
AAP_CA_CONFIGMAP="ca-bundle"
# The credential type, looked up by name: the numeric id is a database
# detail of the AAP instance and differs between instances.
AAP_CREDENTIAL_TYPE_NAME="OpenShift or Kubernetes API Bearer Token"
AAP_ADMIN_USERNAME="admin"

# ── Arguments and globals ─────────────────────────────────────────────
ACTION=""
RUN=""
# VCLUSTER_OUT_DIR intentionally has no initializer: an empty assignment
# here would clobber the caller's environment value.
AAP_CONTROLLER_URL="${AAP_CONTROLLER_URL:-}"
AAP_ORG_ID=""

# Temp directory for payloads and credential material; removed on exit.
# Secret values (the API token, the admin password, the vcluster bearer
# token) reach curl through files here, never a command line.
WORK_DIR="$(mktemp -d)"
trap 'rm -rf -- "${WORK_DIR}"' EXIT

usage() {
    cat <<EOF
Usage:
  aap-org.sh create <run>
  aap-org.sh delete <run>

create pre-creates the run's AAP organization and vcluster credential.
delete removes only the run's schedules; the organization and job
templates stay in place on purpose.

Environment:
  REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
  AAP_CONTROLLER_URL external AAP controller URL (optional; by default
                     read from the outer route ${AAP_INSTANCE} in
                     namespace ${AAP_NAMESPACE})
  AAP_INSTANCE       shared AAP instance name (default: ${AAP_INSTANCE})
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
}

# ── Outer-cluster reads ───────────────────────────────────────────────
# Resolve the shared AAP's controller URL from its OpenShift route,
# unless the caller passed one. The AAP operator names the platform
# gateway route after the AnsibleAutomationPlatform CR.
resolve_controller_url() {
    if [[ -n "${AAP_CONTROLLER_URL}" ]]; then
        case "${AAP_CONTROLLER_URL}" in
            https://*) ;;
            http://*) die "AAP_CONTROLLER_URL must use https://." ;;
            *) AAP_CONTROLLER_URL="https://${AAP_CONTROLLER_URL}" ;;
        esac
        return
    fi
    local route_host
    route_host="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${AAP_NAMESPACE}" \
        get route "${AAP_INSTANCE}" -o jsonpath='{.spec.host}')" \
        || die "Cannot read route ${AAP_INSTANCE} in namespace ${AAP_NAMESPACE} of the outer cluster. Set AAP_CONTROLLER_URL, or check AAP_INSTANCE."
    [[ -n "${route_host}" ]] \
        || die "Route ${AAP_INSTANCE} in namespace ${AAP_NAMESPACE} has no host. Set AAP_CONTROLLER_URL."
    AAP_CONTROLLER_URL="https://${route_host}"
}

# The AAP route's certificate is signed by the shared CA bundle
# (trust-manager ConfigMap ca-bundle in namespace osac); every curl
# verifies TLS with it instead of skipping verification. Returns nonzero
# without dying, so the delete phase can treat a missing bundle as an
# unreachable AAP (warning) while create fails loudly.
fetch_ca_bundle() {
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${AAP_NAMESPACE}" \
        get configmap "${AAP_CA_CONFIGMAP}" -o jsonpath='{.data.bundle\.pem}' \
        >"${WORK_DIR}/ca-bundle.pem" \
        || return 1
    [[ -s "${WORK_DIR}/ca-bundle.pem" ]] \
        || return 1
    return 0
}

# Read a key of an outer-cluster secret into a WORK_DIR file.
write_outer_secret_key() {
    local namespace="$1" secret_name="$2" key="$3" destination="$4"
    local jsonpath_key="${key//./\\.}"
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${namespace}" \
        get secret "${secret_name}" -o jsonpath="{.data.${jsonpath_key}}" \
        | base64 -d >"${destination}" \
        || die "Cannot read key ${key} of secret ${secret_name} in namespace ${namespace} of the outer cluster."
    [[ -s "${destination}" ]] \
        || die "Key ${key} of secret ${secret_name} in namespace ${namespace} is empty."
}

# ── Controller API ────────────────────────────────────────────────────
# Every curl verifies TLS with the shared CA bundle and is bounded in
# time. Callers pass the auth header through a WORK_DIR file (-H @file),
# so the token or password never appears on a command line or in a log.
aap_curl() {
    curl -sS --cacert "${WORK_DIR}/ca-bundle.pem" --connect-timeout 10 --max-time 120 "$@"
}

api_base() {
    printf '%s/api/controller/v2' "${AAP_CONTROLLER_URL}"
}

# ── Create ────────────────────────────────────────────────────────────
# Organization <run>: create when missing. The API answers 400 with
# "already exists" in the body on a duplicate, which --fail-with-body
# surfaces.
ensure_organization() {
    local org_id
    org_id="$(aap_curl --fail-with-body \
        -H @"${WORK_DIR}/api-token.header" \
        -H 'Content-Type: application/json' \
        "$(api_base)/organizations/?name=${RUN}" \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["results"][0]["id"] if d["count"] else "")')" \
        || die "Cannot query the AAP for organization ${RUN}; check ${AAP_CONTROLLER_URL} and the ${AAP_API_TOKEN_SECRET} secret."
    if [[ -z "${org_id}" ]]; then
        org_id="$(aap_curl --fail-with-body -X POST \
            -H @"${WORK_DIR}/api-token.header" \
            -H 'Content-Type: application/json' \
            -d "{\"name\":\"${RUN}\",\"description\":\"vcluster E2E run ${RUN}\"}" \
            "$(api_base)/organizations/" \
            | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')" \
            || die "Cannot create AAP organization ${RUN}; the AAP rejected the create. Check the controller's logs."
        log "Created AAP organization ${RUN} (id ${org_id})."
    else
        log "AAP organization ${RUN} already exists (id ${org_id}); reusing it."
    fi
    AAP_ORG_ID="${org_id}"
}

# Credential <run>-vcluster of type "OpenShift or Kubernetes API Bearer
# Token": the container groups launch this run's job pods in the vcluster
# with it, and the AAP controller reaches the vcluster API by its service
# DNS name. Created when missing, refreshed (PATCH) when it exists, so
# both a cold run and a re-run over a stale incarnation converge. The
# payload carries the bearer token, so it is built by python3 from the
# token file and sent as a file, never inline.
ensure_vcluster_credential() {
    local token_file="${VCLUSTER_OUT_DIR}/aap-token"
    [[ -f "${token_file}" ]] \
        || die "The AAP vcluster token ${token_file} is missing; the run's vcluster bootstrap script writes it before the AAP share is created."
    [[ -s "${token_file}" ]] \
        || die "The AAP vcluster token ${token_file} is empty."

    local cred_type_id cred_id cred_json
    cred_type_id="$(aap_curl --fail-with-body -G \
        -H @"${WORK_DIR}/api-token.header" \
        --data-urlencode "name=${AAP_CREDENTIAL_TYPE_NAME}" \
        "$(api_base)/credential_types/" \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["results"][0]["id"] if d["count"] else "")')" \
        || die "Cannot query the AAP for credential types; check ${AAP_CONTROLLER_URL}."
    [[ -n "${cred_type_id}" ]] \
        || die "The AAP has no '${AAP_CREDENTIAL_TYPE_NAME}' credential type."
    cred_id="$(aap_curl --fail-with-body \
        -H @"${WORK_DIR}/api-token.header" \
        -H 'Content-Type: application/json' \
        "$(api_base)/credentials/?name=${RUN}-vcluster" \
        | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["results"][0]["id"] if d["count"] else "")')" \
        || die "Cannot query the AAP for credential ${RUN}-vcluster."
    AAP_RUN="${RUN}" AAP_ORG_ID="${AAP_ORG_ID}" \
    AAP_CRED_TYPE_ID="${cred_type_id}" AAP_TOKEN_FILE="${token_file}" \
    python3 - "${WORK_DIR}/credential-${RUN}-vcluster.json" <<'PYEOF' \
        || die "Cannot build the AAP credential payload for ${RUN}."
import json
import os
import sys

with open(os.environ["AAP_TOKEN_FILE"]) as source:
    bearer_token = source.read().strip()
with open(sys.argv[1], "w") as destination:
    json.dump({
        "name": os.environ["AAP_RUN"] + "-vcluster",
        "description": "Bearer token for the vcluster API of " + os.environ["AAP_RUN"],
        "organization": int(os.environ["AAP_ORG_ID"]),
        "credential_type": int(os.environ["AAP_CRED_TYPE_ID"]),
        "inputs": {
            "host": "https://{}.vc-{}.svc.cluster.local".format(
                os.environ["AAP_RUN"], os.environ["AAP_RUN"]),
            "verify_ssl": False,
            "bearer_token": bearer_token,
        },
    }, destination)
PYEOF
    if [[ -z "${cred_id}" ]]; then
        aap_curl --fail-with-body -X POST \
            -H @"${WORK_DIR}/api-token.header" \
            -H 'Content-Type: application/json' \
            --data-binary "@${WORK_DIR}/credential-${RUN}-vcluster.json" \
            "$(api_base)/credentials/" >/dev/null \
            || die "Cannot create AAP credential ${RUN}-vcluster; the AAP rejected the create. Check the controller's logs."
        log "Created AAP credential ${RUN}-vcluster."
    else
        aap_curl --fail-with-body -X PATCH \
            -H @"${WORK_DIR}/api-token.header" \
            -H 'Content-Type: application/json' \
            --data-binary "@${WORK_DIR}/credential-${RUN}-vcluster.json" \
            "$(api_base)/credentials/${cred_id}/" >/dev/null \
            || die "Cannot refresh AAP credential ${RUN}-vcluster (id ${cred_id}); the AAP rejected the update."
        log "Refreshed AAP credential ${RUN}-vcluster (id ${cred_id})."
    fi
}

create_share() {
    write_outer_secret_key "${AAP_NAMESPACE}" "${AAP_API_TOKEN_SECRET}" token \
        "${WORK_DIR}/aap-api-token"
    printf 'Authorization: Bearer %s' "$(cat "${WORK_DIR}/aap-api-token")" \
        >"${WORK_DIR}/api-token.header"
    ensure_organization
    ensure_vcluster_credential
    log "AAP share for run ${RUN} is ready (organization ${RUN}, credential ${RUN}-vcluster)."
}

# ── Delete: the run's schedules only ──────────────────────────────────
# The organization and its job templates deliberately survive the run
# (see the script header): only the schedules go, because they would keep
# launching error jobs against a vcluster that no longer exists. The
# listing is a name substring match, so only names starting with
# "<run>-" are deleted -- that prefix test is what keeps run pr1v1 away
# from run pr1v10's schedules. Best effort on purpose: an unreachable
# AAP, a missing admin password secret or a failed listing must not fail
# the run's teardown; each failure is a warning naming what stays armed.
delete_schedules() {
    local password_file="${WORK_DIR}/aap-admin-password"
    local basic_header="${WORK_DIR}/basic-auth.header"
    local listing http_code schedule_lines schedule_id schedule_name status

    # The whole delete phase is best effort: an unreadable route, CA
    # bundle or admin password means the AAP is unreachable for this
    # run, which is a warning naming what stays armed, never a failure.
    if ! resolve_controller_url_quietly; then
        return 0
    fi
    if ! fetch_ca_bundle; then
        warn "Cannot read key bundle.pem of ConfigMap ${AAP_CA_CONFIGMAP} in namespace ${AAP_NAMESPACE}; the AAP schedules of run ${RUN} stay in place."
        return 0
    fi
    if ! kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${AAP_NAMESPACE}" \
        get secret "${AAP_INSTANCE}-admin-password" -o jsonpath='{.data.password}' \
        | base64 -d >"${password_file}" 2>/dev/null \
        || [[ ! -s "${password_file}" ]]; then
        warn "Cannot read key password of secret ${AAP_INSTANCE}-admin-password in namespace ${AAP_NAMESPACE}; the AAP schedules of run ${RUN} stay in place."
        return 0
    fi
    # Basic auth for the gateway admin: the Authorization header is built
    # from the password file and passed through a file, so the password
    # never reaches a command line or a log.
    printf 'Authorization: Basic %s' \
        "$(printf '%s:%s' "${AAP_ADMIN_USERNAME}" "$(cat "${password_file}")" | base64)" \
        >"${basic_header}"

    if ! listing="$(aap_curl -w $'\n%{http_code}' \
        -H @"${basic_header}" \
        "$(api_base)/schedules/?name__icontains=${RUN}&page_size=200")"; then
        warn "Cannot reach the AAP at ${AAP_CONTROLLER_URL}; the schedules of run ${RUN} stay in place and keep launching jobs."
        return 0
    fi
    http_code="${listing##*$'\n'}"
    listing="${listing%$'\n'*}"
    # Without this check a 401 looks exactly like "no schedules found"
    # (curl -sS without --fail exits 0, the body has no results), and the
    # run's schedules would silently survive the teardown.
    if [[ "${http_code}" != "200" ]]; then
        warn "The AAP schedule listing returned HTTP ${http_code}; the schedules of run ${RUN} stay in place and keep launching jobs."
        return 0
    fi
    if ! schedule_lines="$(printf '%s' "${listing}" | python3 -c '
import json
import sys

prefix = sys.argv[1] + "-"
try:
    results = json.load(sys.stdin).get("results", [])
except ValueError:
    raise SystemExit("schedule listing is not JSON")
for item in results:
    name = item.get("name") or ""
    if name.startswith(prefix):
        print("{}\t{}".format(item.get("id", ""), name))
' "${RUN}")"; then
        warn "Cannot parse the AAP schedule listing; the schedules of run ${RUN} stay in place and keep launching jobs."
        return 0
    fi
    if [[ -z "${schedule_lines}" ]]; then
        log "No AAP schedules named ${RUN}-* in the shared AAP; nothing to delete."
        return 0
    fi

    while IFS=$'\t' read -r schedule_id schedule_name; do
        [[ -n "${schedule_id}" ]] || continue
        status="$(aap_curl -o /dev/null -w '%{http_code}' -X DELETE \
            -H @"${basic_header}" \
            "$(api_base)/schedules/${schedule_id}/")" || status=""
        case "${status}" in
            204) log "Deleted AAP schedule ${schedule_name}." ;;
            404) log "AAP schedule ${schedule_name} was already gone." ;;
            *) warn "Deleting AAP schedule ${schedule_name} returned HTTP ${status:-no response}; it stays in place and keeps launching jobs." ;;
        esac
    done <<<"${schedule_lines}"
    log "Finished deleting the AAP schedules of run ${RUN}."
}

# Resolve the controller URL for the delete phase; an unreadable route
# (the AAP is down or gone) is a warning, not a failure.
resolve_controller_url_quietly() {
    if [[ -n "${AAP_CONTROLLER_URL}" ]]; then
        case "${AAP_CONTROLLER_URL}" in
            https://*) ;;
            http://*) warn "AAP_CONTROLLER_URL must use https://; the schedules of run ${RUN} stay in place."; return 1 ;;
            *) AAP_CONTROLLER_URL="https://${AAP_CONTROLLER_URL}" ;;
        esac
        return 0
    fi
    local route_host
    if ! route_host="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${AAP_NAMESPACE}" \
        get route "${AAP_INSTANCE}" -o jsonpath='{.spec.host}' 2>/dev/null)" \
        || [[ -z "${route_host}" ]]; then
        warn "Cannot read route ${AAP_INSTANCE} in namespace ${AAP_NAMESPACE}; the AAP schedules of run ${RUN} stay in place."
        return 1
    fi
    AAP_CONTROLLER_URL="https://${route_host}"
    return 0
}

# ── Main ──────────────────────────────────────────────────────────────
main() {
    parse_arguments "$@"
    require_environment
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"

    case "${ACTION}" in
        create)
            # Create fails loudly: a missing route or CA bundle means the
            # AAP share cannot be built, and the run must not start.
            resolve_controller_url
            fetch_ca_bundle \
                || die "Cannot read key bundle.pem of ConfigMap ${AAP_CA_CONFIGMAP} in namespace ${AAP_NAMESPACE}. Was make install-infra run on the outer cluster?"
            create_share
            ;;
        delete)
            # Delete resolves the URL and the CA bundle quietly inside
            # delete_schedules: an unreachable AAP is a warning there.
            delete_schedules
            ;;
    esac
}

main "$@"
