#!/usr/bin/env bash
# keycloak-realm.sh -- create or delete one vcluster E2E run's Keycloak
# realm on the shared outer Keycloak (OSAC-8709).
#
# A run's slice of the shared Keycloak is a realm named after the run,
# imported from charts/osac-infra/files/realm.json with every placeholder
# resolved to a per-run value. The three client secrets the in-vcluster
# chart consumes are written as Secrets into the run's vcluster; the other
# two live only in the imported realm. No secret is persisted to a file.
#
# Usage:
#   keycloak-realm.sh create <run>
#   keycloak-realm.sh delete <run>
#
# Environment:
#   REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
#   CLUSTER_DOMAIN     the outer cluster's ingress domain (required, create)
#   KUBECONFIG         the run's vcluster kubeconfig (required, create)
#   VCLUSTER_OUT_DIR   the run's output directory (default:
#                      <osac-installer>/.vcluster-runs/<run>)
#   KEYCLOAK_URL       outer Keycloak base URL (default:
#                      https://keycloak.keycloak.svc.cluster.local)
#
# The run name is 1-12 lowercase letters and digits, with no '-': the
# realm and every Secret named after it must stay within the 63-character
# DNS label limit once prefixes are added.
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
CERT_MANAGER_NAMESPACE="cert-manager"
KEYCLOAK_NAMESPACE="keycloak"
KEYCLOAK_ADMIN_CREDENTIALS_SECRET="keycloak-admin-credentials"
KEYCLOAK_URL_DEFAULT="https://keycloak.keycloak.svc.cluster.local"
# The realm this script imports, the same file the osac-infra chart feeds
# its resolve-realm-secrets and keycloak-set-passwords hooks.
REALM_JSON_SOURCE="${INSTALLER_DIR}/charts/osac-infra/files/realm.json"
# Destination namespace inside the vcluster (NS=osac is not configurable).
VCLUSTER_OSAC_NAMESPACE="osac"

# ── Arguments and globals ─────────────────────────────────────────────
ACTION=""
RUN=""
KEYCLOAK_URL="${KEYCLOAK_URL:-${KEYCLOAK_URL_DEFAULT}}"
# VCLUSTER_OUT_DIR intentionally has no initializer: an empty assignment
# here would clobber the caller's environment value.
OUTER_CA_FILE=""
KEYCLOAK_ADMIN_USERNAME="admin"
KEYCLOAK_ADMIN_PASSWORD=""
KEYCLOAK_DEFAULT_USER_PASSWORD=""
RENDERED_REALM=""
# The five per-run client secrets, set by render_realm.
CONTROLLER_CLIENT_SECRET=""
ADMIN_CLIENT_SECRET=""
CSI_DRIVER_CLIENT_SECRET=""
UI_BACKEND_CLIENT_SECRET=""
AAP_SECRET_READER_CLIENT_SECRET=""

# Temp directory for secret payloads; removed on exit. The rendered realm
# with its resolved client secrets and the admin token's header file live
# here on purpose, never in the run's output directory or a log.
WORK_DIR="$(mktemp -d)"
trap 'rm -rf -- "${WORK_DIR}"' EXIT

usage() {
    cat <<EOF
Usage:
  keycloak-realm.sh create <run>
  keycloak-realm.sh delete <run>

Environment:
  REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
  CLUSTER_DOMAIN     the outer cluster's ingress domain (required, create)
  KUBECONFIG         the run's vcluster kubeconfig (required, create)
  VCLUSTER_OUT_DIR   the run's output directory (default:
                     <osac-installer>/.vcluster-runs/<run>)
  KEYCLOAK_URL       outer Keycloak base URL (default:
                     ${KEYCLOAK_URL_DEFAULT})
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
        : "${KUBECONFIG:?ERROR: KUBECONFIG (the vcluster kubeconfig of the run) is required}"
        [[ -f "${KUBECONFIG}" ]] \
            || die "KUBECONFIG (${KUBECONFIG}) is not a file. Point it at the kubeconfig the run's vcluster bootstrap wrote."
    fi
}

# ── Outer-cluster reads ───────────────────────────────────────────────
# Print one key of an outer-cluster secret, base64-decoded, to stdout.
read_outer_secret() {
    local namespace="$1" secret_name="$2" key="$3"
    local jsonpath_key="${key//./\\.}"
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${namespace}" \
        get secret "${secret_name}" -o jsonpath="{.data.${jsonpath_key}}" \
        | base64 -d
}

# Copy the shared CI certificate authority out of the outer cluster once;
# every curl to the outer Keycloak verifies TLS with it.
fetch_outer_ca() {
    OUTER_CA_FILE="${VCLUSTER_OUT_DIR}/outer-ca.crt"
    read_outer_secret "${CERT_MANAGER_NAMESPACE}" default-ca ca.crt \
        >"${OUTER_CA_FILE}" \
        || die "Cannot read key ca.crt of secret default-ca in namespace ${CERT_MANAGER_NAMESPACE} of the outer cluster. Was make install-infra run there?"
    [[ -s "${OUTER_CA_FILE}" ]] \
        || die "Key ca.crt of secret default-ca in namespace ${CERT_MANAGER_NAMESPACE} is empty."
}

read_admin_credentials() {
    KEYCLOAK_ADMIN_PASSWORD="$(read_outer_secret "${KEYCLOAK_NAMESPACE}" \
        "${KEYCLOAK_ADMIN_CREDENTIALS_SECRET}" admin-password)" \
        || die "Cannot read key admin-password of secret ${KEYCLOAK_ADMIN_CREDENTIALS_SECRET} in namespace ${KEYCLOAK_NAMESPACE}. Was make install-infra run on the outer cluster?"
    [[ -n "${KEYCLOAK_ADMIN_PASSWORD}" ]] \
        || die "Key admin-password of secret ${KEYCLOAK_ADMIN_CREDENTIALS_SECRET} in namespace ${KEYCLOAK_NAMESPACE} is empty."
    KEYCLOAK_DEFAULT_USER_PASSWORD="$(read_outer_secret "${KEYCLOAK_NAMESPACE}" \
        "${KEYCLOAK_ADMIN_CREDENTIALS_SECRET}" default-user-password)" \
        || die "Cannot read key default-user-password of secret ${KEYCLOAK_ADMIN_CREDENTIALS_SECRET} in namespace ${KEYCLOAK_NAMESPACE}."
    [[ -n "${KEYCLOAK_DEFAULT_USER_PASSWORD}" ]] \
        || die "Key default-user-password of secret ${KEYCLOAK_ADMIN_CREDENTIALS_SECRET} in namespace ${KEYCLOAK_NAMESPACE} is empty."
}

# ── Keycloak admin API ────────────────────────────────────────────────
# Every curl verifies TLS with the outer CA and is bounded in time, so a
# stalling Keycloak fails in bounded time instead of parking the phase.
keycloak_curl() {
    curl -sS --cacert "${OUTER_CA_FILE}" --connect-timeout 10 --max-time 120 "$@"
}

# Admin-API call with the bearer token passed through a header file: the
# token never appears on a command line, in a process listing or in a log,
# only inside WORK_DIR (created mode 700).
keycloak_admin_curl() {
    local token="$1"
    shift
    local header_file="${WORK_DIR}/admin-auth.header"
    printf 'Authorization: Bearer %s' "${token}" >"${header_file}"
    keycloak_curl -H @"${header_file}" "$@"
}

# Mint a fresh admin token from the outer Keycloak's master realm. The
# request body is staged through a file for the same reason: the admin
# password never reaches a command line.
keycloak_admin_token() {
    local body_file="${WORK_DIR}/token-request.body"
    KC_ADMIN_USERNAME="${KEYCLOAK_ADMIN_USERNAME}" \
    KC_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD}" \
    python3 - "${body_file}" <<'PYEOF'
import os
import sys
import urllib.parse

body = {
    "grant_type": "password",
    "client_id": "admin-cli",
    "username": os.environ["KC_ADMIN_USERNAME"],
    "password": os.environ["KC_ADMIN_PASSWORD"],
}
with open(sys.argv[1], "w") as destination:
    destination.write(urllib.parse.urlencode(body))
PYEOF
    keycloak_curl -sS --fail-with-body -X POST \
        "${KEYCLOAK_URL}/realms/master/protocol/openid-connect/token" \
        -H 'Content-Type: application/x-www-form-urlencoded' \
        --data-binary "@${body_file}" \
        | python3 -c "import json,sys; print(json.load(sys.stdin)['access_token'])"
}

# ── Realm rendering ───────────────────────────────────────────────────
# Render the run's realm: load the chart's realm.json, rename the realm
# to the run, drop every embedded id (Keycloak assigns its own; an id that
# already belongs to another realm on the same server is rejected on
# import), and resolve the placeholders. The client secrets are minted
# here, exactly like the osac-infra chart's resolve-realm-secrets hook
# mints its keycloak-client-secrets. The rendered realm stays in WORK_DIR
# (it contains live secrets) and is removed on exit.
render_realm() {
    [[ -f "${REALM_JSON_SOURCE}" ]] \
        || die "Realm source ${REALM_JSON_SOURCE} is missing; the vcluster scripts import the chart's realm.json."

    CONTROLLER_CLIENT_SECRET="$(openssl rand -base64 18)"
    ADMIN_CLIENT_SECRET="$(openssl rand -base64 18)"
    CSI_DRIVER_CLIENT_SECRET="$(openssl rand -base64 18)"
    UI_BACKEND_CLIENT_SECRET="$(openssl rand -base64 18)"
    AAP_SECRET_READER_CLIENT_SECRET="$(openssl rand -base64 18)"

    RENDERED_REALM="${WORK_DIR}/realm-${RUN}.json"
    OSAC_RUN="${RUN}" \
    OSAC_UI_URL="https://osac-ui-${RUN}.${CLUSTER_DOMAIN}" \
    OSAC_REALM_ADMIN_USERNAME="${KEYCLOAK_ADMIN_USERNAME}" \
    OSAC_REALM_ADMIN_PASSWORD="${KEYCLOAK_ADMIN_PASSWORD}" \
    OSAC_CONTROLLER_CLIENT_SECRET="${CONTROLLER_CLIENT_SECRET}" \
    OSAC_ADMIN_CLIENT_SECRET="${ADMIN_CLIENT_SECRET}" \
    OSAC_CSI_DRIVER_CLIENT_SECRET="${CSI_DRIVER_CLIENT_SECRET}" \
    OSAC_UI_BACKEND_CLIENT_SECRET="${UI_BACKEND_CLIENT_SECRET}" \
    OSAC_AAP_SECRET_READER_CLIENT_SECRET="${AAP_SECRET_READER_CLIENT_SECRET}" \
    python3 - "${REALM_JSON_SOURCE}" "${RENDERED_REALM}" <<'PYEOF' \
        || die "Rendering the realm for run ${RUN} failed; check that ${REALM_JSON_SOURCE} is valid JSON."
import json
import os
import sys

source_path, destination_path = sys.argv[1], sys.argv[2]
run = os.environ["OSAC_RUN"]
with open(source_path) as source:
    realm = json.load(source)
# Only the realm's own name changes; every other occurrence of "osac"
# (client ids, role names, groups) stays as the chart defined it.
realm["realm"] = run


def strip_ids(value):
    """Drop every embedded "id" field.

    Keycloak entity ids are globally unique across realms, and the outer
    Keycloak already imported this same file as the shared realm: keeping
    the exported ids makes the import fail with "Duplicate resource
    error". Keycloak assigns fresh ids for anything the payload leaves
    out, and realm JSON references things by name, not by id.
    """
    if isinstance(value, dict):
        value.pop("id", None)
        for item in value.values():
            strip_ids(item)
    elif isinstance(value, list):
        for item in value:
            strip_ids(item)


strip_ids(realm)
text = json.dumps(realm)
replacements = {
    "__OSAC_REALM_ADMIN_USERNAME__": os.environ["OSAC_REALM_ADMIN_USERNAME"],
    "__OSAC_REALM_ADMIN_PASSWORD__": os.environ["OSAC_REALM_ADMIN_PASSWORD"],
    "__OSAC_UI_URL__": os.environ["OSAC_UI_URL"],
    "__OSAC_CONTROLLER_CLIENT_SECRET__": os.environ["OSAC_CONTROLLER_CLIENT_SECRET"],
    "__OSAC_ADMIN_CLIENT_SECRET__": os.environ["OSAC_ADMIN_CLIENT_SECRET"],
    "__OSAC_CSI_DRIVER_CLIENT_SECRET__": os.environ["OSAC_CSI_DRIVER_CLIENT_SECRET"],
    "__OSAC_UI_BACKEND_CLIENT_SECRET__": os.environ["OSAC_UI_BACKEND_CLIENT_SECRET"],
    "__OSAC_AAP_SECRET_READER_CLIENT_SECRET__": os.environ["OSAC_AAP_SECRET_READER_CLIENT_SECRET"],
}
for placeholder, value in replacements.items():
    # The value lands inside a JSON string literal, so escape it as one
    # first and drop the surrounding quotes: full JSON string escaping
    # (control characters, backslash, quotes) without a sed round-trip.
    text = text.replace(placeholder, json.dumps(value)[1:-1])
with open(destination_path, "w") as destination:
    destination.write(text)
    destination.write("\n")
PYEOF

    # A placeholder left behind means the chart's realm.json and this
    # script disagree about the contract; the imported realm would carry
    # the literal marker as a secret or URL.
    if grep -q '__OSAC_[A-Z_]*__' "${RENDERED_REALM}"; then
        die "Rendered realm still contains placeholders: ${REALM_JSON_SOURCE} defines one this script does not resolve."
    fi

    # The three client secrets the in-vcluster chart consumes are written
    # as Secrets into the run's vcluster below; the other two live only in
    # the imported realm. No secret is persisted to a file.
    log "Rendered realm ${RUN} from ${REALM_JSON_SOURCE}."
}

# ── Realm import ──────────────────────────────────────────────────────
import_realm() {
    local token status
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak at ${KEYCLOAK_URL}; check secret ${KEYCLOAK_ADMIN_CREDENTIALS_SECRET} in namespace ${KEYCLOAK_NAMESPACE} and the Keycloak pod."

    # Import as delete-and-create: a realm left behind by a half-dead
    # earlier attempt must not poison this run. Keycloak's PUT on the
    # realm does not replace the clients -- their secrets stay from the
    # old import while this run writes the freshly rendered ones into the
    # vcluster, and every controller then fails its token request with
    # 401. Realms are per-run and disposable, so replacing wholesale is
    # the honest upsert. 404 means no stale realm existed; both pass.
    status="$(keycloak_admin_curl "${token}" -o /dev/null -w '%{http_code}' -X DELETE \
        "${KEYCLOAK_URL}/admin/realms/${RUN}")" \
        || die "Deleting the stale realm ${RUN} did not answer (HTTP ${status:-none}); check the outer Keycloak at ${KEYCLOAK_URL}."
    case "${status}" in
        204|404) ;;
        *) die "Deleting the stale realm ${RUN} returned HTTP ${status}; refusing to import over it. Check the outer Keycloak's logs." ;;
    esac

    status="$(keycloak_admin_curl "${token}" -o /dev/null -w '%{http_code}' -X POST \
        "${KEYCLOAK_URL}/admin/realms" \
        -H 'Content-Type: application/json' \
        --data-binary "@${RENDERED_REALM}")" \
        || die "Importing realm ${RUN} did not answer (HTTP ${status:-none}); check the outer Keycloak at ${KEYCLOAK_URL}."
    # Keycloak answers 201 with an empty body. The status is checked
    # explicitly because a proxy or misrouted route can answer 200 with
    # an HTML page, and --fail-with-body alone would pass that off as
    # success.
    [[ "${status}" == "201" ]] \
        || die "Importing realm ${RUN} returned HTTP ${status} (expected 201). The outer Keycloak rejected the rendered realm, or ${KEYCLOAK_URL} does not reach Keycloak's admin API; check the response and the Keycloak pod's logs."
    log "Imported realm ${RUN} into the outer Keycloak."
}

wait_for_realm() {
    local token
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak at ${KEYCLOAK_URL} while waiting for realm ${RUN}."
    REALM_WAIT_TOKEN="${token}"
    realm_is_ready() {
        [[ "$(keycloak_admin_curl "${REALM_WAIT_TOKEN}" -o /dev/null -w '%{http_code}' \
            "${KEYCLOAK_URL}/admin/realms/${RUN}")" == "200" ]]
    }
    retry_until 300 5 realm_is_ready \
        || die "Realm ${RUN} did not answer its admin endpoint with HTTP 200 within 300s. Check the outer Keycloak's logs."
    log "Realm ${RUN} is ready."
}

# ── Fixture users and client policies ─────────────────────────────────
# Set one realm user's password through the admin API. The payload is
# built by python3 from a file, so the password can safely contain
# quotes or backslashes and never reaches a command line.
set_realm_user_password() {
    local username="$1" token user_id payload_file
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak while setting the password of ${username}."
    # exact=true is what makes the lookup precise: without it Keycloak
    # matches substrings, so tenant1_admin would also answer for tenant1.
    user_id="$(keycloak_admin_curl "${token}" -sS --fail-with-body -G \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/users" \
        --data-urlencode "username=${username}" \
        --data-urlencode "exact=true" \
        | python3 -c "import json,sys; users=json.load(sys.stdin); print(users[0]['id'] if users else '')")"
    [[ -n "${user_id}" ]] \
        || die "User ${username} is missing from realm ${RUN}. The realm import did not bring the fixture users."
    payload_file="${WORK_DIR}/reset-password.json"
    KC_PASSWORD="${KEYCLOAK_DEFAULT_USER_PASSWORD}" \
    python3 - "${payload_file}" <<'PYEOF'
import json
import os
import sys

with open(sys.argv[1], "w") as destination:
    json.dump({"type": "password", "value": os.environ["KC_PASSWORD"], "temporary": False}, destination)
PYEOF
    keycloak_admin_curl "${token}" -sS --fail-with-body -X PUT \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/users/${user_id}/reset-password" \
        -H 'Content-Type: application/json' \
        --data-binary "@${payload_file}" >/dev/null
}

# Every non-service-account user in the rendered realm gets the outer
# cluster's default-user-password: the realm import brings the users
# without credentials, and the e2e suite logs in as them by password. The
# user list is derived from the rendered realm, not hardcoded, so a PR
# that adds a fixture user to realm.json gets its password set too.
# Setting the same password again is idempotent, so a single dropped
# answer is retried (small retry, not a storm).
set_fixture_user_passwords() {
    local username attempt failed
    local user_list="${WORK_DIR}/realm-users.txt"
    python3 - "${RENDERED_REALM}" "${user_list}" <<'PYEOF' \
        || die "Cannot list the fixture users of the rendered realm for run ${RUN}."
import json
import sys

with open(sys.argv[1]) as source:
    realm = json.load(source)
with open(sys.argv[2], "w") as destination:
    for user in realm.get("users", []):
        username = user.get("username", "")
        if username and not username.startswith("service-account-"):
            destination.write(username + "\n")
PYEOF
    while IFS= read -r username; do
        [[ -n "${username}" ]] || continue
        failed=0
        for attempt in 1 2 3; do
            if set_realm_user_password "${username}"; then
                failed=0
                break
            fi
            failed=1
            warn "Setting the password of realm user ${username} failed (attempt ${attempt}/3); retrying in 5s."
            sleep 5
        done
        if (( failed )); then
            die "Could not set the password of ${username} in realm ${RUN} after 3 attempts; the outer Keycloak's admin API did not answer reliably. Check the Keycloak pod."
        fi
        log "Set password for realm user ${username}."
    done <"${user_list}"
}

# Grant the controller client's service-account user the realm-management
# roles the fulfillment service needs to manage organizations, users and
# tenant service-account clients through the admin API: create-client and
# view-clients, with manage-clients explicitly revoked. Mirrors the
# osac-infra keycloak-set-passwords hook's ensure_controller_idp_roles,
# against the run's realm.
grant_controller_realm_management_roles() {
    local token realm_management_id controller_id user_id
    local create_role view_role manage_role payload
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak while granting the controller realm-management roles."
    realm_management_id="$(keycloak_admin_curl "${token}" -sS --fail-with-body -G \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/clients" \
        --data-urlencode "clientId=realm-management" \
        --data-urlencode "exact=true" \
        | python3 -c "import json,sys; print(next((x['id'] for x in json.load(sys.stdin) if x['clientId']=='realm-management'), ''))")"
    controller_id="$(keycloak_admin_curl "${token}" -sS --fail-with-body -G \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/clients" \
        --data-urlencode "clientId=osac-controller" \
        --data-urlencode "exact=true" \
        | python3 -c "import json,sys; print(next((x['id'] for x in json.load(sys.stdin) if x['clientId']=='osac-controller'), ''))")"
    [[ -n "${realm_management_id}" && -n "${controller_id}" ]] \
        || die "Clients realm-management or osac-controller are missing from realm ${RUN}; the realm import did not bring them."
    user_id="$(keycloak_admin_curl "${token}" -sS --fail-with-body \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/clients/${controller_id}/service-account-user" \
        | python3 -c "import json,sys; print(json.load(sys.stdin)['id'])")"
    [[ -n "${user_id}" ]] \
        || die "The osac-controller client has no service-account user in realm ${RUN}."

    create_role="$(keycloak_admin_curl "${token}" -sS --fail-with-body \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/clients/${realm_management_id}/roles/create-client")"
    view_role="$(keycloak_admin_curl "${token}" -sS --fail-with-body \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/clients/${realm_management_id}/roles/view-clients")"
    manage_role="$(keycloak_admin_curl "${token}" -sS --fail-with-body \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/clients/${realm_management_id}/roles/manage-clients")"

    payload="$(python3 -c "import json,sys; print(json.dumps([json.loads(sys.argv[1]),json.loads(sys.argv[2])]))" "${create_role}" "${view_role}")"
    keycloak_admin_curl "${token}" -sS --fail-with-body -X POST \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/users/${user_id}/role-mappings/clients/${realm_management_id}" \
        -H 'Content-Type: application/json' \
        -d "${payload}" >/dev/null
    payload="$(python3 -c "import json,sys; print(json.dumps([json.loads(sys.argv[1])]))" "${manage_role}")"
    keycloak_admin_curl "${token}" -sS --fail-with-body -X DELETE \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/users/${user_id}/role-mappings/clients/${realm_management_id}" \
        -H 'Content-Type: application/json' \
        -d "${payload}" >/dev/null
    log "Granted create-client and view-clients to the osac-controller service account in realm ${RUN} (manage-clients revoked)."
}

# Extend the authenticated client-registration policies with the protocol
# mappers and the client scope the fulfillment service's dynamically
# registered tenant service-account clients carry. Mirrors the hook's
# ensure_service_account_registration_policies.
ensure_service_account_registration_policies() {
    local token components provider component component_id
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak while extending the client-registration policies."
    components="$(keycloak_admin_curl "${token}" -sS --fail-with-body -G \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/components" \
        --data-urlencode "type=org.keycloak.services.clientregistration.policy.ClientRegistrationPolicy")"
    for provider in allowed-protocol-mappers allowed-client-templates; do
        component="$(python3 -c '
import json
import sys

provider, data = sys.argv[1], json.loads(sys.argv[2])
matches = [c for c in data if c.get("providerId") == provider and c.get("subType") == "authenticated"]
if len(matches) != 1:
    raise SystemExit("authenticated client registration policy missing or ambiguous")
component = matches[0]
config = component.setdefault("config", {})
key = "allowed-protocol-mapper-types" if provider == "allowed-protocol-mappers" else "allowed-client-scopes"
required = ("oidc-hardcoded-claim-mapper", "oidc-audience-mapper", "oidc-usersessionmodel-note-mapper") if provider == "allowed-protocol-mappers" else ("service_account",)
config[key] = list(dict.fromkeys(config.get(key, []) + list(required)))
print(json.dumps(component))
' "${provider}" "${components}")" \
            || die "Cannot extend the authenticated ${provider} client-registration policy of realm ${RUN}: the component is missing or ambiguous."
        component_id="$(python3 -c "import json,sys; print(json.loads(sys.argv[1])['id'])" "${component}")"
        keycloak_admin_curl "${token}" -sS --fail-with-body -X PUT \
            "${KEYCLOAK_URL}/admin/realms/${RUN}/components/${component_id}" \
            -H 'Content-Type: application/json' \
            -d "${component}" >/dev/null
    done
    log "Extended the authenticated client-registration policies of realm ${RUN} for service-account clients."
}

# Keep registration access tokens reusable across retries, so the
# fulfillment service can recover an ambiguous service-account client
# registration. A client profile disables registration-access-token
# rotation, bound by a policy to clients updated by registration token.
# Mirrors the hook's ensure_service_account_registration_token_policy.
ensure_service_account_registration_token_policy() {
    local token profiles policies payload
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak while configuring the client policies."
    profiles="$(keycloak_admin_curl "${token}" -sS --fail-with-body -G \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/client-policies/profiles" \
        --data-urlencode "include-global-profiles=false")"
    payload="$(python3 -c '
import json
import sys

profile_name = "osac-service-account-registration-token-reuse"
executor_name = "registration-access-token-rotation-disabled"
response = json.loads(sys.argv[1])
profiles = response.setdefault("profiles", [])
if not isinstance(profiles, list):
    raise SystemExit("invalid Keycloak client profile response")
profile = next((item for item in profiles if item.get("name") == profile_name), None)
if profile is None:
    profile = {"name": profile_name, "executors": []}
    profiles.append(profile)
profile["description"] = "Keep OSAC service-account registration tokens reusable for retries"
executors = profile.setdefault("executors", [])
executor = next((item for item in executors if item.get("executor") == executor_name), None)
if executor is None:
    executors.append({"executor": executor_name, "configuration": {}})
else:
    executor["configuration"] = {}
print(json.dumps({"profiles": profiles}))
' "${profiles}")" \
        || die "Cannot build the client-profile payload for realm ${RUN}: the Keycloak response was invalid."
    keycloak_admin_curl "${token}" -sS --fail-with-body -X PUT \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/client-policies/profiles" \
        -H 'Content-Type: application/json' \
        -d "${payload}" >/dev/null

    policies="$(keycloak_admin_curl "${token}" -sS --fail-with-body -G \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/client-policies/policies" \
        --data-urlencode "include-global-profiles=false")"
    payload="$(python3 -c '
import json
import sys

profile_name = "osac-service-account-registration-token-reuse"
policy_name = "osac-service-account-registration-token-reuse"
response = json.loads(sys.argv[1])
policies = response.setdefault("policies", [])
if not isinstance(policies, list):
    raise SystemExit("invalid Keycloak client policy response")
policy = next((item for item in policies if item.get("name") == policy_name), None)
if policy is None:
    policy = {"name": policy_name}
    policies.append(policy)
policy.update({
    "description": "Keep OSAC service-account registration tokens reusable for retries",
    "enabled": True,
    "conditions": [{
        "condition": "client-updater-context",
        "configuration": {"update-client-source": ["ByRegistrationAccessToken"]},
    }],
    "profiles": [profile_name],
})
print(json.dumps({"policies": policies}))
' "${policies}")" \
        || die "Cannot build the client-policy payload for realm ${RUN}: the Keycloak response was invalid."
    keycloak_admin_curl "${token}" -sS --fail-with-body -X PUT \
        "${KEYCLOAK_URL}/admin/realms/${RUN}/client-policies/policies" \
        -H 'Content-Type: application/json' \
        -d "${payload}" >/dev/null
    log "Ensured reusable registration tokens for service-account clients in realm ${RUN}."
}

# ── Vcluster credentials ──────────────────────────────────────────────
# Create a Secret in the run's vcluster from KEY=VALUE pairs. The values
# are staged through files in WORK_DIR, so they never appear on a command
# line, in a process listing or in a log.
vcluster_create_secret() {
    local name="$1"
    shift
    local pair key value file
    local -a create_args=()
    for pair in "$@"; do
        key="${pair%%=*}"
        value="${pair#*=}"
        file="${WORK_DIR}/secret-${name}.${key}"
        printf '%s' "${value}" >"${file}"
        create_args+=(--from-file="${key}=${file}")
    done
    kubectl --kubeconfig "${KUBECONFIG}" --namespace "${VCLUSTER_OSAC_NAMESPACE}" \
        create secret generic "${name}" "${create_args[@]}" \
        --dry-run=client -o yaml \
        | kubectl --kubeconfig "${KUBECONFIG}" --namespace "${VCLUSTER_OSAC_NAMESPACE}" apply -f - \
        >/dev/null \
        || die "Cannot create secret ${name} in the vcluster namespace ${VCLUSTER_OSAC_NAMESPACE}; check that the vcluster kubeconfig reaches the vcluster and the namespace exists."
    log "Created secret ${name} in the vcluster namespace ${VCLUSTER_OSAC_NAMESPACE}."
}

# Write the per-run client credentials into the vcluster, in the shape
# the osac chart's service.auth/idp credentials expect. The AAP secret
# reader name is unprefixed on purpose: the AAP bootstrap Job reads the
# literal secret name `aap-fulfillment-secret-reader` from the chart.
write_vcluster_credentials() {
    vcluster_create_secret "${RUN}-fulfillment-controller-credentials" \
        "client-id=osac-controller" \
        "client-secret=${CONTROLLER_CLIENT_SECRET}"
    vcluster_create_secret "${RUN}-osac-ui-backend-credentials" \
        "client-id=osac-ui-backend" \
        "client-secret=${UI_BACKEND_CLIENT_SECRET}"
    vcluster_create_secret "aap-fulfillment-secret-reader" \
        "client-secret=${AAP_SECRET_READER_CLIENT_SECRET}"
}

# ── Phases ────────────────────────────────────────────────────────────
create_realm() {
    render_realm
    import_realm
    wait_for_realm
    set_fixture_user_passwords
    grant_controller_realm_management_roles
    ensure_service_account_registration_policies
    ensure_service_account_registration_token_policy
    write_vcluster_credentials
    log "Keycloak share for run ${RUN} is ready (realm ${RUN})."
}

delete_realm() {
    local token status
    token="$(keycloak_admin_token)" \
        || die "Cannot obtain an admin token from the outer Keycloak at ${KEYCLOAK_URL}; cannot delete realm ${RUN}."
    # 204: deleted. 404: already gone. Anything else is an error.
    status="$(keycloak_admin_curl "${token}" -o /dev/null -w '%{http_code}' -X DELETE \
        "${KEYCLOAK_URL}/admin/realms/${RUN}")" \
        || die "Deleting realm ${RUN} did not answer (HTTP ${status:-none}); check the outer Keycloak at ${KEYCLOAK_URL}."
    case "${status}" in
        204|404) log "Keycloak realm ${RUN} is deleted (HTTP ${status})." ;;
        *) die "Deleting Keycloak realm ${RUN} returned HTTP ${status}." ;;
    esac
}

# ── Main ──────────────────────────────────────────────────────────────
main() {
    parse_arguments "$@"
    require_environment
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"
    mkdir -p "${VCLUSTER_OUT_DIR}"

    fetch_outer_ca
    read_admin_credentials

    case "${ACTION}" in
        create) create_realm ;;
        delete) delete_realm ;;
    esac
}

main "$@"
