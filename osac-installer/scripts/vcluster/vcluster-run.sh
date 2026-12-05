#!/usr/bin/env bash
# vcluster-run.sh -- orchestrate one OSAC E2E run's vcluster lifecycle.
#
# `up <run>` sequences every step that must happen before `make
# install-osac` can run against the run's vcluster:
#
#   1. vcluster-runtime.sh check            (tool and outer-cluster gates)
#   2. vcluster-runtime.sh create-cluster   (the vcluster + its kubeconfig)
#   3. overlay.sh render                    (the per-run values overlay)
#   4. bootstrap-vcluster.sh create         (what runs INSIDE the vcluster)
#   5. keycloak-realm.sh create             (the run's realm + client
#                                            credentials)
#   6. kafka-users.sh create                (the run's KafkaUsers and their
#                                            vcluster secrets)
#   7. aap-org.sh create                    (the run's AAP organization and
#                                            vcluster credential)
#   8. openbao-namespace.sh create          (the run's OpenBao namespace)
#
# then prints the summary, the install command and the route follow-up.
# A phase failure aborts with the phase name; no cleanup runs on failure --
# `down <run>` is the remedy.
#
# `down <run>` tears a run down in a load-bearing order: the outer service
# objects first (AAP schedules its deletion, Kafka users, OpenBao, the
# Keycloak realm), then the vcluster itself, then the in-vcluster RBAC,
# then the run's output directory, and finally a verification scan that
# fails loudly when anything named after the run survived on the outer
# cluster.
#
# Usage:
#   REMOTE_KUBECONFIG=<outer kubeconfig> CLUSTER_DOMAIN=<domain> \
#   [SUITE=<vmaas|bmaas|caas>] [KUBECONFIG=<vcluster kubeconfig>] \
#       vcluster-run.sh up <run>
#   REMOTE_KUBECONFIG=<outer kubeconfig> CLUSTER_DOMAIN=<domain> \
#       vcluster-run.sh down <run>
#
# Environment:
#   RUN                  the run name (or the positional argument)
#   REMOTE_KUBECONFIG    kubeconfig of the outer cluster (required)
#   CLUSTER_DOMAIN       the outer cluster's ingress domain (required)
#   SUITE                vmaas, bmaas or caas (default: vmaas)
#   KUBECONFIG           the run's vcluster kubeconfig (default:
#                        $VCLUSTER_OUT_DIR/kubeconfig, where
#                        vcluster-runtime.sh writes it)
#   VCLUSTER_OUT_DIR     the run's output directory (default:
#                        <osac-installer>/.vcluster-runs/<run>); removed by
#                        `down`
#   AAP_CONTROLLER_URL   shared AAP controller URL (default: resolved by
#                        overlay.sh from the outer osac-aap route)
#
# The sibling scripts (vcluster-runtime.sh, keycloak-realm.sh,
# kafka-users.sh, aap-org.sh, openbao-namespace.sh) live beside this
# script and take `create <run>` / `delete <run>` (vcluster-runtime.sh:
# check / create-cluster <run> / delete-cluster <run>).
#
# The run name must be 1-12 lowercase letters and digits, with no '-'.
set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
INSTALLER_DIR="$(CDPATH= cd -- "${SCRIPT_DIR}/../.." >/dev/null && pwd)"
# lib.sh is sourced once, through overlay.sh below: it declares readonly
# variables, so sourcing it again here would fail. vcluster-run.sh itself
# calls no lib.sh helper directly.
# overlay.sh is sourced for overlay_render and overlay_print_install_command
# so the install command printed here is the one overlay.sh renders, never a
# drifting copy. Its dispatch guard keeps it inert when sourced.
# shellcheck source=overlay.sh
source "${SCRIPT_DIR}/overlay.sh"

# ── Logging (stderr only, kind-runtime style) ────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; }
info() { echo -e "${BLUE}[i]${NC} $*" >&2; }

die() {
    err "$*"
    exit 1
}

# ── Arguments and shared environment ─────────────────────────────────────────
RUN=""

usage() {
    cat >&2 <<EOF
Usage:
  REMOTE_KUBECONFIG=<outer kubeconfig> CLUSTER_DOMAIN=<domain> [SUITE=<suite>] \
      $0 up <run>
  REMOTE_KUBECONFIG=<outer kubeconfig> CLUSTER_DOMAIN=<domain> \
      $0 down <run>

SUITE is vmaas (default), bmaas or caas. The run name must be 1-12
lowercase letters and digits, with no '-'.
EOF
}

parse_args() {
    local command="${1:-}"
    [[ "${command}" == "up" || "${command}" == "down" ]] || { usage; exit 2; }
    COMMAND="$1"
    shift
    [[ $# -eq 1 ]] || { usage; exit 2; }
    RUN="$1"
    [[ "${RUN}" =~ ^[a-z0-9]{1,12}$ ]] \
        || die "Run name '${RUN}' must be 1-12 lowercase letters and digits, with no '-'."
    VCLUSTER_OUT_DIR="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${RUN}}"
    # The vcluster kubeconfig defaults to the file vcluster-runtime.sh
    # writes for this run.
    KUBECONFIG="${KUBECONFIG:-${VCLUSTER_OUT_DIR}/kubeconfig}"
}

validate_env() {
    [[ -n "${REMOTE_KUBECONFIG:-}" ]] \
        || die "REMOTE_KUBECONFIG is required: point it at the outer cluster's kubeconfig."
    [[ -f "${REMOTE_KUBECONFIG}" ]] \
        || die "REMOTE_KUBECONFIG (${REMOTE_KUBECONFIG}) is not a file."
    [[ -n "${CLUSTER_DOMAIN:-}" ]] \
        || die "CLUSTER_DOMAIN is required: the outer cluster's ingress domain."
    SUITE="${SUITE:-vmaas}"
    case "${SUITE}" in
        vmaas|bmaas|caas) ;;
        *) die "SUITE must be vmaas, bmaas or caas (got '${SUITE}')." ;;
    esac
    # Export the env contract every sibling and phase below reads.
    export RUN SUITE CLUSTER_DOMAIN REMOTE_KUBECONFIG KUBECONFIG VCLUSTER_OUT_DIR
}

# Run one phase with start/end markers; abort with the phase name on
# failure. No cleanup runs on failure: `down` is the remedy.
run_phase() {
    local phase="$1"
    shift
    log "=== run ${RUN}: phase '${phase}' (start) ==="
    if ! "$@"; then
        err "=== run ${RUN}: phase '${phase}' FAILED ==="
        err "No cleanup was performed. Tear the partial run down with:"
        err "  ${SCRIPT_DIR}/vcluster-run.sh down ${RUN}"
        exit 1
    fi
    log "=== run ${RUN}: phase '${phase}' (done) ==="
}

# ── up ───────────────────────────────────────────────────────────────────────
cmd_up() {
    validate_env
    log "Bringing run ${RUN} up (suite: ${SUITE}, outer: ${REMOTE_KUBECONFIG})."

    run_phase "vcluster-check" "${SCRIPT_DIR}/vcluster-runtime.sh" check
    run_phase "create-cluster" "${SCRIPT_DIR}/vcluster-runtime.sh" create-cluster "${RUN}"
    run_phase "overlay" overlay_render "${RUN}"
    run_phase "bootstrap" "${SCRIPT_DIR}/bootstrap-vcluster.sh" create "${RUN}"
    run_phase "keycloak-realm" "${SCRIPT_DIR}/keycloak-realm.sh" create "${RUN}"
    run_phase "kafka-users" "${SCRIPT_DIR}/kafka-users.sh" create "${RUN}"
    run_phase "aap-org" "${SCRIPT_DIR}/aap-org.sh" create "${RUN}"
    run_phase "openbao-namespace" "${SCRIPT_DIR}/openbao-namespace.sh" create "${RUN}"

    log "=== run ${RUN}: up complete ==="
    info "vcluster kubeconfig: ${KUBECONFIG}"
    info "per-run values overlay: ${VCLUSTER_OUT_DIR}/instance-values.yaml"
    info ""
    info "Install OSAC into the vcluster with:"
    overlay_print_install_command "${RUN}"
    info ""
    info "After install-osac finishes, publish and admit the run's routes:"
    info "  make -C ${INSTALLER_DIR} vcluster-publish-routes RUN=${RUN}"
    info ""
    info "Tear the run down with: ${SCRIPT_DIR}/vcluster-run.sh down ${RUN}"
}

# ── down ─────────────────────────────────────────────────────────────────────
# Remove the run's output directory. The guard refuses an empty or root
# path so a broken VCLUSTER_OUT_DIR can never become rm -rf /.
remove_out_dir() {
    if [[ -z "${VCLUSTER_OUT_DIR}" || "${VCLUSTER_OUT_DIR}" == "/" ]]; then
        die "Refusing to remove VCLUSTER_OUT_DIR '${VCLUSTER_OUT_DIR}' (empty or root)."
    fi
    if [[ -d "${VCLUSTER_OUT_DIR}" ]]; then
        rm -rf -- "${VCLUSTER_OUT_DIR}"
        log "Removed ${VCLUSTER_OUT_DIR}."
    else
        log "Output directory ${VCLUSTER_OUT_DIR} does not exist."
    fi
}

outer_kubectl() {
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" "$@"
}

# Print every line of a listed resource that is name-anchored to the run:
# (^|/)(vc-)?RUN(-|$) against namespace/name (or bare name for
# cluster-scoped objects), so run1 matches vc-run1, run1-hosts and
# osac-kafka/run1-fulfillment-service but never run10 or pr-run1.
run_matcher() {
    awk -v run="${RUN}" '
        {
            if (match($0, "(^|/)(vc-)?" run "(-|$)"))
                print
        }'
}

# List one outer-cluster resource and record every run-anchored entry as a
# leftover. The list command runs in a command substitution first so an
# API failure dies here instead of being swallowed by the read loop's
# process substitution.
scan_list() {
    local description="$1"
    shift
    local output line
    if ! output="$(outer_kubectl "$@")"; then
        die "Cannot run 'kubectl $*' against the outer cluster for the verification scan."
    fi
    while IFS= read -r line; do
        [[ -n "${line}" ]] || continue
        if printf '%s\n' "${line}" | run_matcher | grep -q .; then
            LEFTOVERS+=("${description} ${line}")
        fi
    done <<<"${output}"
}

# Print the Keycloak leftover line when the run's realm still answers, and
# nothing when it is gone (404). Runs in a subshell so its CA temp file is
# removed on every path. The realm's route certificate is signed by the CI
# CA, copied from the outer cluster for the check; the discovery endpoint
# needs no admin token.
realm_leftover_line() (
    local ca_file code
    ca_file="$(mktemp)"
    trap 'rm -f -- "${ca_file}"' EXIT
    if ! outer_kubectl -n cert-manager get secret default-ca \
        -o jsonpath='{.data.ca\.crt}' | base64 -d >"${ca_file}"; then
        err "Cannot read the CI certificate authority (secret default-ca in cert-manager) for the realm check."
        exit 1
    fi
    [[ -s "${ca_file}" ]] || { err "The CI certificate authority for the realm check is empty."; exit 1; }
    if ! code="$(curl -s -o /dev/null -w '%{http_code}' --cacert "${ca_file}" \
        --connect-timeout 10 --max-time 30 \
        "https://keycloak-keycloak.${CLUSTER_DOMAIN}/realms/${RUN}")"; then
        err "Cannot reach the shared Keycloak at https://keycloak-keycloak.${CLUSTER_DOMAIN}/realms/${RUN} for the realm check."
        exit 1
    fi
    [[ "${code}" == "404" ]] || echo "keycloak realm ${RUN} (HTTP ${code})"
)

# Fail loudly when anything named after the run survived on the outer
# cluster: KafkaUsers, Secrets, Namespaces, ClusterRoles,
# ClusterRoleBindings, Helm releases and the Keycloak realm.
verify_cleanup() {
    local -a LEFTOVERS=()

    # BareMetalHosts are NOT handled here: the CI workflow owns them
    # (setup-virtual-bmh.sh), including the outer <run>-hosts namespace.
    # This only names the boundary; it never touches the namespace.
    if outer_kubectl get namespace "${RUN}-hosts" >/dev/null 2>&1; then
        warn "Outer namespace ${RUN}-hosts still exists: its BareMetalHosts belong to the CI workflow (setup-virtual-bmh.sh), which owns and removes them. This tool does not touch that namespace."
    fi

    local ns_name_template='-o go-template={{range .items}}{{.metadata.namespace}}/{{.metadata.name}}{{"\n"}}{{end}}'
    local name_template='-o go-template={{range .items}}{{.metadata.name}}{{"\n"}}{{end}}'
    scan_list "kafkauser" get kafkausers.kafka.strimzi.io -A "${ns_name_template}"
    scan_list "secret" get secrets -A "${ns_name_template}"
    scan_list "namespace" get namespaces "${name_template}"
    scan_list "clusterrole" get clusterroles "${name_template}"
    scan_list "clusterrolebinding" get clusterrolebindings "${name_template}"

    local releases release_lines line realm_leftover
    releases="$(helm list --kubeconfig "${REMOTE_KUBECONFIG}" -A --all -o json)" \
        || die "Cannot list the Helm releases on the outer cluster."
    release_lines="$(printf '%s' "${releases}" | python3 -c '
import json, sys
for release in json.load(sys.stdin):
    print(release["namespace"] + "/" + release["name"])
')" || die "Cannot parse the Helm release list of the outer cluster."
    while IFS= read -r line; do
        [[ -n "${line}" ]] || continue
        if printf '%s\n' "${line}" | run_matcher | grep -q .; then
            LEFTOVERS+=("helm release ${line}")
        fi
    done <<<"${release_lines}"

    if ! realm_leftover="$(realm_leftover_line)"; then
        die "The Keycloak realm check for run ${RUN} failed; see the errors above."
    fi
    [[ -z "${realm_leftover}" ]] || LEFTOVERS+=("${realm_leftover}")

    if (( ${#LEFTOVERS[@]} )); then
        err "Run ${RUN} left objects behind on the outer cluster:"
        local leftover
        for leftover in "${LEFTOVERS[@]}"; do
            err "  - ${leftover}"
        done
        err "Remove them (or rerun ${SCRIPT_DIR}/vcluster-run.sh down ${RUN} after fixing the cause) and try again."
        exit 1
    fi
    log "Verification scan found nothing named after run ${RUN} on the outer cluster."
}

cmd_down() {
    validate_env
    log "Tearing run ${RUN} down."

    run_phase "aap-org" "${SCRIPT_DIR}/aap-org.sh" delete "${RUN}"
    run_phase "kafka-users" "${SCRIPT_DIR}/kafka-users.sh" delete "${RUN}"
    run_phase "openbao-namespace" "${SCRIPT_DIR}/openbao-namespace.sh" delete "${RUN}"
    run_phase "keycloak-realm" "${SCRIPT_DIR}/keycloak-realm.sh" delete "${RUN}"
    run_phase "delete-cluster" "${SCRIPT_DIR}/vcluster-runtime.sh" delete-cluster "${RUN}"
    run_phase "bootstrap" "${SCRIPT_DIR}/bootstrap-vcluster.sh" delete "${RUN}"
    run_phase "output-dir" remove_out_dir
    verify_cleanup
    log "=== run ${RUN}: down complete ==="
}

# ── Dispatch ─────────────────────────────────────────────────────────────────
# COMMAND, VCLUSTER_OUT_DIR and KUBECONFIG are set in parse_args from the
# arguments and the environment; pre-declaring them here would clobber the
# caller's exported values with empty strings.
parse_args "$@"
case "${COMMAND}" in
    up) cmd_up ;;
    down) cmd_down ;;
esac
