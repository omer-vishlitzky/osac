#!/usr/bin/env python3
"""Exercise the vcluster run lifecycle with stubbed siblings and CLIs.

Covers the four scripts in scripts/vcluster/ that own what runs inside a
vcluster, the outer route publication, the per-run values overlay and the
orchestrator:

  - bootstrap-vcluster.sh: in-vcluster bootstrap, secret copies, the AAP
    service account token (source outer kubeconfig, target vcluster
    kubeconfig, token file mode 600, pinned cert-manager version);
  - publish-routes.sh: the pinned helm template values, zero-Route
    rejection, backend discovery preferring the syncer-suffixed service;
  - overlay.sh: every pinned key per suite, the non-empty event topic
    prefix, extra-values passthrough;
  - vcluster-run.sh: the up phase order, abort with the failing phase
    name, the load-bearing down order, the verification scan and the
    BareMetalHost boundary notice.

The sibling scripts (vcluster-runtime.sh, keycloak-realm.sh,
kafka-users.sh, aap-org.sh, openbao-namespace.sh) are replaced by tiny
logging fakes in a sandbox copy of scripts/, so the orchestrator runs
against stubs even though some real siblings exist in the repository.
"""

import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

import yaml

INSTALLER = Path(__file__).resolve().parents[2]
RUN = "run1"
DOMAIN = "apps.example.com"
AAP_URL = "https://aap.example.com"

DEFAULT_RENDER = """\
---
# Source: osac/templates/service.yaml
apiVersion: v1
kind: Service
metadata:
  name: fulfillment-api
  namespace: osac
spec:
  ports:
    - name: external-api
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: fulfillment-api
  namespace: vc-run1
spec:
  host: fulfillment-api-run1.apps.example.com
  to:
    kind: Service
    name: fulfillment-api
  port:
    targetPort: external-api
  tls:
    termination: passthrough
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: fulfillment-internal-api
  namespace: vc-run1
spec:
  host: fulfillment-internal-api-run1.apps.example.com
  to:
    kind: Service
    name: fulfillment-internal-api
  port:
    targetPort: internal-api
  tls:
    termination: passthrough
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: osac-ui
  namespace: vc-run1
spec:
  host: osac-ui-run1.apps.example.com
  to:
    kind: Service
    name: osac-ui
  port:
    targetPort: http
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
---
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: osac-metering-echo-adapter
  namespace: vc-run1
spec:
  host: osac-metering-echo-adapter-run1.apps.example.com
  to:
    kind: Service
    name: osac-metering-echo-adapter
  port:
    targetPort: http
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
"""

NO_ROUTES_RENDER = """\
---
apiVersion: v1
kind: Deployment
metadata:
  name: fulfillment-api
  namespace: osac
"""

KUBECTL_STUB = r"""
full="$*"
kc=""
next=0
log_args=""
skip=0
for a in "$@"; do
  if (( next )); then kc="$a"; next=0; fi
  if (( skip )); then skip=0; continue; fi
  if [[ "$a" == --kubeconfig ]]; then next=1; skip=1; continue; fi
  log_args+=" $a"
done
tag=unknown
if [[ "$kc" == "$MOCK_VC_KUBECONFIG" ]]; then tag=vc
elif [[ "$kc" == "$MOCK_OUTER_KUBECONFIG" ]]; then tag=outer
fi
printf 'kubectl %s%s\n' "$tag" "$log_args" >> "$MOCK_LOG"

if [[ "$tag" == outer ]]; then
  case "$full" in
    *'get route osac-aap'*) echo "aap.example.com"; exit 0 ;;
  esac
  if [[ "$full" == *'get route '* && "$full" == *jsonpath=* ]]; then
    name="" jp="" prev=""
    for a in "$@"; do
      [[ "$prev" == route ]] && name="$a"
      case "$a" in jsonpath=*) jp="$a" ;; esac
      prev="$a"
    done
    case "$jp" in
      *'{.spec.host}'*) echo "${name}-${RUN}.${CLUSTER_DOMAIN}" ;;
      *'{.spec.tls.termination}'*)
        case "$name" in fulfillment-*) echo passthrough ;; *) echo edge ;; esac ;;
      *'{.spec.port.targetPort}'*)
        case "$name" in
          fulfillment-api) echo external-api ;;
          fulfillment-internal-api) echo internal-api ;;
          *) echo http ;;
        esac ;;
      *'{.spec.tls.insecureEdgeTerminationPolicy}'*) echo Redirect ;;
      *'{.spec.to.name}'*) echo "${MOCK_ROUTE_BACKEND:-}" ;;
      *Admitted*) echo "${MOCK_ROUTE_ADMITTED:-True}" ;;
      *) echo "kubectl stub: unhandled route jsonpath: $jp" >&2; exit 1 ;;
    esac
    exit 0
  fi
  case "$full" in
    *'get secret default-ca'*)
      if [[ "$full" == *'go-template={{range $key, $value := .data}}'* ]]; then
        echo "ca.crt tls.crt tls.key "
      else
        echo "b3V0ZXJkYXRh"
      fi
      exit 0 ;;
    *'get secret osac-aap-admin-password'*) echo "cGFzc3dvcmQ="; exit 0 ;;
    *'get configmap ca-bundle'*) echo "Q0EtQlVORExF"; exit 0 ;;
    *'get configmap openshift-service-ca.crt'*) echo "c2VydmljZS1jYQ=="; exit 0 ;;
    *'get namespace '*-hosts*)
      if [[ "${MOCK_HOSTS_NS:-0}" == 1 ]]; then echo "${RUN}-hosts"; exit 0; else exit 1; fi ;;
    *'get kafkausers.kafka.strimzi.io'*) printf '%s\n' "${MOCK_KAFKA_USERS:-}"; exit 0 ;;
    *'get secrets -A'*) printf '%s\n' "${MOCK_SECRETS:-}"; exit 0 ;;
    *'get namespaces'*) printf '%s\n' "${MOCK_NAMESPACES:-}"; exit 0 ;;
    *'get clusterroles'*) printf '%s\n' "${MOCK_CLUSTERROLES:-}"; exit 0 ;;
    *'get clusterrolebindings'*) printf '%s\n' "${MOCK_CLUSTERROLEBINDINGS:-}"; exit 0 ;;
    *'get services'*) printf '%s\n' "${MOCK_VC_SERVICES:-}"; exit 0 ;;
    *'label route '*) exit 0 ;;
    *'patch route '*) exit 0 ;;
    *' apply -f -'*)
      manifest="$(cat)"
      kind="$(awk '/^kind: /{print $2; exit}' <<<"$manifest")"
      name="$(awk '/^  name: /{print $2; exit}' <<<"$manifest")"
      printf 'kubectl %s applied %s %s\n' "$tag" "$kind" "$name" >> "$MOCK_LOG"
      exit 0 ;;
  esac
  echo "kubectl stub: unhandled outer call: $full" >&2
  exit 1
fi

if [[ "$tag" == vc ]]; then
  case "$full" in
    *'--dry-run=client -o yaml'*)
      case "$full" in
        *'create namespace '*) kind=Namespace ;;
        *'create clusterrolebinding '*) kind=ClusterRoleBinding ;;
        *'create serviceaccount '*) kind=ServiceAccount ;;
        *'create secret generic '*) kind=Secret ;;
        *'create configmap '*) kind=ConfigMap ;;
        *) echo "kubectl stub: unhandled dry-run create: $full" >&2; exit 1 ;;
      esac
      printf 'apiVersion: v1\nkind: %s\nmetadata:\n  name: stub\n' "$kind"
      exit 0 ;;
    *' create token '*) echo "${MOCK_CREATE_TOKEN-stub-aap-token-value}"; exit 0 ;;
    *'wait --for=condition=Ready clusterissuer/default-ca'*) exit 0 ;;
    *' delete '*)
      case "${MOCK_VC_DELETE:-ok}" in
        ok) exit 0 ;;
        notfound) echo 'Error from server (NotFound)' >&2; exit 1 ;;
        unreachable) echo 'The connection to the server localhost:6443 was refused' >&2; exit 1 ;;
      esac
      exit 1 ;;
    *' apply -f -'*)
      manifest="$(cat)"
      kind="$(awk '/^kind: /{print $2; exit}' <<<"$manifest")"
      name="$(awk '/^  name: /{print $2; exit}' <<<"$manifest")"
      printf 'kubectl %s applied %s %s\n' "$tag" "$kind" "$name" >> "$MOCK_LOG"
      exit 0 ;;
  esac
  echo "kubectl stub: unhandled vc call: $full" >&2
  exit 1
fi

echo "kubectl stub: unknown kubeconfig: $full" >&2
exit 1
"""

HELM_STUB = r"""
printf 'helm %s\n' "$*" >> "$MOCK_LOG"
case "$1" in
  template) cat "${MOCK_HELM_RENDER:?MOCK_HELM_RENDER must name a render file}" ;;
  upgrade) exit 0 ;;
  list) printf '%s\n' "${MOCK_HELM_RELEASES:-[]}" ;;
  *) echo "helm stub: unhandled: $*" >&2; exit 1 ;;
esac
"""

CURL_STUB = r"""
printf 'curl %s\n' "$*" >> "$MOCK_LOG"
echo "${MOCK_CURL_CODE:-404}"
"""

RM_STUB = r"""
printf 'rm %s\n' "$*" >> "$MOCK_LOG"
exec /usr/bin/rm "$@"
"""

SLEEP_STUB = r"""
printf 'sleep %s\n' "$*" >> "$MOCK_LOG"
"""

SIBLING_STUB = r"""
#!/usr/bin/env bash
set -euo pipefail
printf 'sibling %s %s\n' "$(basename "$0")" "$*" >> "$MOCK_LOG"
if [[ "${MOCK_FAIL_SIBLING:-}" == "$(basename "$0")" ]]; then
  echo "stub failure for $(basename "$0")" >&2
  exit 3
fi
"""

SIBLINGS = (
    "vcluster-runtime.sh",
    "keycloak-realm.sh",
    "kafka-users.sh",
    "aap-org.sh",
    "openbao-namespace.sh",
)


class VclusterRunTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="osac-vcluster-run-test-")
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.log = self.directory / "commands.log"
        self.render_file = self.directory / "render.yaml"
        self.render_file.write_text(DEFAULT_RENDER)
        self.outer_kubeconfig = self.write_file("outer.kubeconfig", "outer cluster\n")
        self.vc_kubeconfig = self.write_file("vc.kubeconfig", "vcluster\n")
        self.out_dir = self.directory / "out"

        # Sandbox copy of scripts/: the orchestrator calls its siblings by
        # SCRIPT_DIR-relative path, so the stubs replace them there (the
        # repository's own siblings, present or not, stay untouched).
        self.sandbox = self.directory / "installer"
        shutil.copytree(INSTALLER / "scripts", self.sandbox / "scripts")
        self.scripts = self.sandbox / "scripts" / "vcluster"
        for sibling in SIBLINGS:
            self.write_script(self.scripts / sibling, SIBLING_STUB)

        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "RUN": RUN,
            "CLUSTER_DOMAIN": DOMAIN,
            "SUITE": "vmaas",
            "REMOTE_KUBECONFIG": str(self.outer_kubeconfig),
            "KUBECONFIG": str(self.vc_kubeconfig),
            "VCLUSTER_OUT_DIR": str(self.out_dir),
            "AAP_CONTROLLER_URL": AAP_URL,
            "MOCK_LOG": str(self.log),
            "MOCK_OUTER_KUBECONFIG": str(self.outer_kubeconfig),
            "MOCK_VC_KUBECONFIG": str(self.vc_kubeconfig),
            "MOCK_HELM_RENDER": str(self.render_file),
        }
        # The optional pass-through inputs overlay.sh adds to the printed
        # command only when set: scrub them from the ambient environment
        # (make exports AAP_LICENSE_FILE with its ?= default; a developer
        # shell may export anything) so every test controls them explicitly
        # through run_script(env=...).
        for name in ("AAP_LICENSE_FILE", "VCLUSTER_EXTRA_VALUES"):
            self.env.pop(name, None)
        self.write_command("kubectl", KUBECTL_STUB)
        self.write_command("helm", HELM_STUB)
        self.write_command("curl", CURL_STUB)
        self.write_command("rm", RM_STUB)
        self.write_command("sleep", SLEEP_STUB)

    # ── helpers ──────────────────────────────────────────────────────────
    def write_file(self, name, content):
        path = self.directory / name
        path.write_text(content)
        return path

    def write_command(self, name, body):
        path = self.bin / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body.lstrip("\n"))
        path.chmod(0o755)
        return path

    def write_script(self, path, body):
        path.write_text(body.lstrip("\n"))
        path.chmod(0o755)
        return path

    def run_script(self, name, *args, env=None):
        merged = dict(self.env)
        merged.update(env or {})
        return subprocess.run(
            ["/bin/bash", str(self.scripts / name), *args],
            env=merged, text=True, capture_output=True, timeout=60,
        )

    def commands(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)

    def commands_text(self):
        return "\n".join(self.commands())

    def assert_in_order(self, *needles):
        commands = self.commands()
        previous = -1
        for needle in needles:
            indexes = [i for i, line in enumerate(commands) if needle in line]
            self.assertTrue(indexes, f"no log line matches {needle!r}; log: {commands}")
            self.assertGreater(indexes[0], previous,
                               f"{needle!r} must come after the previous phase; log: {commands}")
            previous = indexes[0]

    # ── vcluster-run.sh up ───────────────────────────────────────────────
    def test_up_runs_phases_in_order_and_prints_next_steps(self):
        result = self.run_script("vcluster-run.sh", "up", RUN)
        self.assert_success(result)
        self.assert_in_order(
            "sibling vcluster-runtime.sh check",
            "sibling vcluster-runtime.sh create-cluster run1",
            "helm upgrade --install cert-manager oci://quay.io/jetstack/charts/cert-manager",
            "kubectl vc -n osac create token run1-aap --duration 8760h",
            "sibling keycloak-realm.sh create run1",
            "sibling kafka-users.sh create run1",
            "sibling aap-org.sh create run1",
            "sibling openbao-namespace.sh create run1",
        )
        # The overlay phase ran between create-cluster and the bootstrap.
        self.assertTrue((self.out_dir / "instance-values.yaml").is_file())
        self.assertIn(f"make -C {self.sandbox} install-osac PLATFORM=openshift "
                      "PROFILE=vcluster-ci NS=osac", result.stderr)
        self.assertIn("--values ", result.stderr)
        self.assertIn(f"--set service.externalHostname=fulfillment-api-{RUN}.{DOMAIN}",
                      result.stderr)
        self.assertIn("vcluster-publish-routes RUN=run1", result.stderr)

    def test_up_aborts_with_the_failing_phase_name(self):
        result = self.run_script("vcluster-run.sh", "up", RUN,
                                 env={"MOCK_FAIL_SIBLING": "keycloak-realm.sh"})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("phase 'keycloak-realm' FAILED", result.stderr)
        self.assertIn("vcluster-run.sh down run1", result.stderr)
        commands = self.commands()
        self.assertTrue(any("keycloak-realm.sh create run1" in line for line in commands))
        self.assertFalse(any("aap-org.sh create" in line for line in commands))
        self.assertFalse(any("openbao-namespace.sh create" in line for line in commands))

    def test_up_aborts_when_the_bootstrap_cannot_mint_the_token(self):
        result = self.run_script("vcluster-run.sh", "up", RUN,
                                 env={"MOCK_CREATE_TOKEN": ""})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("phase 'bootstrap' FAILED", result.stderr)
        self.assertFalse(any("keycloak-realm.sh create" in line for line in self.commands()))

    # ── vcluster-run.sh down ─────────────────────────────────────────────
    def test_down_tears_down_in_load_bearing_order(self):
        self.out_dir.mkdir()
        (self.out_dir / "kubeconfig").write_text("vcluster\n")
        result = self.run_script("vcluster-run.sh", "down", RUN)
        self.assert_success(result)
        self.assert_in_order(
            "sibling aap-org.sh delete run1",
            "sibling kafka-users.sh delete run1",
            "sibling openbao-namespace.sh delete run1",
            "sibling keycloak-realm.sh delete run1",
            "sibling vcluster-runtime.sh delete-cluster run1",
            "kubectl vc delete clusterrolebinding osac-e2e-system-admin",
            f"rm -rf -- {self.out_dir}",
            "kubectl outer get kafkausers.kafka.strimzi.io",
        )
        self.assertFalse(self.out_dir.exists())

    def test_down_verification_scan_fails_on_leftovers(self):
        self.out_dir.mkdir()
        result = self.run_script("vcluster-run.sh", "down", RUN, env={
            "MOCK_KAFKA_USERS": "osac-kafka/run1-fulfillment-service\nosac-kafka/run10-other\n",
        })
        self.assertNotEqual(result.returncode, 0)
        # The run-anchored leftover is listed; run10 is not run1.
        self.assertIn("kafkauser osac-kafka/run1-fulfillment-service", result.stderr)
        self.assertNotIn("run10-other", result.stderr)
        self.assertIn("left objects behind", result.stderr)

    def test_down_verification_scan_covers_helm_releases_and_realm(self):
        self.out_dir.mkdir()
        result = self.run_script("vcluster-run.sh", "down", RUN, env={
            "MOCK_HELM_RELEASES": '[{"name": "run1", "namespace": "vc-run1"}]',
            "MOCK_CURL_CODE": "200",
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("helm release vc-run1/run1", result.stderr)
        self.assertIn("keycloak realm run1 (HTTP 200)", result.stderr)

    def test_down_verification_scan_passes_clean(self):
        self.out_dir.mkdir()
        result = self.run_script("vcluster-run.sh", "down", RUN, env={
            "MOCK_KAFKA_USERS": "osac-kafka/run10-other\n",
            "MOCK_NAMESPACES": "osac-kafka\nrun10\n",
        })
        self.assert_success(result)
        self.assertIn("found nothing named after run run1", result.stderr)

    def test_down_names_the_bmh_boundary_without_touching_the_namespace(self):
        self.out_dir.mkdir()
        result = self.run_script("vcluster-run.sh", "down", RUN, env={
            "MOCK_HOSTS_NS": "1",
            "MOCK_NAMESPACES": "run1-hosts\n",
        })
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("setup-virtual-bmh.sh", result.stderr)
        self.assertIn("does not touch that namespace", result.stderr)
        self.assertIn("namespace run1-hosts", result.stderr)
        self.assertFalse(any("delete namespace run1-hosts" in line for line in self.commands()))

    # ── bootstrap-vcluster.sh ────────────────────────────────────────────
    def test_bootstrap_installs_pinned_cert_manager_and_copies_secrets(self):
        result = self.run_script("bootstrap-vcluster.sh", "create", RUN)
        self.assert_success(result)
        commands = self.commands()
        self.assertTrue(any(
            line.startswith("helm upgrade --install cert-manager "
                            "oci://quay.io/jetstack/charts/cert-manager "
                            "--version v1.20.0 ")
            for line in commands), commands)
        # The CA secret is read from the outer kubeconfig and created in
        # the vcluster's cert-manager namespace (where cert-manager reads
        # ClusterIssuer CA secrets); the AAP password goes to osac.
        self.assertTrue(any("kubectl outer -n cert-manager get secret default-ca" in line
                            for line in commands), commands)
        self.assertTrue(any("kubectl vc -n cert-manager create secret generic default-ca" in line
                            for line in commands), commands)
        self.assertTrue(any("kubectl outer -n osac get secret osac-aap-admin-password" in line
                            for line in commands), commands)
        self.assertFalse(any("kubectl vc -n osac get secret osac-aap-admin-password" in line
                             for line in commands), commands)
        self.assertTrue(any("kubectl vc -n osac create secret generic osac-aap-admin-password" in line
                            for line in commands), commands)
        self.assertTrue(any("kubectl vc applied ClusterIssuer default-ca" in line
                            for line in commands), commands)
        self.assertTrue(any("kubectl vc wait --for=condition=Ready clusterissuer/default-ca "
                            "--timeout=120s" in line for line in commands), commands)
        # The AAP token file exists, carries the minted token and is 600.
        token_file = self.out_dir / "aap-token"
        self.assertEqual(token_file.read_text(), "stub-aap-token-value")
        self.assertEqual(token_file.stat().st_mode & 0o777, 0o600)

    def test_bootstrap_delete_tolerates_missing_and_unreachable_vcluster(self):
        for mode, message in (("notfound", "already gone"),
                              ("unreachable", "unreachable")):
            with self.subTest(mode=mode):
                self.log.write_text("")
                result = self.run_script("bootstrap-vcluster.sh", "delete", RUN,
                                         env={"MOCK_VC_DELETE": mode})
                self.assert_success(result)
                self.assertIn(message, result.stderr)
                self.assert_in_order(
                    "kubectl vc delete clusterrolebinding osac-e2e-system-admin",
                    "kubectl vc delete clusterrolebinding run1-aap",
                    "kubectl vc -n osac delete serviceaccount run1-aap",
                    "kubectl vc -n osac delete secret run1-aap-vcluster-token",
                )

    # ── overlay.sh ───────────────────────────────────────────────────────
    def read_overlay(self):
        path = self.out_dir / "instance-values.yaml"
        self.assertTrue(path.is_file(), f"{path} was not rendered")
        return yaml.safe_load(path.read_text())

    def test_overlay_vmaas_carries_every_pinned_key(self):
        result = self.run_script("overlay.sh", "render", RUN)
        self.assert_success(result)
        values = self.read_overlay()
        self.assertEqual(values["global"]["instanceId"], RUN)
        self.assertEqual(values["global"]["eventTopicPrefix"], f"{RUN}.events.")
        self.assertNotEqual(values["global"]["eventTopicPrefix"], "")
        credentials = [
            item["secret"]["name"]
            for block in (values["service"]["auth"]["controllerCredentials"],
                          values["service"]["idp"]["credentials"],
                          values["service"]["vault"]["credentials"])
            for item in block
        ]
        self.assertEqual(credentials, [f"{RUN}-fulfillment-controller-credentials"] * 3)
        connection_names = [
            item["secret"]["name"]
            for item in values["service"]["database"]["connection"]
        ]
        self.assertEqual(connection_names, [f"{RUN}-db-config", f"{RUN}-db-client-cert"])
        self.assertEqual(
            values["service"]["kafka"]["connection"][0]["secret"]["name"],
            f"{RUN}-fulfillment-service-kafka")
        self.assertEqual(values["service"]["vault"]["namespace"], RUN)
        self.assertEqual(values["service"]["vault"]["keycloakIssuerUrl"],
                         f"https://keycloak-keycloak.{DOMAIN}/realms/{RUN}")
        self.assertEqual(
            [item["secret"]["name"] for item in values["metering"]["database"]["connection"]],
            [f"{RUN}-db-metering-config", f"{RUN}-db-metering-client-cert"])
        self.assertEqual(values["ui"]["auth"]["oidcIssuerURL"],
                         f"https://keycloak-keycloak.{DOMAIN}/realms/{RUN}")
        self.assertEqual(values["ui"]["auth"]["serviceAccount"]["credentialsSecret"],
                         f"{RUN}-osac-ui-backend-credentials")
        self.assertEqual(values["operator"]["fulfillment"]["credentials"]["secretName"],
                         f"{RUN}-fulfillment-controller-credentials")
        self.assertEqual(values["operator"]["aap"]["organization"], RUN)
        self.assertEqual(values["operator"]["aap"]["templatePrefix"], RUN)
        self.assertEqual(values["operator"]["aap"]["url"], f"{AAP_URL}/api/controller")
        self.assertEqual(values["aap"]["controllerUrl"], AAP_URL)
        self.assertEqual(values["aap"]["configAsCode"]["jobCredential"], f"{RUN}-vcluster")
        # vmaas carries no bare-metal keys.
        self.assertNotIn("bmf", values)
        self.assertNotIn("instanceGroups", values["aap"])

    def test_overlay_bmaas_and_caas_carry_bmf_keys(self):
        for suite, cluster_fulfillment in (("bmaas", True), ("caas", False)):
            with self.subTest(suite=suite):
                self.log.write_text("")
                result = self.run_script("overlay.sh", "render", RUN, env={"SUITE": suite})
                self.assert_success(result)
                values = self.read_overlay()
                self.assertEqual(values["bmf"]["metal3"]["enabled"], True)
                self.assertEqual(values["bmf"]["metal3"]["namespace"], f"{RUN}-hosts")
                self.assertEqual(values["bmf"]["env"]["aapUrl"], f"{AAP_URL}/api/controller")
                self.assertEqual(values["bmf"]["env"]["aapTemplatePrefix"], RUN)
                self.assertEqual(values["bmf"]["secretAPI"]["issuerUrl"],
                                 f"https://keycloak-keycloak.{DOMAIN}/realms/{RUN}")
                self.assertEqual(values["bmf"]["secretAPI"]["credentialsSecret"],
                                 f"{RUN}-fulfillment-controller-credentials")
                # The instance-group keys continue the single aap block.
                self.assertEqual(values["aap"]["controllerUrl"], AAP_URL)
                self.assertEqual(
                    "clusterFulfillment" in values["aap"].get("instanceGroups", {}),
                    cluster_fulfillment)
                if cluster_fulfillment:
                    self.assertEqual(
                        values["aap"]["instanceGroups"]["clusterFulfillment"]["enabled"],
                        True)

    def test_overlay_prints_the_install_command(self):
        result = self.run_script("overlay.sh", "render", RUN)
        self.assert_success(result)
        command = next(line for line in result.stderr.splitlines() if line.startswith("make -C "))
        self.assertIn(f"make -C {self.sandbox} install-osac PLATFORM=openshift "
                      "PROFILE=vcluster-ci NS=osac", command)
        self.assertIn(f"KUBECONFIG={self.out_dir}/kubeconfig", command)
        self.assertIn(f"REMOTE_KUBECONFIG={self.outer_kubeconfig}", command)
        self.assertIn(f"CLUSTER_DOMAIN={DOMAIN}", command)
        self.assertIn(f'EXTRA_HELM_ARGS="--values {self.out_dir}/instance-values.yaml', command)
        self.assertIn(f"--set service.externalHostname=fulfillment-api-{RUN}.{DOMAIN}", command)
        self.assertIn(f"--set service.internalHostname=fulfillment-internal-api-{RUN}.{DOMAIN}",
                      command)
        self.assertIn(f"--set ui.externalHostname=osac-ui-{RUN}.{DOMAIN}", command)
        self.assertIn(f"--set ui.auth.oidcIssuerURL=https://keycloak-keycloak.{DOMAIN}"
                      f"/realms/{RUN}", command)
        self.assertNotIn("AAP_LICENSE_FILE", command)
        # AAP_LICENSE_FILE is included when the caller exports it.
        result = self.run_script("overlay.sh", "render", RUN,
                                 env={"AAP_LICENSE_FILE": "/tmp/license.zip"})
        self.assert_success(result)
        command = next(line for line in result.stderr.splitlines() if line.startswith("make -C "))
        self.assertIn("AAP_LICENSE_FILE=/tmp/license.zip", command)

    def test_overlay_passes_extra_values_through_and_rejects_missing_files(self):
        extra = self.write_file("extra-values.yaml", "# lab-specific values\n")
        result = self.run_script("overlay.sh", "render", RUN,
                                 env={"VCLUSTER_EXTRA_VALUES": str(extra)})
        self.assert_success(result)
        command = next(line for line in result.stderr.splitlines() if line.startswith("make -C "))
        self.assertIn(f"--values {extra}", command)
        result = self.run_script("overlay.sh", "render", RUN,
                                 env={"VCLUSTER_EXTRA_VALUES": str(self.directory / "missing.yaml")})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("VCLUSTER_EXTRA_VALUES", result.stderr)

    def test_overlay_resolves_the_aap_route_from_the_outer_cluster(self):
        result = self.run_script("overlay.sh", "render", RUN,
                                 env={"AAP_CONTROLLER_URL": ""})
        self.assert_success(result)
        self.assertIn("kubectl outer -n osac get route osac-aap", self.commands_text())
        values = self.read_overlay()
        self.assertEqual(values["aap"]["controllerUrl"], "https://aap.example.com")

    # ── publish-routes.sh ────────────────────────────────────────────────
    def test_publish_routes_pre_install_uses_pinned_template_and_predicted_backends(self):
        self.assert_success(self.run_script("overlay.sh", "render", RUN))
        result = self.run_script("publish-routes.sh", "create", RUN, "--pre-install")
        self.assert_success(result)
        commands = self.commands()
        helm_template = next(line for line in commands if line.startswith("helm template "))
        for pinned in (
                "-f values/vmaas-ci/instance.yaml",
                "-f values/vcluster-ci/instance.yaml",
                "-f values/vcluster-ci/vmaas.yaml",
                f"--set-string global.instanceId={RUN}",
                f"--set-string global.clusterDomain={DOMAIN}",
                f"--set service.externalHostname=fulfillment-api-{RUN}.{DOMAIN}",
                "--set service.remoteRoutes.enabled=true",
                f"--set-string service.remoteRoutes.namespace=vc-{RUN}",
        ):
            self.assertIn(pinned, helm_template)
        self.assertTrue(any("kubectl outer apply -f -" in line for line in commands), commands)
        # Backends are the predicted syncer names, and no admission wait runs.
        for component in ("fulfillment-api", "fulfillment-internal-api",
                          "osac-ui", "osac-metering-echo-adapter"):
            self.assertTrue(any(
                f"patch route {component}" in line
                and f"{component}-x-osac-x-{RUN}" in line
                for line in commands), commands)
        self.assertFalse(any("Admitted" in line for line in commands))

    def test_publish_routes_discovers_syncer_suffixed_services(self):
        self.assert_success(self.run_script("overlay.sh", "render", RUN))
        services = "\n".join(
            f"{component}\n{component}-x-osac-x-{RUN}" for component in
            ("fulfillment-api", "fulfillment-internal-api", "osac-ui",
             "osac-metering-echo-adapter"))
        result = self.run_script("publish-routes.sh", "create", RUN,
                                 env={"MOCK_VC_SERVICES": services})
        self.assert_success(result)
        commands = self.commands()
        for component in ("fulfillment-api", "fulfillment-internal-api",
                          "osac-ui", "osac-metering-echo-adapter"):
            patched = [line for line in commands if f"patch route {component}" in line]
            self.assertEqual(len(patched), 1, commands)
            self.assertIn(f"{component}-x-osac-x-{RUN}", patched[0])
            self.assertNotIn(f'"name":"{component}"', patched[0])
        # The post-install mode waits for admission on every route.
        self.assertEqual(sum("Admitted" in line for line in commands), 4)

    def test_publish_routes_fails_without_route_documents(self):
        self.assert_success(self.run_script("overlay.sh", "render", RUN))
        result = self.run_script("publish-routes.sh", "create", RUN,
                                 env={"MOCK_HELM_RENDER": str(
                                     self.write_file("no-routes.yaml", NO_ROUTES_RENDER))})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no Route documents", result.stderr)

    def test_publish_routes_fails_when_the_install_created_no_services(self):
        self.assert_success(self.run_script("overlay.sh", "render", RUN))
        result = self.run_script("publish-routes.sh", "create", RUN)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("No service for fulfillment-api", result.stderr)


if __name__ == "__main__":
    unittest.main()
