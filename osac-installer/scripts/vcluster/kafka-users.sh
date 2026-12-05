#!/usr/bin/env bash
# kafka-users.sh -- create or delete one vcluster E2E run's KafkaUsers on
# the shared outer Strimzi Kafka, and mirror their secrets into the run's
# vcluster (OSAC-8709).
#
# The run's KafkaUsers are rendered by the osac chart itself
# (kafka.remoteUsers.enabled with global.instanceId set to the run), so
# the ACL shapes stay the chart's, and applied to the outer cluster's
# osac-kafka namespace, where the shared Strimzi cluster
# (osac-kafka/osac-kafka) turns each user into a SASL secret. Strimzi
# names the secret after the user; this script waits for it and copies
# the fulfillment connection secret into the vcluster's osac namespace
# (the chart's service.kafka.connection shape) and the metering users'
# secrets verbatim into the vcluster's osac-kafka namespace (the pods'
# initContainers read them by local API).
#
# Every KafkaUser this script applies carries the run-identity label
# osac.openshift.io/instance=<run>, so the delete phase removes exactly
# this run's users and secrets.
#
# Usage:
#   kafka-users.sh create <run>
#   kafka-users.sh delete <run>
#
# Environment:
#   REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
#   CLUSTER_DOMAIN     the outer cluster's ingress domain (required, create)
#   SUITE              the run's suite: vmaas, bmaas or caas (required,
#                      create: selects the values overlays of the render)
#   KUBECONFIG         the run's vcluster kubeconfig (required, create)
#   VCLUSTER_OUT_DIR   the run's output directory (default:
#                      <osac-installer>/.vcluster-runs/<run>; the render
#                      reads instance-values.yaml from it)
#   AAP_CONTROLLER_URL external AAP controller URL (optional; the render
#                      needs a value and falls back to the shared AAP's
#                      route URL https://osac-aap.<CLUSTER_DOMAIN>)
#
# The run name is 1-12 lowercase letters and digits, with no '-': every
# KafkaUser and secret is prefixed with it and must stay within the
# 63-character DNS label limit.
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
# The shared Strimzi Kafka's namespace on the outer cluster; the
# KafkaUsers land there and their Strimzi secrets too.
KAFKA_NAMESPACE="osac-kafka"
# Destination namespaces inside the vcluster: osac holds the fulfillment
# connection secret, osac-kafka the metering secrets the pods'
# initContainers read by local API.
VCLUSTER_OSAC_NAMESPACE="osac"
VCLUSTER_KAFKA_NAMESPACE="osac-kafka"
# The brokers endpoint, unchanged by the run prefixing: the shared Strimzi
# cluster itself is not per-run (the chart contract,
# osac.fulfillmentKafkaBrokers).
KAFKA_BROKERS="osac-kafka-kafka-bootstrap.osac-kafka.svc:9093"
# The run-identity label every outer object this script creates carries.
INSTANCE_LABEL_KEY="osac.openshift.io/instance"
# The chart derives the fulfillment user's name from global.instanceId;
# this is the pinned shape the connection secret build relies on.
FULFILLMENT_USER_SUFFIX="-fulfillment-service"

# ── Arguments and globals ─────────────────────────────────────────────
ACTION=""
RUN=""
# VCLUSTER_OUT_DIR intentionally has no initializer: an empty assignment
# here would clobber the caller's environment value.
FULFILLMENT_USER=""
RENDER_FILE=""
# The object the shared wait conditions probe, set before each retry_until.
WAITING_STRIMZI_SECRET=""
WAITING_KIND=""
WAITING_NAME=""

# Temp directory for render output and secret payloads; removed on exit.
# Secret values are decoded into files here rather than passed on a
# command line.
WORK_DIR="$(mktemp -d)"
trap 'rm -rf -- "${WORK_DIR}"' EXIT

usage() {
    cat <<EOF
Usage:
  kafka-users.sh create <run>
  kafka-users.sh delete <run>

Environment:
  REMOTE_KUBECONFIG  kubeconfig of the shared outer cluster (required)
  CLUSTER_DOMAIN     the outer cluster's ingress domain (required, create)
  SUITE              the run's suite: vmaas, bmaas or caas (required, create)
  KUBECONFIG         the run's vcluster kubeconfig (required, create)
  VCLUSTER_OUT_DIR   the run's output directory (default:
                     <osac-installer>/.vcluster-runs/<run>)
  AAP_CONTROLLER_URL external AAP controller URL (optional; defaults to
                     https://osac-aap.<CLUSTER_DOMAIN> for the render)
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
    if [[ "${ACTION}" == "create" ]]; then
        case "${SUITE:-}" in
            vmaas|bmaas|caas) ;;
            *) die "SUITE must be vmaas, bmaas or caas (got '${SUITE:-unset}'); it selects the render's values overlays." ;;
        esac
    fi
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

# ── Outer-cluster helpers ─────────────────────────────────────────────
outer_kubectl() {
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" "$@"
}

vcluster_kubectl() {
    kubectl --kubeconfig "${KUBECONFIG}" "$@"
}

# ── Create: render, apply, wait, copy ─────────────────────────────────
# Render the run's KafkaUsers through the chart, with the pinned values
# interface: the suite's ci overlay, the vcluster-ci profile, the suite's
# vcluster-ci keys, the run's instance-values.yaml and the run-scoped
# --set values. The chart owns the KafkaUser shapes; this script only
# consumes the render.
render_kafka_users() {
    local values_file="${VCLUSTER_OUT_DIR}/instance-values.yaml"
    local render_file="${WORK_DIR}/render.yaml"
    [[ -f "${values_file}" ]] \
        || die "The run's values overlay ${values_file} is missing; the vcluster bootstrap script writes it before the Kafka share is created."
    # AAP_CONTROLLER_URL may be empty at this phase; the render still
    # needs a controller URL (the chart requires one with the AAP
    # instance disabled), so the shared AAP's route URL is the value.
    local aap_url="${AAP_CONTROLLER_URL:-https://osac-aap.${CLUSTER_DOMAIN}}"
    (
        cd "${INSTALLER_DIR}"
        helm template osac charts/osac \
            -f "values/${SUITE}-ci/instance.yaml" \
            -f values/vcluster-ci/instance.yaml \
            -f "values/vcluster-ci/${SUITE}.yaml" \
            -f "${values_file}" \
            --set-string "global.instanceId=${RUN}" \
            --set-string "global.clusterDomain=${CLUSTER_DOMAIN}" \
            --set "service.externalHostname=fulfillment-api-${RUN}.${CLUSTER_DOMAIN}" \
            --set "service.internalHostname=fulfillment-internal-api-${RUN}.${CLUSTER_DOMAIN}" \
            --set "ui.externalHostname=osac-ui-${RUN}.${CLUSTER_DOMAIN}" \
            --set kafka.remoteUsers.enabled=true \
            --set "aap.controllerUrl=${aap_url}" \
            >"${render_file}"
    ) || die "Rendering the run's KafkaUsers failed (helm template osac charts/osac ...). Check the values overlays under ${INSTALLER_DIR}/values/ and ${values_file}; helm's diagnostics are above."
    RENDER_FILE="${render_file}"
    log "Rendered the run's KafkaUsers from the osac chart."
}

# Split the render into documents, keep only the KafkaUser ones, and
# write the kept documents (with their own namespaces) plus their names.
# Fails loudly when the render produced no KafkaUsers: that means the
# chart and this script disagree about kafka.remoteUsers.enabled.
extract_kafka_users() {
    python3 - "${RENDER_FILE}" "${WORK_DIR}/kafka-users.yaml" "${WORK_DIR}/kafka-user-names.txt" <<'PYEOF' \
        || die "Splitting the chart render into KafkaUser documents failed."
import sys

render_path, users_path, names_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(render_path) as source:
    lines = source.read().splitlines()

docs, current = [], []
for line in lines:
    if line == "---":
        docs.append(current)
        current = []
    else:
        current.append(line)
docs.append(current)

kept, names = [], []
for doc in docs:
    if not any(line == "kind: KafkaUser" for line in doc):
        continue
    kept.append(doc)
    # The first two-space-indented name: line of a rendered KafkaUser
    # document is metadata.name (the chart's deterministic output shape;
    # deeper name: keys belong to ACL resources under spec).
    for line in doc:
        if line.startswith("  name: "):
            names.append(line[len("  name: "):].strip().strip('"'))
            break

with open(users_path, "w") as destination:
    for doc in kept:
        destination.write("---\n")
        destination.write("\n".join(doc).strip() + "\n")
with open(names_path, "w") as destination:
    for name in names:
        destination.write(name + "\n")
PYEOF
    [[ -s "${WORK_DIR}/kafka-users.yaml" ]] \
        || die "The chart render produced no KafkaUser documents for run ${RUN}. The kafka.remoteUsers.enabled values must render the run's users; check the chart's remote-user templates."
    FULFILLMENT_USER="${RUN}${FULFILLMENT_USER_SUFFIX}"
    grep -qx "${FULFILLMENT_USER}" "${WORK_DIR}/kafka-user-names.txt" \
        || die "The chart render did not produce the KafkaUser ${FULFILLMENT_USER}; the connection secret build relies on it."
    log "Extracted $(wc -l <"${WORK_DIR}/kafka-user-names.txt") KafkaUser document(s) from the render."
}

apply_kafka_users() {
    # The documents carry their own namespace (osac-kafka); -n makes the
    # call's target explicit anyway.
    outer_kubectl --namespace "${KAFKA_NAMESPACE}" apply -f - \
        <"${WORK_DIR}/kafka-users.yaml" \
        || die "Applying the run's KafkaUsers to namespace ${KAFKA_NAMESPACE} of the outer cluster failed. Check the Strimzi CRDs and the Kafka cluster osac-kafka."
    local name
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        outer_kubectl --namespace "${KAFKA_NAMESPACE}" label kafkauser "${name}" \
            "${INSTANCE_LABEL_KEY}=${RUN}" --overwrite \
            || die "Cannot label KafkaUser ${name} with ${INSTANCE_LABEL_KEY}=${RUN}; the delete phase relies on the label."
    done <"${WORK_DIR}/kafka-user-names.txt"
    log "Applied the run's KafkaUsers to namespace ${KAFKA_NAMESPACE} of the outer cluster."
}

# Wait until Strimzi has generated a KafkaUser's secret (Strimzi names it
# after the user, in the Kafka namespace) and its password key is
# populated. The probe is expected to fail with "not found" until Strimzi
# creates the secret, so the repeated probe error is quieted here on
# purpose; the timeout below is the loud failure.
strimzi_secret_ready() {
    [[ -n "$(outer_kubectl --namespace "${KAFKA_NAMESPACE}" get secret "${WAITING_STRIMZI_SECRET}" \
        -o jsonpath='{.data.password}' 2>/dev/null)" ]]
}

wait_for_strimzi_secrets() {
    local name
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        WAITING_STRIMZI_SECRET="${name}"
        retry_until 300 5 strimzi_secret_ready \
            || die "Strimzi did not generate secret ${name} in namespace ${KAFKA_NAMESPACE} within 300s. Check the KafkaUser's status and the Strimzi cluster operator logs."
        log "Strimzi secret ${name} is ready."
    done <"${WORK_DIR}/kafka-user-names.txt"
}

# Build the fulfillment connection secret in the vcluster's osac
# namespace with the keys the chart's service.kafka.connection expects:
# brokers, user, password. Secret values are staged through WORK_DIR
# files, so they never appear on a command line or in a log.
create_fulfillment_connection_secret() {
    local password_file="${WORK_DIR}/${FULFILLMENT_USER}.password"
    outer_kubectl --namespace "${KAFKA_NAMESPACE}" get secret "${FULFILLMENT_USER}" \
        -o jsonpath='{.data.password}' | base64 -d >"${password_file}" \
        || die "Cannot read the password of Strimzi secret ${FULFILLMENT_USER} in namespace ${KAFKA_NAMESPACE}."
    [[ -s "${password_file}" ]] \
        || die "Strimzi secret ${FULFILLMENT_USER} in namespace ${KAFKA_NAMESPACE} has an empty password key."
    local brokers_file="${WORK_DIR}/${FULFILLMENT_USER}.brokers"
    local user_file="${WORK_DIR}/${FULFILLMENT_USER}.user"
    printf '%s' "${KAFKA_BROKERS}" >"${brokers_file}"
    printf '%s' "${FULFILLMENT_USER}" >"${user_file}"
    local secret_name="${FULFILLMENT_USER}-kafka"
    vcluster_kubectl --namespace "${VCLUSTER_OSAC_NAMESPACE}" \
        create secret generic "${secret_name}" \
        --from-file="brokers=${brokers_file}" \
        --from-file="user=${user_file}" \
        --from-file="password=${password_file}" \
        --dry-run=client -o yaml \
        | vcluster_kubectl --namespace "${VCLUSTER_OSAC_NAMESPACE}" apply -f - >/dev/null \
        || die "Cannot create secret ${secret_name} in the vcluster namespace ${VCLUSTER_OSAC_NAMESPACE}; check that the vcluster kubeconfig reaches the vcluster and the namespace exists."
    log "Created secret ${secret_name} in the vcluster namespace ${VCLUSTER_OSAC_NAMESPACE}."
}

# Copy one of the metering users' Strimzi secrets from the outer cluster
# into the vcluster's osac-kafka namespace, key for key, keeping every
# data key (the chart-defined consumers read the secrets by name and key).
copy_metering_secret() {
    local kafka_user="$1"
    local keys key key_file
    local -a create_args=()
    keys="$(outer_kubectl --namespace "${KAFKA_NAMESPACE}" get secret "${kafka_user}" \
        -o go-template='{{range $key, $value := .data}}{{$key}} {{end}}')" \
        || die "Secret ${kafka_user} is missing in namespace ${KAFKA_NAMESPACE} of the outer cluster."
    [[ -n "${keys}" ]] || die "Secret ${kafka_user} in namespace ${KAFKA_NAMESPACE} has no data keys."
    local key_list
    read -r -a key_list <<<"${keys}"
    for key in "${key_list[@]}"; do
        key_file="${WORK_DIR}/${kafka_user}.${key}"
        outer_kubectl --namespace "${KAFKA_NAMESPACE}" get secret "${kafka_user}" \
            -o jsonpath="{.data.${key//./\\.}}" | base64 -d >"${key_file}" \
            || die "Cannot read key '${key}' of secret ${kafka_user} in namespace ${KAFKA_NAMESPACE}."
        [[ -s "${key_file}" ]] \
            || die "Key '${key}' of secret ${kafka_user} in namespace ${KAFKA_NAMESPACE} is empty."
        create_args+=(--from-file="${key}=${key_file}")
    done
    vcluster_kubectl --namespace "${VCLUSTER_KAFKA_NAMESPACE}" \
        create secret generic "${kafka_user}" "${create_args[@]}" \
        --dry-run=client -o yaml \
        | vcluster_kubectl --namespace "${VCLUSTER_KAFKA_NAMESPACE}" apply -f - >/dev/null \
        || die "Cannot create secret ${kafka_user} in the vcluster namespace ${VCLUSTER_KAFKA_NAMESPACE}; check that the vcluster kubeconfig reaches the vcluster and the namespace exists."
    log "Created secret ${kafka_user} in the vcluster namespace ${VCLUSTER_KAFKA_NAMESPACE}."
}

copy_metering_secrets() {
    local name
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        # The fulfillment user's secret becomes the connection secret
        # above; every other KafkaUser is a metering user copied verbatim.
        [[ "${name}" == "${FULFILLMENT_USER}" ]] && continue
        copy_metering_secret "${name}"
    done <"${WORK_DIR}/kafka-user-names.txt"
}

# ── Delete: users first, then secrets ─────────────────────────────────
# Discover the run's KafkaUsers by the run-identity label this script
# applied at create time.
run_kafka_users() {
    outer_kubectl --namespace "${KAFKA_NAMESPACE}" get kafkauser \
        -l "${INSTANCE_LABEL_KEY}=${RUN}" -o name \
        || die "Cannot list KafkaUsers labelled ${INSTANCE_LABEL_KEY}=${RUN} in namespace ${KAFKA_NAMESPACE} of the outer cluster."
}

# Exit 0 when WAITING_KIND/WAITING_NAME is gone from the outer cluster's
# Kafka namespace. The probe is an existence check, so its error output
# is captured: a failure other than NotFound fails the delete instead of
# passing for successful deletion.
outer_resource_absent() {
    local output
    if output="$(outer_kubectl --namespace "${KAFKA_NAMESPACE}" get "${WAITING_KIND}" "${WAITING_NAME}" -o name 2>&1)"; then
        return 1
    fi
    [[ "${output}" == *"NotFound"* ]] \
        || die "Cannot read ${WAITING_KIND}/${WAITING_NAME} in namespace ${KAFKA_NAMESPACE}: ${output}"
}

delete_users() {
    local users name
    users="$(run_kafka_users | sed '/^$/d')"
    if [[ -z "${users}" ]]; then
        log "No KafkaUsers labelled ${INSTANCE_LABEL_KEY}=${RUN} in namespace ${KAFKA_NAMESPACE}; nothing to delete."
        return 0
    fi
    local -a names=()
    while IFS= read -r name; do
        [[ -n "${name}" ]] || continue
        names+=("${name##*/}")
    done <<<"${users}"

    # The KafkaUsers go first: while a KafkaUser exists, the Strimzi user
    # operator recreates its secret, so deleting the secret first would
    # race the operator.
    for name in "${names[@]}"; do
        outer_kubectl --namespace "${KAFKA_NAMESPACE}" delete kafkauser "${name}" --ignore-not-found \
            || die "Cannot delete KafkaUser ${name} from namespace ${KAFKA_NAMESPACE}."
    done
    for name in "${names[@]}"; do
        WAITING_KIND=kafkauser
        WAITING_NAME="${name}"
        retry_until 300 5 outer_resource_absent \
            || die "KafkaUser ${name} did not disappear from namespace ${KAFKA_NAMESPACE} within 300s. Check what still holds it (finalizers, the Strimzi operator)."
    done
    # Strimzi removes each secret with its user; this catches a secret
    # left behind by a broken operator.
    for name in "${names[@]}"; do
        outer_kubectl --namespace "${KAFKA_NAMESPACE}" delete secret "${name}" --ignore-not-found \
            || die "Cannot delete the leftover secret ${name} from namespace ${KAFKA_NAMESPACE}."
    done
    for name in "${names[@]}"; do
        WAITING_KIND=secret
        WAITING_NAME="${name}"
        retry_until 300 5 outer_resource_absent \
            || die "Secret ${name} did not disappear from namespace ${KAFKA_NAMESPACE} within 300s. Check what still holds it (finalizers, the Strimzi operator)."
    done
    log "Deleted the KafkaUsers and Strimzi secrets of run ${RUN} from namespace ${KAFKA_NAMESPACE}."
}

# ── Main ──────────────────────────────────────────────────────────────
main() {
    parse_arguments "$@"
    require_environment
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"

    case "${ACTION}" in
        create)
            mkdir -p "${VCLUSTER_OUT_DIR}"
            render_kafka_users
            extract_kafka_users
            apply_kafka_users
            wait_for_strimzi_secrets
            create_fulfillment_connection_secret
            copy_metering_secrets
            log "Kafka share for run ${RUN} is ready."
            ;;
        delete)
            delete_users
            ;;
    esac
}

main "$@"
