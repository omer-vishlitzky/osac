#!/usr/bin/env python3
"""Exercise the vcluster shared-services scripts with stub clusters and APIs.

Runs the real create/delete phases of keycloak-realm.sh, kafka-users.sh,
aap-org.sh and openbao-namespace.sh against bash stubs for kubectl, helm,
curl, openssl and bao. The stubs log every argument they receive to
MOCK_LOG, so the tests can assert ordering and the pinned render values;
because the scripts pass every secret through files instead of command
lines, the full argument log also proves no secret value leaks.
"""

import base64
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


INSTALLER = Path(__file__).resolve().parents[2]
VCLUSTER = INSTALLER / "scripts/vcluster"
KEYCLOAK = VCLUSTER / "keycloak-realm.sh"
KAFKA = VCLUSTER / "kafka-users.sh"
AAP = VCLUSTER / "aap-org.sh"
OPENBAO = VCLUSTER / "openbao-namespace.sh"

RUN = "pr2100v1"
DOMAIN = "apps.ci.example"
AAP_HOST = f"osac-aap.{DOMAIN}"
KEYCLOAK_BASE = "https://keycloak.keycloak.svc.cluster.local"


def b64(text):
    return base64.b64encode(text.encode()).decode()


KUBECTL_STUB = r"""
set -uo pipefail
printf 'kubectl %s\n' "$*" >> "$MOCK_LOG"

positional=()
out="" label="" ns="" last=""
while (( $# )); do
  a="$1"; shift
  if [[ -n "$last" ]]; then
    case "$last" in
      ns) ns="$a" ;;
      out) out="$a" ;;
      label) label="$a" ;;
    esac
    last=""
    continue
  fi
  case "$a" in
    --kubeconfig|--container|-f|--field-selector) last=skip ;;
    --namespace|-n) last=ns ;;
    -o) last=out ;;
    -l|--selector) last=label ;;
    -i|--ignore-not-found|--overwrite) ;;
    *) positional+=("$a") ;;
  esac
done
set -- "${positional[@]}"
cmd="${1:-}"

not_found() {
  echo "Error from server (NotFound): ${1} not found" >&2
  exit 1
}

case "$cmd" in
  get)
    resource="$2"; name="${3:-}"
    case "$resource" in
      route)
        [[ -n "$MOCK_AAP_ROUTE_HOST" ]] || exit 1
        echo "$MOCK_AAP_ROUTE_HOST"
        ;;
      configmap)
        echo "$MOCK_CA_BUNDLE_B64"
        ;;
      pods)
        echo "$MOCK_OPENBAO_POD"
        ;;
      kafkauser)
        if [[ -n "$label" ]]; then
          [[ -f "$MOCK_KAFKAUSER_LIST" ]] && cat "$MOCK_KAFKAUSER_LIST"
          exit 0
        fi
        if grep -qx "kafkauser.kafka.strimzi.io/${name}" "$MOCK_KAFKAUSER_LIST" 2>/dev/null; then
          echo "kafkauser.kafka.strimzi.io/${name}"
        else
          not_found "kafkausers.kafka.strimzi.io \"${name}\""
        fi
        ;;
      secret)
        case "$name" in
          default-ca)
            echo "$MOCK_OUTER_CA_B64"
            ;;
          keycloak-admin-credentials)
            if [[ "$out" == *default-user-password* ]]; then
              echo "$MOCK_DEFAULT_USER_PASSWORD_B64"
            elif [[ "$out" == *admin-password* ]]; then
              echo "$MOCK_KC_ADMIN_PASSWORD_B64"
            else
              echo "kubectl stub: unexpected key for $name: $out" >&2; exit 1
            fi
            ;;
          osac-aap-api-token)
            echo "$MOCK_AAP_TOKEN_B64"
            ;;
          osac-aap-admin-password)
            echo "$MOCK_AAP_ADMIN_PASSWORD_B64"
            ;;
          *)
            # Strimzi-generated secrets of the shared Kafka namespace.
            if [[ "$ns" != osac-kafka ]]; then
              echo "kubectl stub: unhandled secret $name in namespace ${ns:-default}" >&2; exit 1
            fi
            grep -qx "secret/${name}" "$MOCK_KAFKA_SECRET_LIST" 2>/dev/null \
              || not_found "secrets \"${name}\""
            if [[ "$out" == *'{.data.password}'* ]]; then
              echo "$MOCK_STRIMZI_PASSWORD_B64"
            elif [[ "$out" == *range* ]]; then
              echo "password "
            elif [[ "$out" == "name" ]]; then
              echo "secret/${name}"
            else
              echo "kubectl stub: unexpected output format for $name: $out" >&2; exit 1
            fi
            ;;
        esac
        ;;
      *)
        echo "kubectl stub: unhandled resource $resource" >&2; exit 1
        ;;
    esac
    ;;
  apply)
    cat >/dev/null
    echo "applied"
    ;;
  create)
    # create secret generic NAME --from-file=... --dry-run=client -o yaml
    echo "apiVersion: v1"
    echo "kind: Secret"
    echo "metadata:"
    echo "  name: ${3}"
    ;;
  delete)
    resource="$2"; name="$3"
    case "$resource" in
      kafkauser)
        list="$MOCK_KAFKAUSER_LIST"
        line="kafkauser.kafka.strimzi.io/${name}"
        ;;
      secret)
        list="$MOCK_KAFKA_SECRET_LIST"
        line="secret/${name}"
        ;;
      *)
        echo "kubectl stub: unhandled delete $resource" >&2; exit 1
        ;;
    esac
    tmp="${list}.tmp"
    grep -vx "$line" "$list" >"$tmp" 2>/dev/null || true
    mv "$tmp" "$list"
    echo "deleted"
    ;;
  label)
    ;;
  exec)
    # exec -i POD --container server -- sh -s ARG...
    # Run the stdin script with bash, mapping the in-pod bootstrap and CA
    # paths onto test files; the bao stub on PATH answers the calls.
    script_args=()
    seen_separator=0
    for a in "${positional[@]:2}"; do
      if (( ! seen_separator )); then
        [[ "$a" == "--" ]] && seen_separator=1
        continue
      fi
      case "$a" in
        /vault/data/bootstrap.json) a="$MOCK_BAO_BOOTSTRAP" ;;
        /vault/ca/bundle.pem) a="$MOCK_BAO_CA" ;;
      esac
      script_args+=("$a")
    done
    script_file="$(mktemp)"
    cat >"$script_file"
    bash "$script_file" "${script_args[@]:2}"
    exit $?
    ;;
  *)
    echo "kubectl stub: unhandled command $cmd" >&2; exit 1
    ;;
esac
"""

CURL_STUB = r"""
set -uo pipefail
printf 'curl %s\n' "$*" >> "$MOCK_LOG"

method="GET"
url=""
write_out=""
output_file=""
data_binary=""
data_inline=""
fail_with_body=0
qs=()

while (( $# )); do
  a="$1"; shift
  val=""
  case "$a" in
    -X|-w|-o|-H|-d|--data-binary|--data-urlencode|--cacert|--connect-timeout|--max-time|--config|-K|-u)
      val="${1:-}"; shift ;;
    -s|-sS|-S|--silent|--show-error|-G) ;;
    *) url="$a" ;;
  esac
  case "$a" in
    -X) method="$val" ;;
    -w) write_out="$val" ;;
    -o) output_file="$val" ;;
    --data-binary) data_binary="$val" ;;
    -d) data_inline="$val" ;;
    --data-urlencode) qs+=("$val") ;;
    --fail-with-body) fail_with_body=1 ;;
  esac
done

if (( ${#qs[@]} )); then
  sep="?"
  [[ "$url" == *"?"* ]] && sep="&"
  joined=""
  for item in "${qs[@]}"; do joined+="${item}&"; done
  url="${url}${sep}${joined%&}"
fi

keycloak_base="${MOCK_KEYCLOAK_BASE:-https://keycloak.keycloak.svc.cluster.local}"
aap_base="${MOCK_AAP_BASE:-https://osac-aap.apps.ci.example}"
if [[ "$url" == "$keycloak_base"* ]]; then
  path="${url#"$keycloak_base"}"
elif [[ "$url" == "$aap_base"* ]]; then
  path="${url#"$aap_base"}"
else
  echo "curl stub: unhandled URL ${url}" >&2
  exit 1
fi
qpath="${path%%\?*}"
query="${path#"$qpath"}"

if [[ -n "${MOCK_CAPTURE_BODIES:-}" ]]; then
  if [[ -n "$data_binary" ]]; then
    printf '%s %s\n' "${method} ${qpath}" "$(cat "${data_binary#@}")" >> "$MOCK_CAPTURE_BODIES"
  elif [[ -n "$data_inline" ]]; then
    printf '%s %s\n' "${method} ${qpath}" "$data_inline" >> "$MOCK_CAPTURE_BODIES"
  fi
fi

respond() {
  status="$1"; body="$2"
  if (( fail_with_body )) && (( status >= 400 )); then
    printf '%s\n' "$body" >&2
    exit 22
  fi
  if [[ -n "$output_file" ]]; then
    printf '%s' "$body" >"$output_file"
  else
    printf '%s' "$body"
  fi
  if [[ -n "$write_out" ]]; then
    w="${write_out//%\{http_code\}/$status}"
    w="${w//\\n/$'\n'}"
    printf '%s' "$w"
  fi
  exit 0
}

if [[ "$url" == "$keycloak_base"* ]]; then
  run="${MOCK_RUN:?}"
  case "$method $qpath" in
    "POST /realms/master/protocol/openid-connect/token")
      if [[ "${MOCK_KEYCLOAK_TOKEN_FAILURE:-0}" == 1 ]]; then
        respond 503 "token endpoint down"
      fi
      respond 200 '{"access_token":"stub-admin-access-token"}'
      ;;
    "DELETE /admin/realms/$run")
      respond "${MOCK_KEYCLOAK_DELETE_STATUS:-204}" ""
      ;;
    "POST /admin/realms")
      respond "${MOCK_KEYCLOAK_IMPORT_STATUS:-201}" "${MOCK_KEYCLOAK_IMPORT_BODY:-}"
      ;;
    "GET /admin/realms/$run")
      respond 200 '{"realm":"stub"}'
      ;;
  esac
  case "$method $qpath" in
    "GET /admin/realms/$run/users")
      respond 200 '[{"id":"user-1"}]'
      ;;
    "PUT /admin/realms/$run/users/"*"/reset-password")
      respond 204 ""
      ;;
    "GET /admin/realms/$run/clients")
      case "$query" in
        *clientId=realm-management*) respond 200 '[{"id":"rm-1","clientId":"realm-management"}]' ;;
        *clientId=osac-controller*) respond 200 '[{"id":"ctrl-1","clientId":"osac-controller"}]' ;;
        *) respond 200 '[]' ;;
      esac
      ;;
    "GET /admin/realms/$run/clients/rm-1/roles/"*)
      role="${qpath##*/}"
      respond 200 "{\"id\":\"role-${role}\",\"name\":\"${role}\"}"
      ;;
    "GET /admin/realms/$run/clients/ctrl-1/service-account-user")
      respond 200 '{"id":"sa-1"}'
      ;;
    "POST /admin/realms/$run/users/sa-1/role-mappings/clients/rm-1"|"DELETE /admin/realms/$run/users/sa-1/role-mappings/clients/rm-1")
      respond 204 ""
      ;;
    "GET /admin/realms/$run/components")
      respond 200 '[{"id":"comp-mappers","providerId":"allowed-protocol-mappers","subType":"authenticated","config":{"allowed-protocol-mapper-types":["oidc-user-property-mapper"]}},{"id":"comp-templates","providerId":"allowed-client-templates","subType":"authenticated","config":{"allowed-client-scopes":["profile"]}}]'
      ;;
    "PUT /admin/realms/$run/components/"*)
      respond 204 ""
      ;;
    "GET /admin/realms/$run/client-policies/profiles")
      respond 200 '{"profiles":[]}'
      ;;
    "PUT /admin/realms/$run/client-policies/profiles")
      respond 204 ""
      ;;
    "GET /admin/realms/$run/client-policies/policies")
      respond 200 '{"policies":[]}'
      ;;
    "PUT /admin/realms/$run/client-policies/policies")
      respond 204 ""
      ;;
  esac
  echo "curl stub: unhandled Keycloak endpoint ${method} ${qpath}" >&2
  exit 1
fi

if [[ "${MOCK_AAP_UNREACHABLE:-0}" == 1 ]]; then
  echo "curl: (7) Failed to connect to ${aap_base}" >&2
  exit 7
fi
case "$method $qpath" in
  "GET /api/controller/v2/organizations/")
    if [[ "${MOCK_AAP_ORG_EXISTS:-0}" == 1 ]]; then
      respond 200 '{"count":1,"results":[{"id":1}]}'
    fi
    respond 200 '{"count":0,"results":[]}'
    ;;
  "POST /api/controller/v2/organizations/")
    respond 201 '{"id":1}'
    ;;
  "GET /api/controller/v2/credential_types/")
    respond 200 '{"count":1,"results":[{"id":3}]}'
    ;;
  "GET /api/controller/v2/credentials/")
    if [[ "${MOCK_AAP_CRED_EXISTS:-0}" == 1 ]]; then
      respond 200 '{"count":1,"results":[{"id":5}]}'
    fi
    respond 200 '{"count":0,"results":[]}'
    ;;
  "POST /api/controller/v2/credentials/"|"PATCH /api/controller/v2/credentials/"*)
    respond 201 '{"id":5}'
    ;;
  "GET /api/controller/v2/schedules/")
    if [[ "${MOCK_AAP_SCHEDULES_STATUS:-200}" != "200" ]]; then
      respond "${MOCK_AAP_SCHEDULES_STATUS}" "error page"
    fi
    respond 200 "$(cat "${MOCK_AAP_SCHEDULES:?}")"
    ;;
  "DELETE /api/controller/v2/schedules/"*)
    respond "${MOCK_AAP_SCHEDULE_DELETE_STATUS:-204}" ""
    ;;
  *)
    echo "curl stub: unhandled AAP endpoint ${method} ${qpath}" >&2
    exit 1
    ;;
esac
"""

BAO_STUB = r"""
set -uo pipefail
printf 'bao %s\n' "$*" >> "$MOCK_LOG"
state="${MOCK_BAO_STATE:?}"
case "$1" in
  namespace)
    case "$2" in
      list)
        if [[ -s "$state" ]]; then
          sed 's|$|/|' "$state"
          exit 0
        fi
        echo "No namespaces found" >&2
        exit 2
        ;;
      create)
        echo "$3" >>"$state"
        ;;
      delete)
        tmp="${state}.tmp"
        grep -vx "$3" "$state" >"$tmp" 2>/dev/null || true
        mv "$tmp" "$state"
        ;;
    esac
    ;;
  auth)
    auth_state="${MOCK_BAO_AUTH_STATE:?}"
    case "$2" in
      list)
        run="${3#-namespace=}"
        if grep -qx "$run" "$auth_state" 2>/dev/null; then
          echo "jwt/"
          exit 0
        fi
        exit 1
        ;;
      enable)
        run="${3#-namespace=}"
        echo "$run" >>"$auth_state"
        ;;
    esac
    ;;
  read)
    echo '{"data":{"type":"jwt"}}'
    ;;
  policy|write)
    ;;
  *)
    echo "bao stub: unhandled command $1" >&2
    exit 1
    ;;
esac
exit 0
"""


class OuterServicesTests(unittest.TestCase):
    OUTER_CA = "-----BEGIN CERTIFICATE-----\nstub outer ca\n-----END CERTIFICATE-----\n"
    KC_ADMIN_PASSWORD = "kc-admin-password-value"
    DEFAULT_USER_PASSWORD = "default-user-password-value"
    STRIMZI_PASSWORD = "strimzi-password-value"
    AAP_API_TOKEN = "aap-api-token-value"
    AAP_ADMIN_PASSWORD = "aap-admin-password-value"
    AAP_VCLUSTER_TOKEN = "aap-vcluster-token-value"
    BAO_ROOT_TOKEN = "bao-root-token-value"
    KC_ACCESS_TOKEN = "stub-admin-access-token"

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="osac-outer-services-test-")
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.log = self.directory / "commands.log"
        self.run = RUN
        self.domain = DOMAIN

        # The run's output directory, as the vcluster bootstrap writes it.
        self.out = self.directory / "out"
        self.out.mkdir()
        (self.out / "instance-values.yaml").write_text(
            "global:\n  instanceId: %s\n" % self.run)
        (self.out / "aap-token").write_text(self.AAP_VCLUSTER_TOKEN)
        self.remote = self.directory / "remote.kubeconfig"
        self.remote.write_text("outer cluster config\n")
        self.vcluster = self.directory / "vcluster.kubeconfig"
        self.vcluster.write_text("vcluster config\n")

        # Outer-cluster state the stubs serve.
        self.kafkauser_list = self.directory / "kafkausers.list"
        self.kafkauser_list.write_text("")
        self.secret_list = self.directory / "kafka-secrets.list"
        self.secret_list.write_text("")
        self.helm_render = self.directory / "helm-render.yaml"
        self.write_helm_render()
        self.bao_state = self.directory / "bao-state"
        self.bao_state.write_text("")
        self.bao_auth_state = self.directory / "bao-auth-state"
        self.bao_auth_state.write_text("")
        self.bao_bootstrap = self.directory / "bootstrap.json"
        self.bao_bootstrap.write_text(json.dumps({"root_token": self.BAO_ROOT_TOKEN}))
        self.bao_ca = self.directory / "bundle.pem"
        self.bao_ca.write_text("-----BEGIN CERTIFICATE-----\nstub bao ca\n")
        self.schedules = self.directory / "schedules.json"
        self.schedules.write_text(json.dumps({"count": 0, "results": []}))
        self.bodies = self.directory / "curl-bodies.log"
        self.bodies.write_text("")

        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "MOCK_LOG": str(self.log),
            "REMOTE_KUBECONFIG": str(self.remote),
            "KUBECONFIG": str(self.vcluster),
            "CLUSTER_DOMAIN": self.domain,
            "SUITE": "vmaas",
            "VCLUSTER_OUT_DIR": str(self.out),
            "MOCK_RUN": self.run,
            "MOCK_KEYCLOAK_BASE": KEYCLOAK_BASE,
            "MOCK_AAP_BASE": f"https://{AAP_HOST}",
            "MOCK_OUTER_CA_B64": b64(self.OUTER_CA),
            "MOCK_KC_ADMIN_PASSWORD_B64": b64(self.KC_ADMIN_PASSWORD),
            "MOCK_DEFAULT_USER_PASSWORD_B64": b64(self.DEFAULT_USER_PASSWORD),
            "MOCK_STRIMZI_PASSWORD_B64": b64(self.STRIMZI_PASSWORD),
            "MOCK_AAP_TOKEN_B64": b64(self.AAP_API_TOKEN),
            "MOCK_AAP_ADMIN_PASSWORD_B64": b64(self.AAP_ADMIN_PASSWORD),
            "MOCK_AAP_ROUTE_HOST": AAP_HOST,
            "MOCK_CA_BUNDLE_B64": b64("-----BEGIN CERTIFICATE-----\nstub bundle\n"),
            "MOCK_OPENBAO_POD": "openbao-0",
            "MOCK_KAFKAUSER_LIST": str(self.kafkauser_list),
            "MOCK_KAFKA_SECRET_LIST": str(self.secret_list),
            "MOCK_HELM_RENDER": str(self.helm_render),
            "MOCK_BAO_STATE": str(self.bao_state),
            "MOCK_BAO_AUTH_STATE": str(self.bao_auth_state),
            "MOCK_BAO_BOOTSTRAP": str(self.bao_bootstrap),
            "MOCK_BAO_CA": str(self.bao_ca),
            "MOCK_AAP_SCHEDULES": str(self.schedules),
            "MOCK_CAPTURE_BODIES": str(self.bodies),
            "MOCK_SECRET_COUNTER": str(self.directory / "secret-counter"),
            "GOTOOLCHAIN": "local",
        }
        for name in ("KEYCLOAK_URL", "AAP_CONTROLLER_URL", "AAP_INSTANCE"):
            self.env.pop(name, None)

        self.write_command("kubectl", KUBECTL_STUB)
        self.write_command("oc", 'exec "$(dirname "$0")/kubectl" "$@"')
        self.write_command("curl", CURL_STUB)
        self.write_command("bao", BAO_STUB)
        self.write_command("helm", """
set -euo pipefail
printf 'helm %s\\n' "$*" >> "$MOCK_LOG"
if [[ "$1 $2" == "template osac" ]]; then
  cat "${MOCK_HELM_RENDER:?}"
  exit 0
fi
echo "helm stub: unexpected invocation: $*" >&2
exit 1
""")
        self.write_command("openssl", """
set -euo pipefail
printf 'openssl %s\\n' "$*" >> "$MOCK_LOG"
counter_file="${MOCK_SECRET_COUNTER:?}"
n=1
if [[ -f "$counter_file" ]]; then n=$(( $(cat "$counter_file") + 1 )); fi
echo "$n" >"$counter_file"
printf 'stub-secret-%d' "$n"
""")
        python = sys.executable or shutil.which("python3")
        self.assertIsNotNone(python, "python3 must be available")
        self.write_command("python3", f'exec {shlex.quote(python)} "$@"')
        self.write_command("sleep", 'printf "sleep %s\\n" "$*" >> "$MOCK_LOG"')

    def write_command(self, name, body):
        path = self.bin / name
        path.write_text("#!/usr/bin/env bash\n" + body + "\n")
        path.chmod(0o755)
        return path

    def write_helm_render(self, names=None):
        if names is None:
            names = [
                f"{self.run}-fulfillment-service",
                f"{self.run}-osac-metering",
                f"{self.run}-osac-metering-echo-adapter",
            ]
        docs = []
        for name in names:
            docs.append(
                "---\n"
                "# Source: charts/osac/templates/kafka-user.yaml\n"
                "apiVersion: kafka.strimzi.io/v1\n"
                "kind: KafkaUser\n"
                "metadata:\n"
                f"  name: {name}\n"
                "  namespace: osac-kafka\n"
                "  labels:\n"
                "    strimzi.io/cluster: osac-kafka\n"
                "spec:\n"
                "  authentication:\n"
                "    type: scram-sha-512\n"
            )
        self.helm_render.write_text("".join(docs) if docs else "# no KafkaUsers here\n")

    def seed_kafka_state(self):
        """The post-create state: three run-labelled users and secrets."""
        self.kafkauser_list.write_text(
            "".join(f"kafkauser.kafka.strimzi.io/{self.run}-{suffix}\n" for suffix in (
                "fulfillment-service", "osac-metering", "osac-metering-echo-adapter")))
        self.secret_list.write_text(
            "".join(f"secret/{self.run}-{suffix}\n" for suffix in (
                "fulfillment-service", "osac-metering", "osac-metering-echo-adapter")))

    def run_script(self, script, action, run=None, env=None):
        merged = dict(self.env)
        if env:
            merged.update(env)
        return subprocess.run(
            ["/bin/bash", str(script), action, self.run if run is None else run],
            env=merged, text=True, capture_output=True, timeout=120,
        )

    def commands(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def log_text(self):
        return self.log.read_text() if self.log.exists() else ""

    def matching(self, predicate):
        return [line for line in self.commands() if predicate(line)]

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)

    def assert_no_secrets_leaked(self, *results):
        """No secret value may appear in the stubs' full argument log or
        in the scripts' own output: the scripts pass every secret through
        files, so full-argument logging is safe by design."""
        texts = [self.log_text()] + [r.stderr + r.stdout for r in results]
        secrets = [
            self.KC_ADMIN_PASSWORD, self.DEFAULT_USER_PASSWORD,
            self.STRIMZI_PASSWORD, self.AAP_API_TOKEN, self.AAP_ADMIN_PASSWORD,
            self.AAP_VCLUSTER_TOKEN, self.BAO_ROOT_TOKEN, self.KC_ACCESS_TOKEN,
            "stub-secret-1", "stub-secret-2", "stub-secret-3",
            "stub-secret-4", "stub-secret-5",
        ]
        for secret in secrets:
            for text in texts:
                self.assertNotIn(secret, text,
                                 "a secret value leaked into logs or output")

    # ── Keycloak ──────────────────────────────────────────────────────

    def test_keycloak_create_imports_realm_resolving_placeholders(self):
        result = self.run_script(KEYCLOAK, "create")
        self.assert_success(result)
        commands = self.commands()

        # Delete-then-POST ordering: a stale realm must be gone before the
        # import, and the import status is verified explicitly.
        deletes = [i for i, line in enumerate(commands)
                   if " -X DELETE " in line and f"/admin/realms/{self.run}" in line]
        posts = [i for i, line in enumerate(commands)
                 if " -X POST " in line and "/admin/realms " in line]
        self.assertTrue(deletes, "the stale realm must be deleted before the import")
        self.assertTrue(posts, "the realm must be imported with a POST")
        self.assertLess(deletes[0], posts[0])

        # The rendered realm: renamed to the run, ids stripped, every
        # placeholder resolved (no literal __OSAC_ markers left).
        realm_posts = [line for line in self.bodies.read_text().splitlines()
                       if line.startswith("POST /admin/realms ")]
        self.assertEqual(len(realm_posts), 1)
        realm = realm_posts[0]
        self.assertNotIn("__OSAC_", realm)
        self.assertIn(f'"realm": "{self.run}"', realm)
        # Every embedded id field was stripped: Keycloak assigns its own.
        self.assertNotIn('"id":', realm)
        self.assertIn("stub-secret-1", realm)
        self.assertIn(f"https://osac-ui-{self.run}.{self.domain}", realm)

        # Fixture passwords: the realm's non-service-account users were
        # reset through the admin API.
        resets = [line for line in commands if "/reset-password" in line]
        self.assertTrue(resets, "fixture user passwords must be reset")

        # The realm-management roles and registration policies were
        # configured.
        self.assertTrue(self.matching(
            lambda l: "role-mappings/clients/rm-1" in l and " -X POST " in l))
        self.assertTrue(self.matching(
            lambda l: "role-mappings/clients/rm-1" in l and " -X DELETE " in l))
        self.assertTrue(self.matching(lambda l: "/components/comp-mappers" in l))
        self.assertTrue(self.matching(lambda l: "/client-policies/profiles" in l))
        self.assertTrue(self.matching(lambda l: "/client-policies/policies" in l))

        # The vcluster credential secrets, on the vcluster kubeconfig.
        for name in (f"{self.run}-fulfillment-controller-credentials",
                     f"{self.run}-osac-ui-backend-credentials",
                     "aap-fulfillment-secret-reader"):
            creates = [line for line in commands
                       if "create secret generic" in line and name in line]
            self.assertTrue(creates, f"secret {name} must be created in the vcluster")
            self.assertIn(str(self.vcluster), creates[0])

        # No secret is persisted to a file: the client secrets live in the
        # realm and the vcluster Secrets only.
        self.assertFalse((self.out / "client-secrets.env").exists())

        self.assert_no_secrets_leaked(result)

    def test_keycloak_create_fails_on_html_200_lookalike(self):
        # A proxy answering 200 with an HTML page must not pass as a
        # successful realm import: the import requires HTTP 201.
        result = self.run_script(KEYCLOAK, "create", env={
            "MOCK_KEYCLOAK_IMPORT_STATUS": "200",
            "MOCK_KEYCLOAK_IMPORT_BODY": "<html><body>login page</body></html>",
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected 201", result.stderr)
        self.assert_no_secrets_leaked(result)

    def test_keycloak_create_fails_without_admin_token(self):
        result = self.run_script(KEYCLOAK, "create", env={
            "MOCK_KEYCLOAK_TOKEN_FAILURE": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("admin token", result.stderr)
        self.assert_no_secrets_leaked(result)

    def test_keycloak_delete_removes_realm(self):
        result = self.run_script(KEYCLOAK, "delete")
        self.assert_success(result)
        self.assertTrue(self.matching(
            lambda l: " -X DELETE " in l and f"/admin/realms/{self.run}" in l))
        self.assert_no_secrets_leaked(result)

    def test_keycloak_delete_tolerates_missing_realm(self):
        result = self.run_script(KEYCLOAK, "delete", env={
            "MOCK_KEYCLOAK_DELETE_STATUS": "404"})
        self.assert_success(result)

    # ── Kafka ─────────────────────────────────────────────────────────

    def test_kafka_create_renders_applies_and_copies(self):
        # Strimzi has already generated the users' secrets (the wait must
        # find them ready).
        self.seed_kafka_state()
        result = self.run_script(KAFKA, "create")
        self.assert_success(result)
        commands = self.commands()

        # The extraction render carries the pinned values interface.
        helm = [line for line in commands if line.startswith("helm ")]
        self.assertEqual(len(helm), 1)
        for fragment in (
                "template osac charts/osac",
                "-f values/vmaas-ci/instance.yaml",
                "-f values/vcluster-ci/instance.yaml",
                "-f values/vcluster-ci/vmaas.yaml",
                f"--set-string global.instanceId={self.run}",
                f"--set-string global.clusterDomain={self.domain}",
                f"--set service.externalHostname=fulfillment-api-{self.run}.{self.domain}",
                f"--set service.internalHostname=fulfillment-internal-api-{self.run}.{self.domain}",
                f"--set ui.externalHostname=osac-ui-{self.run}.{self.domain}",
                "--set kafka.remoteUsers.enabled=true",
                f"--set aap.controllerUrl=https://{AAP_HOST}"):
            self.assertIn(fragment, helm[0])

        # Applied to the outer cluster with an explicit namespace, then
        # labelled with the run identity.
        self.assertTrue(self.matching(
            lambda l: l.startswith(f"kubectl --kubeconfig {self.remote}")
            and "apply -f -" in l and "osac-kafka" in l))
        for suffix in ("fulfillment-service", "osac-metering",
                       "osac-metering-echo-adapter"):
            self.assertTrue(self.matching(
                lambda l: "label kafkauser" in l
                and f"{self.run}-{suffix}" in l
                and f"osac.openshift.io/instance={self.run}" in l),
                f"KafkaUser {self.run}-{suffix} must carry the instance label")

        # The fulfillment connection secret lands in the vcluster's osac
        # namespace with the chart's expected shape.
        connection = [line for line in commands
                      if "create secret generic" in line
                      and f"{self.run}-fulfillment-service-kafka" in line]
        self.assertTrue(connection)
        self.assertIn(str(self.vcluster), connection[0])
        self.assertIn("--from-file=brokers=", connection[0])
        self.assertIn("--from-file=user=", connection[0])
        self.assertIn("--from-file=password=", connection[0])

        # The metering users' secrets are copied verbatim into the
        # vcluster's osac-kafka namespace.
        for suffix in ("osac-metering", "osac-metering-echo-adapter"):
            copies = [line for line in commands
                      if "create secret generic" in line
                      and f"{self.run}-{suffix}" in line]
            self.assertTrue(copies, f"secret {self.run}-{suffix} must be copied")
            self.assertIn(str(self.vcluster), copies[0])

        self.assert_no_secrets_leaked(result)

    def test_kafka_create_fails_without_kafkauser_documents(self):
        self.write_helm_render(names=[])
        result = self.run_script(KAFKA, "create")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no KafkaUser", result.stderr)

    def test_kafka_create_fails_without_fulfillment_user(self):
        self.write_helm_render(names=[f"{self.run}-osac-metering"])
        result = self.run_script(KAFKA, "create")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"{self.run}-fulfillment-service", result.stderr)

    def test_kafka_delete_removes_users_before_secrets(self):
        self.seed_kafka_state()
        result = self.run_script(KAFKA, "delete")
        self.assert_success(result)
        commands = self.commands()

        user_deletes = [i for i, line in enumerate(commands)
                        if "delete kafkauser" in line]
        secret_deletes = [i for i, line in enumerate(commands)
                          if "delete secret" in line]
        self.assertEqual(len(user_deletes), 3)
        self.assertEqual(len(secret_deletes), 3)
        # The KafkaUsers go first: Strimzi recreates a user's secret while
        # the KafkaUser still exists.
        self.assertLess(max(user_deletes), min(secret_deletes))

        # Everything run-owned is gone (waited absent).
        self.assertEqual(self.kafkauser_list.read_text(), "")
        self.assertEqual(self.secret_list.read_text(), "")
        self.assertTrue(self.matching(
            lambda l: f"-l osac.openshift.io/instance={self.run}" in l))

    def test_kafka_delete_without_users_succeeds(self):
        result = self.run_script(KAFKA, "delete")
        self.assert_success(result)
        self.assertIn("nothing to delete", result.stderr)

    # ── AAP ───────────────────────────────────────────────────────────

    def test_aap_create_precreates_org_and_credential(self):
        result = self.run_script(AAP, "create")
        self.assert_success(result)
        commands = self.commands()
        base = f"https://{AAP_HOST}/api/controller/v2"

        # The controller URL was discovered from the outer route.
        self.assertTrue(self.matching(
            lambda l: "get route osac-aap" in l and "osac" in l))

        # Organization create-if-missing.
        self.assertTrue(self.matching(
            lambda l: f"{base}/organizations/?name={self.run}" in l))
        self.assertTrue(self.matching(
            lambda l: " -X POST " in l and f"{base}/organizations/" in l))

        # Credential created (not patched) with the vcluster bearer token.
        self.assertTrue(self.matching(
            lambda l: f"{base}/credentials/?name={self.run}-vcluster" in l))
        self.assertTrue(self.matching(
            lambda l: " -X POST " in l and f"{base}/credentials/" in l))
        credential_posts = [line for line in self.bodies.read_text().splitlines()
                            if line.startswith(f"POST /api/controller/v2/credentials/")]
        self.assertEqual(len(credential_posts), 1)
        payload = json.loads(credential_posts[0][len("POST /api/controller/v2/credentials/ "):])
        self.assertEqual(payload["name"], f"{self.run}-vcluster")
        self.assertEqual(payload["inputs"]["bearer_token"], self.AAP_VCLUSTER_TOKEN)
        self.assertEqual(payload["inputs"]["host"],
                         f"https://{self.run}.vc-{self.run}.svc.cluster.local")
        self.assertIs(payload["inputs"]["verify_ssl"], False)

        self.assert_no_secrets_leaked(result)

    def test_aap_create_reuses_existing_org(self):
        result = self.run_script(AAP, "create", env={"MOCK_AAP_ORG_EXISTS": "1"})
        self.assert_success(result)
        self.assertFalse(self.matching(
            lambda l: "POST /api/controller/v2/organizations/" in l))
        self.assertIn("already exists", result.stderr)

    def test_aap_create_refreshes_existing_credential(self):
        result = self.run_script(AAP, "create", env={"MOCK_AAP_CRED_EXISTS": "1"})
        self.assert_success(result)
        self.assertTrue(self.matching(
            lambda l: " -X PATCH " in l and "/credentials/5/" in l))
        self.assertFalse(self.matching(
            lambda l: " -X POST " in l and "/credentials/" in l))

    def test_aap_delete_removes_only_run_prefixed_schedules(self):
        self.schedules.write_text(json.dumps({"count": 4, "results": [
            {"id": 11, "name": f"{self.run}-sync"},
            {"id": 12, "name": f"x{self.run}-sync"},
            {"id": 13, "name": f"{self.run}0-sync"},
            {"id": 14, "name": "nightly-other"},
        ]}))
        result = self.run_script(AAP, "delete")
        self.assert_success(result)
        commands = self.commands()
        self.assertTrue([line for line in commands
                         if f"/api/controller/v2/schedules/?name__icontains={self.run}" in line
                         and "page_size=200" in line])
        deleted = [line for line in commands
                   if " -X DELETE " in line and "/schedules/" in line]
        self.assertEqual(len(deleted), 1)
        self.assertIn("/schedules/11/", deleted[0])
        self.assertIn(f"Deleted AAP schedule {self.run}-sync", result.stderr)

    def test_aap_delete_warns_when_unreachable(self):
        result = self.run_script(AAP, "delete", env={"MOCK_AAP_UNREACHABLE": "1"})
        self.assert_success(result)
        self.assertIn("schedules", result.stderr)
        self.assertIn("stay in place", result.stderr)
        self.assertFalse(self.matching(lambda l: " -X DELETE " in l and "/schedules/" in l))

    def test_aap_delete_warns_when_route_is_missing(self):
        # An unreadable AAP route is an unreachable AAP for the delete
        # phase: a warning, never a teardown failure.
        result = self.run_script(AAP, "delete", env={"MOCK_AAP_ROUTE_HOST": ""})
        self.assert_success(result)
        self.assertIn("stay in place", result.stderr)
        self.assertFalse(self.matching(lambda l: " -X DELETE " in l and "/schedules/" in l))

    def test_aap_delete_warns_on_non_200_listing(self):
        result = self.run_script(AAP, "delete", env={
            "MOCK_AAP_SCHEDULES_STATUS": "401"})
        self.assert_success(result)
        self.assertIn("HTTP 401", result.stderr)
        self.assertFalse(self.matching(lambda l: " -X DELETE " in l and "/schedules/" in l))

    def test_aap_create_fails_when_unreachable(self):
        result = self.run_script(AAP, "create", env={"MOCK_AAP_UNREACHABLE": "1"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("organization", result.stderr)

    def test_aap_create_requires_vcluster_token(self):
        (self.out / "aap-token").unlink()
        result = self.run_script(AAP, "create")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("aap-token", result.stderr)

    # ── OpenBao ───────────────────────────────────────────────────────

    def test_openbao_create_wires_namespace_and_auth(self):
        result = self.run_script(OPENBAO, "create")
        self.assert_success(result)
        commands = self.commands()
        issuer = f"https://keycloak-keycloak.{self.domain}/realms/{self.run}"

        self.assertIn(f"bao namespace create {self.run}", commands)
        self.assertIn(f"bao auth enable -namespace={self.run} -path=jwt jwt", commands)
        self.assertIn(f"bao policy write -namespace={self.run} lifecycle /tmp/lifecycle-policy.hcl",
                      commands)
        self.assertTrue(self.matching(
            lambda l: l.startswith(f"bao write -namespace={self.run} auth/jwt/config")
            and f"oidc_discovery_url={issuer}" in l
            and "oidc_discovery_ca_pem=@" in l
            and "default_role=lifecycle" in l))
        self.assertTrue(self.matching(
            lambda l: l.startswith(f"bao write -namespace={self.run} auth/jwt/role/lifecycle")
            and "role_type=jwt" in l and "bound_audiences=osac-api" in l
            and "user_claim=sub" in l and "token_ttl=1h" in l))

        # The root token never left the pod: it was parsed inside the
        # exec from the bootstrap file, so it is in neither the stubs'
        # argument log nor the script's own output.
        self.assertNotIn(self.BAO_ROOT_TOKEN, self.log_text())
        self.assertNotIn(self.BAO_ROOT_TOKEN, result.stderr + result.stdout)

    def test_openbao_create_tolerates_existing_namespace(self):
        self.bao_state.write_text(f"{self.run}\n")
        self.bao_auth_state.write_text(f"{self.run}\n")
        result = self.run_script(OPENBAO, "create")
        self.assert_success(result)
        self.assertIn("already exists", result.stderr)
        self.assertNotIn(f"bao namespace create {self.run}", self.commands())
        self.assertNotIn(f"bao auth enable -namespace={self.run} -path=jwt jwt",
                         self.commands())

    def test_openbao_delete_removes_namespace(self):
        self.bao_state.write_text(f"{self.run}\n")
        result = self.run_script(OPENBAO, "delete")
        self.assert_success(result)
        self.assertIn(f"bao namespace delete {self.run}", self.commands())
        self.assertNotIn(self.run, self.bao_state.read_text())
        self.assertNotIn(self.BAO_ROOT_TOKEN,
                         self.log_text() + result.stderr + result.stdout)

    def test_openbao_delete_absent_namespace_succeeds(self):
        result = self.run_script(OPENBAO, "delete")
        self.assert_success(result)
        self.assertIn("nothing to delete", result.stderr)
        self.assertNotIn(f"bao namespace delete {self.run}", self.commands())

    # ── Shared validation ─────────────────────────────────────────────

    def test_run_name_is_validated(self):
        for bad in ("Bad-Run", "with_underscore", "waytoolongrunname", ""):
            with self.subTest(run=bad):
                result = self.run_script(KEYCLOAK, "create", run=bad)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("Run name", result.stderr)

    def test_remote_kubeconfig_is_required(self):
        env = dict(self.env)
        env.pop("REMOTE_KUBECONFIG")
        result = subprocess.run(
            ["/bin/bash", str(KEYCLOAK), "create", self.run],
            env=env, text=True, capture_output=True, timeout=30)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("REMOTE_KUBECONFIG", result.stderr)

    def test_unknown_action_is_rejected(self):
        result = self.run_script(KEYCLOAK, "destroy")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Unknown action", result.stderr)


if __name__ == "__main__":
    unittest.main()
