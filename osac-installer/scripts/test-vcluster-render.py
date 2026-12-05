#!/usr/bin/env python3
"""Verify the vcluster-ci renders: remote KafkaUsers, remote Routes, suite layers.

The per-run scripts (scripts/vcluster/) extract this run's outer-cluster
objects by rendering the osac chart with the vcluster-ci profile layers plus
kafka.remoteUsers.enabled or service.remoteRoutes.enabled. This test pins
those renders: the plain profile produces no Route and no KafkaUser, the
remoteUsers render produces exactly the three run-prefixed Strimzi
KafkaUsers with the lab-verified ACL shapes (and no in-cluster copy-secret
Job), and the remoteRoutes render produces exactly the four Routes pointing
at the vcluster syncer's service names in the run's host namespace.
"""

from __future__ import annotations

import os
import pathlib
import subprocess
import sys
from typing import Any

import yaml

INSTALLER = pathlib.Path(__file__).resolve().parents[1]
CHART = INSTALLER / "charts/osac"

# The run id the tests render with: it prefixes every extracted name.
INSTANCE_ID = "t1"
CLUSTER_DOMAIN = "apps.example.com"
HOST_NAMESPACE = f"vc-{INSTANCE_ID}"

# Values the per-run overlay and the run setup supply at extraction time.
# They are render-only here, like the hostnames: the pinned extraction
# command passes them (or the overlay carries them), and the chart contract
# under test is what renders around them.
OVERLAY_SETS = (
    "--set-string",
    f"global.instanceId={INSTANCE_ID}",
    "--set-string",
    f"global.clusterDomain={CLUSTER_DOMAIN}",
    "--set-string",
    f"global.eventTopicPrefix={INSTANCE_ID}.events.",
    "--set",
    f"service.externalHostname=fulfillment-api-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
    "--set",
    f"service.internalHostname=fulfillment-internal-api-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
    "--set",
    f"ui.externalHostname=osac-ui-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
    # The shared AAP and the run's realm: run-setup outputs the real ones.
    "--set",
    "aap.controllerUrl=https://osac-aap.example.com",
    "--set",
    f"ui.auth.oidcIssuerURL=https://keycloak-keycloak.{CLUSTER_DOMAIN}/realms/{INSTANCE_ID}",
)


def render(suite: str, *extra: str) -> list[dict[str, Any]]:
    """Render the osac chart the way the extraction command does for one suite."""
    command = [
        os.environ.get("HELM_BIN", "helm"),
        "template",
        "osac",
        str(CHART),
        "--values",
        str(INSTALLER / "values/vmaas-ci/instance.yaml"),
        "--values",
        str(INSTALLER / "values/vcluster-ci/instance.yaml"),
        "--values",
        str(INSTALLER / f"values/vcluster-ci/{suite}.yaml"),
        *OVERLAY_SETS,
        *extra,
    ]
    result = subprocess.run(command, check=False, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(f"Helm render failed: {' '.join(command)}\n{result.stderr}")
    return [doc for doc in yaml.safe_load_all(result.stdout) if isinstance(doc, dict)]


def resource(docs: list[dict[str, Any]], kind: str, name: str) -> dict[str, Any]:
    matches = [doc for doc in docs if doc.get("kind") == kind and doc.get("metadata", {}).get("name") == name]
    assert len(matches) == 1, f"expected one {kind}/{name}, found {len(matches)}"
    return matches[0]


def of_kind(docs: list[dict[str, Any]], kind: str) -> list[dict[str, Any]]:
    return [doc for doc in docs if doc.get("kind") == kind]


def env_value(deployment: dict[str, Any], name: str, default: str = "") -> str:
    """One container env value, or default when the chart leaves it to the binary."""
    for container in deployment["spec"]["template"]["spec"]["containers"]:
        for env in container.get("env", []):
            if env["name"] == name:
                return env.get("value", "")
    return default


def acl(resource_acl: dict[str, Any]) -> dict[str, Any]:
    """Normalize one Strimzi ACL entry for comparison."""
    return {
        "resource": dict(resource_acl["resource"], name=str(resource_acl["resource"]["name"])),
        "operations": list(resource_acl["operations"]),
        "host": resource_acl["host"],
    }


def expected_acl(resource_type: str, name: str, pattern: str, operations: list[str]) -> dict[str, Any]:
    return {
        "resource": {"type": resource_type, "name": name, "patternType": pattern},
        "operations": operations,
        "host": "*",
    }


def check_kafka_user(
    docs: list[dict[str, Any]],
    name: str,
    acls: list[dict[str, Any]],
) -> None:
    user = resource(docs, "KafkaUser", name)
    metadata = user["metadata"]
    assert metadata["namespace"] == "osac-kafka", f"{name} must land in the Kafka namespace"
    assert metadata["labels"]["strimzi.io/cluster"] == "osac-kafka", f"{name} must target the shared cluster"
    spec = user["spec"]
    assert spec["authentication"] == {"type": "scram-sha-512"}, f"{name} must use SCRAM-SHA-512"
    assert spec["authorization"]["type"] == "simple", f"{name} must use simple authorization"
    rendered = [acl(entry) for entry in spec["authorization"]["acls"]]
    assert rendered == acls, f"{name} ACLs mismatch:\nrendered: {rendered}\nexpected: {acls}"


def check_base_profile() -> None:
    """(a) The plain vcluster-ci render produces no Route and no KafkaUser."""
    docs = render("vmaas")
    assert not of_kind(docs, "Route"), "the vcluster variant must render no Route by itself"
    assert not of_kind(docs, "KafkaUser"), "the shared Kafka renders no KafkaUser by itself"
    # The in-cluster copy-secret Job must not appear either: kafka.enabled is
    # false in the vcluster-ci profile.
    assert not [doc for doc in of_kind(docs, "Job") if "copy-fulfillment-kafka" in doc["metadata"]["name"]], (
        "the copy-fulfillment-kafka Job must not render with kafka.enabled=false"
    )
    # The suite layer keeps VMaaS on and BMF off.
    assert not [doc for doc in docs if doc.get("metadata", {}).get("name") == "bmf-operator-controller-manager"], (
        "the vmaas suite layer must not deploy the BMF operator"
    )


def check_remote_users() -> None:
    """(b) kafka.remoteUsers.enabled renders exactly the three run-prefixed KafkaUsers."""
    docs = render("vmaas", "--set", "kafka.remoteUsers.enabled=true")
    users = of_kind(docs, "KafkaUser")
    assert sorted(user["metadata"]["name"] for user in users) == [
        f"{INSTANCE_ID}-fulfillment-service",
        f"{INSTANCE_ID}-osac-metering",
        f"{INSTANCE_ID}-osac-metering-echo-adapter",
    ], f"unexpected KafkaUsers: {[user['metadata']['name'] for user in users]}"
    assert not of_kind(docs, "Route"), "remoteUsers must not render Routes"

    check_kafka_user(
        docs,
        f"{INSTANCE_ID}-fulfillment-service",
        [
            expected_acl("topic", f"{INSTANCE_ID}.events.", "prefix", ["Create", "Write", "Read", "Describe", "DescribeConfigs"]),
            expected_acl("group", f"{INSTANCE_ID}.system.", "prefix", ["Read", "Describe"]),
            expected_acl("cluster", "kafka-cluster", "literal", ["IdempotentWrite"]),
        ],
    )
    check_kafka_user(
        docs,
        f"{INSTANCE_ID}-osac-metering",
        [
            expected_acl("topic", f"{INSTANCE_ID}.events.", "prefix", ["Read", "Describe"]),
            expected_acl("topic", f"{INSTANCE_ID}.metering.heartbeat.", "prefix", ["Create", "Read", "Write", "Describe", "DescribeConfigs"]),
            expected_acl("topic", f"{INSTANCE_ID}.metering.dlq.", "prefix", ["Create", "Describe", "DescribeConfigs"]),
        ],
    )
    check_kafka_user(
        docs,
        f"{INSTANCE_ID}-osac-metering-echo-adapter",
        [
            expected_acl("topic", f"{INSTANCE_ID}.metering.heartbeat.", "prefix", ["Read", "Describe"]),
            expected_acl("topic", f"{INSTANCE_ID}.metering.inference", "literal", ["Read", "Describe"]),
            expected_acl("topic", "osac.metering.inference", "prefix", ["Read", "Describe"]),
            expected_acl("topic", f"{INSTANCE_ID}.metering.dlq.", "prefix", ["Write", "Describe"]),
            expected_acl("topic", f"{INSTANCE_ID}.metering.inference.dlq", "literal", ["Write", "Describe"]),
            expected_acl("group", f"{INSTANCE_ID}-osac-metering-echo-adapter", "literal", ["Read"]),
        ],
    )
    # No in-cluster copy-secret Job in the remote render.
    assert not [doc for doc in of_kind(docs, "Job") if "copy-fulfillment-kafka" in doc["metadata"]["name"]], (
        "the remoteUsers render must not produce the in-cluster copy-secret Job"
    )


def check_route(
    docs: list[dict[str, Any]],
    name: str,
    host: str,
    service: str,
    port: str,
    termination: str,
    insecure_policy: str,
) -> None:
    route = resource(docs, "Route", name)
    metadata = route["metadata"]
    assert metadata["namespace"] == HOST_NAMESPACE, f"{name} must land in {HOST_NAMESPACE}"
    assert metadata["labels"]["osac.openshift.io/instance"] == INSTANCE_ID, f"{name} must carry the instance label"
    spec = route["spec"]
    assert spec["host"] == host, f"{name} host mismatch: {spec['host']}"
    assert spec["to"] == {"kind": "Service", "name": service, "weight": 100}, f"{name} backend mismatch"
    assert spec["port"]["targetPort"] == port, f"{name} port mismatch"
    assert spec["tls"] == {
        "termination": termination,
        "insecureEdgeTerminationPolicy": insecure_policy,
    }, f"{name} TLS mismatch: {spec['tls']}"
    assert spec["wildcardPolicy"] == "None", f"{name} wildcardPolicy mismatch"


def check_remote_routes() -> None:
    """(c) service.remoteRoutes.enabled renders exactly the four outer-cluster Routes."""
    docs = render(
        "vmaas",
        "--set",
        "service.remoteRoutes.enabled=true",
        "--set-string",
        f"service.remoteRoutes.namespace={HOST_NAMESPACE}",
    )
    routes = of_kind(docs, "Route")
    assert sorted(route["metadata"]["name"] for route in routes) == [
        "fulfillment-api",
        "fulfillment-internal-api",
        "osac-metering-echo-adapter",
        "osac-ui",
    ], f"unexpected Routes: {[route['metadata']['name'] for route in routes]}"
    assert not of_kind(docs, "KafkaUser"), "remoteRoutes must not render KafkaUsers"

    check_route(
        docs,
        "fulfillment-api",
        f"fulfillment-api-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
        f"fulfillment-api-x-osac-x-{INSTANCE_ID}",
        "external-api",
        "passthrough",
        "None",
    )
    check_route(
        docs,
        "fulfillment-internal-api",
        f"fulfillment-internal-api-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
        f"fulfillment-internal-api-x-osac-x-{INSTANCE_ID}",
        "internal-api",
        "passthrough",
        "None",
    )
    check_route(
        docs,
        "osac-ui",
        f"osac-ui-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
        f"osac-ui-x-osac-x-{INSTANCE_ID}",
        "http",
        "edge",
        "Redirect",
    )
    check_route(
        docs,
        "osac-metering-echo-adapter",
        f"osac-metering-echo-adapter-{INSTANCE_ID}.{CLUSTER_DOMAIN}",
        f"osac-metering-echo-adapter-x-osac-x-{INSTANCE_ID}",
        "http",
        "edge",
        "Redirect",
    )


def check_aap_identity() -> None:
    """(d) The operator's AAP organization and template prefix follow global.instanceId."""
    with_id = render("vmaas")
    operator = resource(with_id, "Deployment", "osac-operator")
    assert env_value(operator, "OSAC_AAP_ORGANIZATION") == INSTANCE_ID, (
        "the operator's AAP organization must resolve to global.instanceId"
    )
    assert env_value(operator, "OSAC_AAP_TEMPLATE_PREFIX") == INSTANCE_ID, (
        "the operator's AAP template prefix must resolve to global.instanceId"
    )

    # Without an instance id the identity stays "osac": the prefix env keeps
    # its literal default and the organization env stays unset for the
    # manager binary's own "osac" default.
    without_id = render("vmaas", "--set-string", "global.instanceId=", "--set-string", "global.eventTopicPrefix=")
    operator = resource(without_id, "Deployment", "osac-operator")
    assert env_value(operator, "OSAC_AAP_TEMPLATE_PREFIX") == "osac"
    assert env_value(operator, "OSAC_AAP_ORGANIZATION", default="osac") == "osac"


def check_suite_layers() -> None:
    """(e) The bmaas and caas layers select their suite's toggles."""

    def render_suite(suite: str) -> list[dict[str, Any]]:
        # bmf.metal3.namespace names the run's host namespace; the per-run
        # overlay supplies it, so the render supplies the same shape here.
        return render(suite, "--set-string", f"bmf.metal3.namespace={INSTANCE_ID}-hosts")

    bmaas = render_suite("bmaas")
    resource(bmaas, "Deployment", "bmf-operator-controller-manager")
    resource(bmaas, "ConfigMap", "cluster-fulfillment-ig")
    assert not [doc for doc in of_kind(bmaas, "Job") if doc["metadata"]["name"] == "seed-cluster-versions"], (
        "the bmaas layer must not seed cluster versions"
    )

    caas = render_suite("caas")
    resource(caas, "Deployment", "bmf-operator-controller-manager")
    resource(caas, "ConfigMap", "cluster-fulfillment-ig")
    resource(caas, "Job", "seed-cluster-versions")

    # Both layers still render no ingress or Kafka users of their own.
    for suite, docs in (("bmaas", bmaas), ("caas", caas)):
        assert not of_kind(docs, "Route"), f"the {suite} layer must not render Routes by itself"
        assert not of_kind(docs, "KafkaUser"), f"the {suite} layer must not render KafkaUsers by itself"


def main() -> None:
    check_base_profile()
    check_remote_users()
    check_remote_routes()
    check_aap_identity()
    check_suite_layers()
    print("vcluster render checks passed.")


if __name__ == "__main__":
    try:
        main()
    except AssertionError as exc:
        print(f"FAILED: {exc}", file=sys.stderr)
        sys.exit(1)
