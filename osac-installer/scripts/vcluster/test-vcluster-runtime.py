#!/usr/bin/env python3
"""Exercise the vcluster runtime wrapper with stubbed cluster commands."""

import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
INSTALLER = SCRIPTS.parent
RUNTIME = SCRIPTS / "vcluster-runtime.sh"
TEMPLATE = SCRIPTS / "values.yaml.template"
RUN = "run1"
DOMAIN = "apps.ci.example.com"
ORDERS_NAMESPACE = "osac"


class VclusterRuntimeTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="osac-vcluster-runtime-test-")
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.bin = self.directory / "bin"
        self.bin.mkdir()
        self.log = self.directory / "commands.log"
        self.outer_kubeconfig = self.directory / "outer.kubeconfig"
        self.outer_kubeconfig.write_text("stub outer kubeconfig\n")
        self.out_dir = self.directory / "out"
        self.env = {
            **os.environ,
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "MOCK_LOG": str(self.log),
            "REMOTE_KUBECONFIG": str(self.outer_kubeconfig),
            "CLUSTER_DOMAIN": DOMAIN,
            "VCLUSTER_OUT_DIR": str(self.out_dir),
            "MOCK_RUN_NAME": RUN,
            "MOCK_UID_RANGE": "1000670000/10000",
            "MOCK_UID_EMPTY_ATTEMPTS": "0",
            "MOCK_DNS_IP": "172.30.0.10",
            "MOCK_NS_EXISTS": "0",
            "MOCK_ORDERS_LABEL": "missing",
            "MOCK_RELEASES": "",
            "MOCK_ROUTE_EXISTS": "0",
            "MOCK_ROUTE_CREATE_FAILURE": "0",
            "MOCK_HELM_FAILURE": "0",
            "MOCK_CONNECT_FAILURE": "0",
            "MOCK_VERIFY_FAILURE": "0",
        }
        for name in ("RUN", "VCLUSTER_CHART_VERSION", "VCLUSTER_UID_POLL_TIMEOUT"):
            self.env.pop(name, None)
        self.write_command("jq", "exit 0")
        self.write_command("curl", "exit 0")
        self.write_command("openssl", "exit 0")
        self.write_command("python3", "exit 0")
        self.write_command("sleep", 'printf "sleep %s\\n" "$*" >> "$MOCK_LOG"')
        self.write_command("helm", """
printf 'helm %s\\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == list ]]; then
  printf '%s\\n' "$MOCK_RELEASES"
  exit 0
fi
if [[ "$MOCK_HELM_FAILURE" == 1 ]]; then
  case "${1:-}" in
    upgrade|uninstall)
      printf 'helm %s failed\\n' "${1:-}" >&2
      exit 1
      ;;
  esac
fi
if [[ "${1:-}" == upgrade ]]; then
  previous=""
  for argument in "$@"; do
    if [[ "$previous" == --values ]]; then
      if grep -q '__[A-Z_]*__' "$argument"; then
        printf 'helm values contain placeholders\\n' >> "$MOCK_LOG"
      else
        printf 'helm values fully rendered\\n' >> "$MOCK_LOG"
      fi
    fi
    previous="$argument"
  done
fi
exit 0
""")
        self.write_command("kubectl", """
printf 'kubectl %s\\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == "--kubeconfig" ]]; then shift 2; fi
if [[ "${1:-}" == "--namespace" ]]; then shift 2; fi
if [[ "${1:-} ${2:-}" == "get namespace" ]]; then
  if [[ "${3:-}" == "-o" || -z "${3:-}" ]]; then
    # Cluster-scoped listing with the minted vcluster kubeconfig.
    if [[ "$MOCK_VERIFY_FAILURE" == 1 ]]; then
      printf 'error: the minted kubeconfig cannot reach the vcluster API\\n' >&2
      exit 1
    fi
    printf 'namespace/default\\n'
    exit 0
  fi
  namespace="$3"
  if [[ "${4:-}" == "-o" && "${5:-}" == name ]]; then
    if [[ "$namespace" == vc-* && "$MOCK_NS_EXISTS" == 1 ]]; then
      printf 'namespace/%s\\n' "$namespace"
      exit 0
    fi
    printf 'Error from server (NotFound): namespaces "%s" not found\\n' "$namespace" >&2
    exit 1
  fi
  case "$*" in
    *uid-range*)
      attempts="${MOCK_LOG}.uid-attempts"
      attempt=0
      if [[ -f "$attempts" ]]; then attempt=$(cat "$attempts"); fi
      attempt=$((attempt + 1))
      printf '%s\\n' "$attempt" > "$attempts"
      if (( attempt > MOCK_UID_EMPTY_ATTEMPTS )) && [[ -n "$MOCK_UID_RANGE" ]]; then
        printf '%s\\n' "$MOCK_UID_RANGE"
      fi
      exit 0
      ;;
    *metadata.labels*)
      case "$MOCK_ORDERS_LABEL" in
        missing)
          printf 'Error from server (NotFound): namespaces "%s" not found\\n' "$namespace" >&2
          exit 1
          ;;
        unlabelled) exit 0 ;;
        self) printf '%s\\n' "$MOCK_RUN_NAME"; exit 0 ;;
        *) printf '%s\\n' "$MOCK_ORDERS_LABEL"; exit 0 ;;
      esac
      ;;
    *status.phase*) printf 'Active\\n'; exit 0 ;;
  esac
  exit 0
fi
case "${1:-} ${2:-}" in
  "create namespace") printf 'created namespace %s\\n' "$3" >> "$MOCK_LOG"; exit 0 ;;
  "delete namespace") printf 'deleted namespace %s\\n' "$3" >> "$MOCK_LOG"; exit 0 ;;
  "label namespace") printf 'labelled namespace %s\\n' "$3" >> "$MOCK_LOG"; exit 0 ;;
  "create rolebinding") printf 'rolebinding manifest yaml\\n'; exit 0 ;;
  "get route")
    if [[ "$MOCK_ROUTE_EXISTS" == 1 ]]; then
      printf 'route.route.openshift.io/vcluster-api\\n'
      exit 0
    fi
    printf 'Error from server (NotFound): routes "vcluster-api" not found\\n' >&2
    exit 1
    ;;
  "get service") printf '%s\\n' "$MOCK_DNS_IP"; exit 0 ;;
esac
if [[ "${1:-}" == apply ]]; then
  printf 'applied manifest: ' >> "$MOCK_LOG"
  cat >> "$MOCK_LOG"
  exit 0
fi
if [[ "${1:-}" == wait ]]; then
  printf 'wait ok\\n' >> "$MOCK_LOG"
  exit 0
fi
exit 0
""")
        self.write_command("oc", """
printf 'oc %s\\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" == "--kubeconfig" ]]; then shift 2; fi
if [[ "${1:-}" == "--namespace" ]]; then shift 2; fi
case "${1:-} ${2:-}" in
  "get namespace")
    if [[ "$*" == *status.phase* ]]; then printf 'Active\\n'; exit 0; fi
    if [[ "$*" == *"-o name"* ]]; then printf 'namespace/%s\\n' "${3:-}"; exit 0; fi
    exit 0
    ;;
  "create route")
    if [[ "$MOCK_ROUTE_CREATE_FAILURE" == 1 ]]; then
      printf 'route creation failed\\n' >&2
      exit 1
    fi
    printf 'route.route.openshift.io/vcluster-api created\\n'
    exit 0
    ;;
esac
exit 0
""")
        self.write_command("vcluster", """
printf 'vcluster %s\\n' "$*" >> "$MOCK_LOG"
if [[ "${1:-}" != connect ]]; then exit 0; fi
if [[ "$MOCK_CONNECT_FAILURE" == 1 ]]; then
  printf 'vcluster connect failed\\n' >&2
  exit 1
fi
# stdout is redirected into the kubeconfig file: include a sentinel token
# that must never appear in any log or diagnostic.
printf 'apiVersion: v1\\nkind: Config\\nuser:\\n  token: SECRET-VCLUSTER-TOKEN\\n'
""")

    def write_command(self, name, body):
        path = self.bin / name
        path.write_text("#!/usr/bin/env bash\nset -euo pipefail\n" + body + "\n")
        path.chmod(0o755)
        return path

    def run_shell(self, command, runtime=None):
        return subprocess.run(
            ["/bin/bash", "-c", f"source {shlex.quote(str(runtime or RUNTIME))}; {command}"],
            env=self.env, text=True, capture_output=True, timeout=15,
        )

    def run_check(self):
        return subprocess.run(
            ["/bin/bash", str(RUNTIME), "check"],
            env=self.env, text=True, capture_output=True, timeout=15,
        )

    def commands(self):
        return self.log.read_text().splitlines() if self.log.exists() else []

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)

    def sandbox_runtime(self, template_extra=None):
        """Copy the runtime, lib.sh and the template into a sandbox directory."""
        sandbox = self.directory / "sandbox"
        scripts = sandbox / "scripts"
        (scripts / "vcluster").mkdir(parents=True)
        shutil.copy(SCRIPTS.parent / "lib.sh", scripts / "lib.sh")
        shutil.copy(SCRIPTS.parent / "oc.sh", scripts / "oc.sh")
        shutil.copy(RUNTIME, scripts / "vcluster" / "vcluster-runtime.sh")
        template = scripts / "vcluster" / "values.yaml.template"
        shutil.copy(TEMPLATE, template)
        if template_extra:
            with template.open("a") as handle:
                handle.write(template_extra)
        return scripts / "vcluster" / "vcluster-runtime.sh"

    # ── check ────────────────────────────────────────────────────────────────
    def isolate_path(self):
        """Keep only the stub directory on PATH, with the tools the script needs."""
        self.env["PATH"] = str(self.bin)
        for command in ("dirname",):
            (self.bin / command).symlink_to(shutil.which(command))

    def test_check_lists_every_missing_tool(self):
        self.isolate_path()
        for name in ("vcluster", "jq", "openssl"):
            (self.bin / name).unlink()
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing required tools: vcluster jq openssl", result.stderr)

    def test_check_requires_readable_remote_kubeconfig(self):
        self.isolate_path()
        self.env.pop("REMOTE_KUBECONFIG")
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("REMOTE_KUBECONFIG is not set", result.stderr)
        self.env["REMOTE_KUBECONFIG"] = str(self.directory / "absent.kubeconfig")
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not a readable file", result.stderr)

    def test_check_requires_cluster_domain(self):
        self.isolate_path()
        self.env.pop("CLUSTER_DOMAIN")
        result = self.run_check()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("CLUSTER_DOMAIN is not set", result.stderr)

    def test_check_passes_with_all_tools(self):
        self.isolate_path()
        result = self.run_check()
        self.assert_success(result)
        self.assertIn("All vcluster prerequisites met", result.stderr)

    # ── create-cluster ───────────────────────────────────────────────────────
    def test_create_cluster_phase_ordering(self):
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        commands = self.commands()
        kubeconfig = self.env["REMOTE_KUBECONFIG"]
        out = self.env["VCLUSTER_OUT_DIR"]
        namespace = commands.index(f"kubectl --kubeconfig {kubeconfig} get namespace vc-{RUN} -o name")
        creation = commands.index(f"kubectl --kubeconfig {kubeconfig} create namespace vc-{RUN}")
        labelling = next(i for i, c in enumerate(commands)
                         if c.startswith(f"kubectl --kubeconfig {kubeconfig} label namespace vc-{RUN}"))
        rolebinding = next(i for i, c in enumerate(commands) if "create rolebinding" in c)
        apply = next(i for i, c in enumerate(commands) if c.endswith("--namespace vc-%s apply -f -" % RUN))
        uid_read = next(i for i, c in enumerate(commands) if "uid-range" in c)
        dns_read = commands.index(
            f"kubectl --kubeconfig {kubeconfig} --namespace openshift-dns"
            f" get service dns-default -o jsonpath={{.spec.clusterIP}}")
        helm_install = next(i for i, c in enumerate(commands) if c.startswith("helm upgrade --install"))
        values_rendered = commands.index("helm values fully rendered")
        pod_wait = next(i for i, c in enumerate(commands) if "wait --for=condition=ready pod" in c)
        route = next(i for i, c in enumerate(commands) if "create route passthrough" in c)
        connect = next(i for i, c in enumerate(commands) if c.startswith(f"vcluster connect {RUN} "))
        verify = commands.index(f"kubectl --kubeconfig {out}/kubeconfig get namespace -o name")
        orders_apply = commands.index(f"kubectl --kubeconfig {kubeconfig} apply -f -")
        self.assertLess(namespace, creation)
        self.assertLess(creation, labelling)
        self.assertLess(labelling, rolebinding)
        # The RoleBinding pipe runs both stubs concurrently, so the
        # create-rolebinding and apply log lines can interleave; each is
        # only asserted against the surrounding phases.
        self.assertLess(rolebinding, uid_read)
        self.assertLess(apply, uid_read)
        self.assertLess(uid_read, dns_read)
        self.assertLess(dns_read, helm_install)
        self.assertLess(helm_install, values_rendered)
        self.assertLess(values_rendered, pod_wait)
        self.assertLess(pod_wait, route)
        self.assertLess(route, connect)
        self.assertLess(connect, verify)
        self.assertLess(verify, orders_apply)
        # The orders namespace manifest carries the run-ownership label.
        log_text = self.log.read_text()
        self.assertIn("name: osac", log_text)
        self.assertIn("osac.openshift.io/instance: run1", log_text)

    def test_create_cluster_reuses_existing_namespace_and_route(self):
        self.env["MOCK_NS_EXISTS"] = "1"
        self.env["MOCK_ROUTE_EXISTS"] = "1"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        commands = self.commands()
        self.assertFalse(any("create namespace" in c for c in commands))
        self.assertFalse(any("create route passthrough" in c for c in commands))
        self.assertTrue(any(c.startswith(f"helm upgrade --install {RUN}") for c in commands))
        self.assertTrue(any("create rolebinding" in c for c in commands))

    def test_rendered_values_have_all_substitutions(self):
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        content = (self.out_dir / "vcluster-values.yaml").read_text()
        self.assertIn("fsGroup: 1000670000", content)
        self.assertIn("runAsUser: 1000670000", content)
        self.assertIn("runAsNonRoot: true", content)
        self.assertIn("https://run1.vc-run1.svc.cluster.local", content)
        self.assertIn(f"vcluster-api-{RUN}.{DOMAIN}", content)
        self.assertIn("vc-run1.svc.cluster.local:1053", content)
        self.assertIn("forward . 172.30.0.10", content)
        self.assertNotIn("__", content)
        self.assertIn("helm values fully rendered", self.log.read_text())
        self.assertNotIn("helm values contain placeholders", self.log.read_text())

    def test_kubeconfig_is_written_with_mode_600_and_verified(self):
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        kubeconfig = self.out_dir / "kubeconfig"
        self.assertEqual(kubeconfig.stat().st_mode & 0o777, 0o600)
        self.assertIn("SECRET-VCLUSTER-TOKEN", kubeconfig.read_text())
        self.assertIn(
            f"kubectl --kubeconfig {kubeconfig} get namespace -o name", self.commands())

    def test_helm_install_command_shape(self):
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        kubeconfig = self.env["REMOTE_KUBECONFIG"]
        line = next(c for c in self.commands() if c.startswith("helm upgrade --install"))
        self.assertTrue(line.startswith(f"helm upgrade --install {RUN} vcluster"), line)
        self.assertIn("--repo https://charts.loft.sh", line)
        self.assertIn("--version 0.36.1", line)
        self.assertIn("--repository-config=", line)
        self.assertIn(f"--namespace vc-{RUN}", line)
        self.assertIn(f"--values {self.out_dir}/vcluster-values.yaml", line)
        self.assertIn("--wait --timeout 10m", line)
        self.assertIn(f"--kubeconfig {kubeconfig}", line)

    def test_chart_version_is_configurable(self):
        self.env["VCLUSTER_CHART_VERSION"] = "9.9.9"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        line = next(c for c in self.commands() if c.startswith("helm upgrade --install"))
        self.assertIn("--version 9.9.9", line)

    def test_out_dir_is_configurable(self):
        custom = self.directory / "custom-out"
        self.env["VCLUSTER_OUT_DIR"] = str(custom)
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        self.assertTrue((custom / "vcluster-values.yaml").is_file())
        self.assertTrue((custom / "kubeconfig").is_file())

    def test_route_uses_named_https_port_and_service(self):
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        line = next(c for c in self.commands() if "create route passthrough" in c)
        self.assertIn(f"--service {RUN}", line)
        self.assertIn("--port https", line)
        self.assertIn(f"--hostname vcluster-api-{RUN}.{DOMAIN}", line)

    def test_run_name_validation_rejects_bad_names(self):
        for name in ("Run1", "run-1", "run_1", "waytoolongrun1", "run 1"):
            with self.subTest(name=name):
                self.log.write_text("")
                result = self.run_shell(f"create_cluster {shlex.quote(name)}")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("must be 1-12 lowercase letters and digits", result.stderr)
                self.assertEqual(self.commands(), [])

    def test_missing_run_name_fails_loudly(self):
        for command in ("create_cluster", "delete_cluster", "create_cluster ''"):
            with self.subTest(command=command):
                self.log.write_text("")
                result = self.run_shell(command)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("No run name given", result.stderr)
                self.assertEqual(self.commands(), [])

    def test_run_name_from_environment(self):
        self.env["RUN"] = RUN
        result = self.run_shell("create_cluster")
        self.assert_success(result)
        self.assertTrue((self.out_dir / "kubeconfig").is_file())

    def test_unsubstituted_placeholder_guard_fires(self):
        runtime = self.sandbox_runtime(template_extra="\nleftover: __LEFTOVER_PLACEHOLDER__\n")
        self.log.write_text("")
        result = self.run_shell(f"create_cluster {RUN}", runtime=runtime)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("still contain placeholders", result.stderr)
        self.assertFalse(any(c.startswith("helm upgrade") for c in self.commands()))
        self.assertFalse((self.out_dir / "kubeconfig").exists())

    def test_uid_range_poll_retries_until_annotation_appears(self):
        self.env["MOCK_UID_EMPTY_ATTEMPTS"] = "2"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        commands = self.commands()
        uid_reads = [c for c in commands if "uid-range" in c]
        self.assertEqual(len(uid_reads), 3)
        self.assertEqual(commands.count("sleep 2"), 2)
        self.assertIn("fsGroup: 1000670000", (self.out_dir / "vcluster-values.yaml").read_text())

    def test_uid_range_poll_timeout_fails_loudly(self):
        self.env["MOCK_UID_RANGE"] = ""
        self.env["VCLUSTER_UID_POLL_TIMEOUT"] = "0"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no openshift.io/sa.scc.uid-range annotation", result.stderr)
        self.assertFalse(any(c.startswith("helm upgrade") for c in self.commands()))

    def test_helm_failure_stops_before_route_and_kubeconfig(self):
        self.env["MOCK_HELM_FAILURE"] = "1"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Helm could not install", result.stderr)
        commands = self.commands()
        self.assertFalse(any("create route" in c for c in commands))
        self.assertFalse(any(c.startswith("vcluster connect") for c in commands))
        self.assertFalse((self.out_dir / "kubeconfig").exists())

    def test_connect_failure_removes_partial_kubeconfig(self):
        self.env["MOCK_CONNECT_FAILURE"] = "1"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Could not mint the vcluster kubeconfig", result.stderr)
        self.assertFalse((self.out_dir / "kubeconfig").exists())

    def test_kubeconfig_verification_failure_fails_loudly(self):
        self.env["MOCK_VERIFY_FAILURE"] = "1"
        result = self.run_shell(f"create_cluster {RUN}")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot list namespaces", result.stderr)

    # ── delete-cluster ───────────────────────────────────────────────────────
    def test_delete_uninstalls_release_before_namespace_deletion(self):
        self.env["MOCK_RELEASES"] = f"{RUN}\nother-release"
        result = self.run_shell(f"delete_cluster {RUN}")
        self.assert_success(result)
        kubeconfig = self.env["REMOTE_KUBECONFIG"]
        commands = self.commands()
        listing = commands.index(
            f"helm list --all --short --namespace vc-{RUN} --kubeconfig {kubeconfig}")
        uninstall = next(i for i, c in enumerate(commands)
                         if c.startswith(f"helm uninstall {RUN} "))
        namespace_delete = commands.index(
            f"kubectl --kubeconfig {kubeconfig} delete namespace vc-{RUN} --ignore-not-found")
        self.assertLess(listing, uninstall)
        self.assertLess(uninstall, namespace_delete)
        self.assertIn(
            f"helm uninstall {RUN} --namespace vc-{RUN} --wait --timeout 10m --kubeconfig {kubeconfig}",
            commands)

    def test_delete_absent_release_skips_uninstall_but_deletes_namespace(self):
        result = self.run_shell(f"delete_cluster {RUN}")
        self.assert_success(result)
        commands = self.commands()
        self.assertFalse(any(c.startswith("helm uninstall") for c in commands))
        self.assertTrue(any(c.startswith(
            f"kubectl --kubeconfig {self.env['REMOTE_KUBECONFIG']} delete namespace vc-{RUN}") for c in commands))

    def test_delete_exact_matches_release_name_only(self):
        # A release whose name merely contains the run must not be uninstalled.
        self.env["MOCK_RELEASES"] = f"prefix{RUN}\n{RUN}suffix\nx{RUN}x"
        result = self.run_shell(f"delete_cluster {RUN}")
        self.assert_success(result)
        self.assertFalse(any(c.startswith("helm uninstall") for c in self.commands()))

    def test_delete_orders_namespace_only_when_labelled_for_this_run(self):
        cases = (("self", True), ("other-run", False), ("unlabelled", False), ("missing", False))
        for label, deleted in cases:
            with self.subTest(label=label):
                self.log.write_text("")
                self.env["MOCK_ORDERS_LABEL"] = label
                result = self.run_shell(f"delete_cluster {RUN}")
                self.assert_success(result)
                self.assertEqual(
                    any(f"delete namespace {ORDERS_NAMESPACE}" in c for c in self.commands()),
                    deleted)

    def test_delete_rejects_bad_run_names(self):
        self.log.write_text("")
        result = self.run_shell("delete_cluster Not-Valid")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must be 1-12 lowercase letters and digits", result.stderr)
        self.assertEqual(self.commands(), [])

    # ── secret hygiene ───────────────────────────────────────────────────────
    def test_no_secrets_or_tokens_reach_any_log(self):
        result = self.run_shell(f"create_cluster {RUN}")
        self.assert_success(result)
        self.assertIn("SECRET-VCLUSTER-TOKEN", (self.out_dir / "kubeconfig").read_text())
        log_text = self.log.read_text()
        self.assertNotIn("SECRET-VCLUSTER-TOKEN", log_text)
        self.assertNotIn("SECRET-VCLUSTER-TOKEN", result.stdout)
        self.assertNotIn("SECRET-VCLUSTER-TOKEN", result.stderr)
        # The minted kubeconfig content never reaches the summary either.
        self.assertNotIn("apiVersion: v1", result.stderr)


if __name__ == "__main__":
    unittest.main()
