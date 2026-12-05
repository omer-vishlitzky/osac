#!/usr/bin/env bash
# vcluster runtime wrapper for per-run vclusters on a shared OpenShift
# "outer" cluster (OSAC-8709).
#
# The installer owns the lifecycle of one vcluster per run, exactly the way
# scripts/dev-full/kind-runtime.sh owns its Kind cluster: a shared
# long-lived outer cluster hosts every run's vcluster in its own namespace
# (vc-<run>), and each run's kubeconfig is minted for the vcluster API
# through a passthrough route. This script encapsulates:
#   - check                 : every required tool plus the
#                             REMOTE_KUBECONFIG / CLUSTER_DOMAIN inputs
#   - create-cluster <run>  : host namespace, nonroot SCC RoleBinding,
#                             UID-range read, values render, helm install,
#                             pod wait, API route, kubeconfig mint, orders
#                             namespace
#   - delete-cluster <run>  : helm release, host namespace, then the orders
#                             namespace when this run created it
#
# It is BOTH:
#   - sourceable   — defines check_prerequisites / create_cluster /
#                    delete_cluster
#   - an executable — subcommands used by the Makefile / CI wiring:
#       vcluster-runtime.sh check
#       vcluster-runtime.sh create-cluster <run>
#       vcluster-runtime.sh delete-cluster <run>
#
# Environment:
#   RUN                    run name when no argument is given
#                          (^[a-z0-9]{1,12}$; lowercase letters and digits
#                          only, no '-': generated names add prefixes to it
#                          and must stay within the 63-character DNS label
#                          limit)
#   REMOTE_KUBECONFIG      kubeconfig of the outer cluster (required)
#   CLUSTER_DOMAIN         ingress domain of the outer cluster (required
#                          for create-cluster; the API route publishes
#                          vcluster-api-<run>.<domain>)
#   VCLUSTER_OUT_DIR       where to write the run's files
#                          (default: <osac-installer>/.vcluster-runs/<run>)
#   VCLUSTER_CHART_VERSION vcluster chart version (default: 0.36.1, the
#                          POC-verified chart; bump it together with the
#                          vcluster CLI, which talks to the chart's syncer)
#
# All diagnostics go to stderr so stdout stays clean.

set -euo pipefail

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)"
INSTALLER_DIR="$(CDPATH= cd -- "${SCRIPT_DIR}/../.." >/dev/null && pwd)"
# shellcheck source=../lib.sh
source "${SCRIPT_DIR}/../lib.sh"

# ── Configuration ────────────────────────────────────────────────────────────
VCLUSTER_CHART_VERSION="${VCLUSTER_CHART_VERSION:-0.36.1}"
VCLUSTER_CHART_REPO="https://charts.loft.sh"
VCLUSTER_CHART_NAME="vcluster"
# One year in seconds: the 8760h token duration the POC validated.
VCLUSTER_TOKEN_EXPIRATION_SECONDS=31536000
# The UID-range annotation appears right after namespace creation; poll it
# briefly (30 x 2s by default). Tunable so tests can exercise the timeout
# without waiting a full minute.
VCLUSTER_UID_POLL_TIMEOUT="${VCLUSTER_UID_POLL_TIMEOUT:-60}"
VCLUSTER_UID_POLL_INTERVAL="${VCLUSTER_UID_POLL_INTERVAL:-2}"

# Outer-cluster namespaces and services, fixed by the shared infrastructure
# installed with `make install-infra PLATFORM=openshift PROFILE=vmaas-ci
# NS=osac` on the outer cluster.
OUTER_DNS_NAMESPACE="openshift-dns"
OUTER_DNS_SERVICE="dns-default"
# The ClusterOrder namespace on the outer cluster (OSAC-8054): in remote
# mode the operator's baremetalworker reconciler creates the InfraEnv and
# its pull secret in the ClusterOrder's namespace through the outer
# kubeconfig and lists Agents there. Created only when absent and labelled
# with the run; a pre-existing shared `osac` namespace (the shared AAP and
# CA bundle live there) is never labelled or deleted.
ORDERS_NAMESPACE="osac"
# The run-identity label marking the objects a run creates in the outer
# cluster; the teardown deletes the orders namespace only when it carries
# this run's name.
INSTANCE_LABEL_KEY="osac.openshift.io/instance"

VCLUSTER_VALUES_TEMPLATE="${SCRIPT_DIR}/values.yaml.template"

# ── Logging (stderr only) ────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
log()  { echo -e "${GREEN}[+]${NC} $*" >&2; }
warn() { echo -e "${YELLOW}[!]${NC} $*" >&2; }
err()  { echo -e "${RED}[x]${NC} $*" >&2; }
info() { echo -e "${BLUE}[i]${NC} $*" >&2; }

# ── Input validation ─────────────────────────────────────────────────────────
validate_run_name() {
  local run="$1"
  if [[ ! "${run}" =~ ^[a-z0-9]{1,12}$ ]]; then
    err "Run name '${run}' must be 1-12 lowercase letters and digits, with no '-'."
    return 1
  fi
}

require_remote_kubeconfig() {
  if [[ -z "${REMOTE_KUBECONFIG:-}" ]]; then
    err "REMOTE_KUBECONFIG is not set. Point it at the outer cluster's kubeconfig."
    return 1
  fi
  if [[ ! -r "${REMOTE_KUBECONFIG}" ]]; then
    err "REMOTE_KUBECONFIG (${REMOTE_KUBECONFIG}) is not a readable file."
    return 1
  fi
}

# ── Outer-cluster lookups ────────────────────────────────────────────────────
# Read a namespace's UID-range annotation value.
namespace_uid_annotation() {
  local namespace="$1"
  kubectl --kubeconfig "${REMOTE_KUBECONFIG}" get namespace "${namespace}" \
    -o jsonpath='{.metadata.annotations.openshift\.io/sa\.scc\.uid-range}'
}

# Whether a namespace exists on the outer cluster. Returns 1 when it is
# NotFound; any other lookup error aborts, so a blind create can never
# follow an unreachable or unauthorized API server.
namespace_exists() {
  local namespace="$1" output
  if output="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" get namespace "${namespace}" -o name 2>&1)"; then
    return 0
  fi
  case "${output}" in
    *"NotFound"*) return 1 ;;
  esac
  err "Cannot read namespace ${namespace} on the outer cluster."
  err "${output}"
  exit 1
}

# Whether the vcluster API route exists in the run's host namespace.
route_exists() {
  local namespace="$1" output
  if output="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${namespace}" \
      get route vcluster-api -o name 2>&1)"; then
    return 0
  fi
  case "${output}" in
    *"NotFound"*) return 1 ;;
  esac
  err "Cannot read route vcluster-api in namespace ${namespace} on the outer cluster."
  err "${output}"
  exit 1
}

# ── Prerequisites ────────────────────────────────────────────────────────────
check_prerequisites() {
  local missing=() cmd
  for cmd in helm kubectl oc vcluster jq curl openssl python3; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    err "Missing required tools: ${missing[*]}"
    exit 1
  fi

  require_remote_kubeconfig || exit 1

  if [[ -z "${CLUSTER_DOMAIN:-}" ]]; then
    err "CLUSTER_DOMAIN is not set. Set it to the outer cluster's ingress domain (the domain its routes publish)."
    exit 1
  fi

  log "All vcluster prerequisites met"
}

# ── Cluster lifecycle ────────────────────────────────────────────────────────
create_cluster() {
  if (( $# > 1 )); then
    err "usage: create_cluster <run>"
    return 1
  fi
  local run="${1-${RUN:-}}"
  if [[ -z "${run}" ]]; then
    err "No run name given. Pass it as an argument (create-cluster <run>) or set RUN."
    return 1
  fi
  validate_run_name "${run}" || return 1
  require_remote_kubeconfig || return 1
  if [[ -z "${CLUSTER_DOMAIN:-}" ]]; then
    err "CLUSTER_DOMAIN is not set. Set it to the outer cluster's ingress domain."
    return 1
  fi

  local host_namespace="vc-${run}"
  local out_dir="${VCLUSTER_OUT_DIR:-${INSTALLER_DIR}/.vcluster-runs/${run}}"

  # 1. Host namespace, get-then-create (never a blind create). The instance
  #    label marks the namespace as this run's; deletion is name-anchored
  #    (vc-<run>) either way.
  if namespace_exists "${host_namespace}"; then
    log "Namespace ${host_namespace} already exists on the outer cluster"
  else
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" create namespace "${host_namespace}"
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" label namespace "${host_namespace}" \
      "${INSTANCE_LABEL_KEY}=${run}" --overwrite
  fi

  # 2. The osac chart's hook Jobs run with a fixed non-root UID. The syncer
  #    creates their pods in the host namespace, whose restricted-v2 SCC
  #    admits only UIDs from the namespace range; nonroot-v2 admits any
  #    non-root UID. Idempotent through the client-dry-run apply pipe.
  if ! kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${host_namespace}" \
      create rolebinding "${run}-nonroot-v2" \
        --clusterrole=system:openshift:scc:nonroot-v2 \
        --group="system:serviceaccounts:${host_namespace}" \
        --dry-run=client -o yaml \
      | kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${host_namespace}" apply -f -; then
    err "Could not create RoleBinding ${run}-nonroot-v2 in namespace ${host_namespace}."
    return 1
  fi

  # 3. First UID of the namespace's allocated UID range. OpenShift sets the
  #    annotation right after namespace creation; poll briefly for it.
  local uid_annotation=""
  if ! retry_until "${VCLUSTER_UID_POLL_TIMEOUT}" "${VCLUSTER_UID_POLL_INTERVAL}" \
      "uid_annotation=\$(namespace_uid_annotation '${host_namespace}') && [[ -n \"\${uid_annotation}\" ]]"; then
    err "Namespace ${host_namespace} has no openshift.io/sa.scc.uid-range annotation. The outer cluster must be OpenShift."
    return 1
  fi
  local vcluster_uid="${uid_annotation%%/*}"
  if [[ ! "${vcluster_uid}" =~ ^[0-9]+$ ]]; then
    err "Cannot parse a numeric UID from namespace ${host_namespace} annotation '${uid_annotation}'."
    return 1
  fi

  # 4. The outer cluster's DNS service ClusterIP, for the values template's
  #    forwarded zones.
  local outer_dns_ip
  if ! outer_dns_ip="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${OUTER_DNS_NAMESPACE}" \
      get service "${OUTER_DNS_SERVICE}" -o jsonpath='{.spec.clusterIP}')"; then
    err "Cannot read service ${OUTER_DNS_SERVICE} in namespace ${OUTER_DNS_NAMESPACE}. Is the outer cluster an OpenShift cluster?"
    return 1
  fi
  if [[ -z "${outer_dns_ip}" ]]; then
    err "Service ${OUTER_DNS_SERVICE} in namespace ${OUTER_DNS_NAMESPACE} has no ClusterIP."
    return 1
  fi

  # 5. Render the values template and refuse any leftover placeholder.
  local api_san="${run}.${host_namespace}.svc.cluster.local"
  local api_route_host="vcluster-api-${run}.${CLUSTER_DOMAIN}"
  local host_zone="${host_namespace}.svc.cluster.local"
  mkdir -p "${out_dir}"
  local values_file="${out_dir}/vcluster-values.yaml"
  sed \
    -e "s|__VCLUSTER_UID__|${vcluster_uid}|g" \
    -e "s|__VCLUSTER_API_SAN__|${api_san}|g" \
    -e "s|__VCLUSTER_API_ROUTE_HOST__|${api_route_host}|g" \
    -e "s|__VCLUSTER_HOST_ZONE__|${host_zone}|g" \
    -e "s|__OUTER_DNS_IP__|${outer_dns_ip}|g" \
    "${VCLUSTER_VALUES_TEMPLATE}" > "${values_file}"
  if grep -q '__[A-Z_]*__' "${values_file}"; then
    err "Rendered values still contain placeholders; see ${values_file}."
    return 1
  fi
  log "Rendered vcluster values to ${values_file}"

  # 6. Install (or upgrade) the vcluster release.
  if ! helm upgrade --install "${run}" "${VCLUSTER_CHART_NAME}" \
      --repo "${VCLUSTER_CHART_REPO}" \
      --version "${VCLUSTER_CHART_VERSION}" \
      --repository-config='' \
      --namespace "${host_namespace}" \
      --values "${values_file}" \
      --wait --timeout 10m \
      --kubeconfig "${REMOTE_KUBECONFIG}"; then
    err "Helm could not install the vcluster release ${run} in namespace ${host_namespace}."
    return 1
  fi

  # 7. helm --wait already waits for the statefulset; this wait gives a
  #    clearer error than helm's generic timeout if the control plane pod
  #    cannot become ready (for example a rejected security context).
  if ! kubectl --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${host_namespace}" \
      wait --for=condition=ready pod \
      --selector "app=vcluster,release=${run}" --timeout=600s; then
    err "The vcluster control plane pod of run ${run} did not become ready within 600s."
    return 1
  fi

  # 8. A passthrough route publishing the vcluster API outside the cluster
  #    network. The template's extraSANs carry the route host, so the minted
  #    kubeconfig's CA verification holds through the router's SNI
  #    passthrough. --port https (the service's NAMED port) is
  #    load-bearing: a numeric targetPort leaves the router's passthrough
  #    backend empty and every connection EOFs.
  if ! route_exists "${host_namespace}"; then
    if ! oc --kubeconfig "${REMOTE_KUBECONFIG}" --namespace "${host_namespace}" \
        create route passthrough vcluster-api \
        --service "${run}" --port https \
        --hostname "${api_route_host}"; then
      err "Could not create the vcluster API route in namespace ${host_namespace}."
      return 1
    fi
  else
    log "Route vcluster-api already exists in namespace ${host_namespace}"
  fi
  log "Published vcluster API route https://${api_route_host}"

  # 9. Mint a long-lived admin kubeconfig for the vcluster. --print writes
  #    the kubeconfig to stdout while the CLI logs to stderr, so the
  #    redirect captures the kubeconfig alone; -s silences the logs too.
  #    --cluster-role creates the service account and its binding inside
  #    the vcluster; --token-expiration is the 8760h duration the POC
  #    validated. Because --server is given, the CLI stops its temporary
  #    port-forward and exits once the token is minted.
  local kubeconfig="${out_dir}/kubeconfig"
  if ! KUBECONFIG="${REMOTE_KUBECONFIG}" vcluster connect "${run}" \
      --namespace "${host_namespace}" \
      --service-account vcluster-admin \
      --cluster-role cluster-admin \
      --token-expiration "${VCLUSTER_TOKEN_EXPIRATION_SECONDS}" \
      --server "https://${api_route_host}" \
      --print -s > "${kubeconfig}"; then
    rm -f "${kubeconfig}"
    err "Could not mint the vcluster kubeconfig for run ${run}."
    return 1
  fi
  if [[ ! -s "${kubeconfig}" ]]; then
    rm -f "${kubeconfig}"
    err "vcluster connect wrote an empty kubeconfig for run ${run}."
    return 1
  fi
  chmod 600 "${kubeconfig}"

  # 10. Prove the kubeconfig works from this machine before anything
  #     depends on it.
  if ! kubectl --kubeconfig "${kubeconfig}" get namespace -o name >/dev/null; then
    err "The minted vcluster kubeconfig ${kubeconfig} cannot list namespaces. Check the API route and the outer cluster's DNS resolution."
    return 1
  fi

  # 11. The orders namespace on the outer cluster (OSAC-8054), created only
  #     when absent. A pre-existing shared `osac` namespace keeps its labels
  #     and is never deleted by a run's teardown; the instance label marks
  #     the namespace this run created, and delete-cluster removes it only
  #     on a label match.
  if namespace_exists "${ORDERS_NAMESPACE}"; then
    log "Namespace ${ORDERS_NAMESPACE} already exists on the outer cluster; the run reuses it for its ClusterOrders"
  else
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${ORDERS_NAMESPACE}
  labels:
    ${INSTANCE_LABEL_KEY}: ${run}
EOF
    log "Created namespace ${ORDERS_NAMESPACE} on the outer cluster for the run's ClusterOrders"
  fi

  # 12. Summary. The kubeconfig holds the admin token; only its path is
  #     printed, never its content.
  log "vcluster run '${run}' is ready"
  log "  outer namespace: ${host_namespace}"
  log "  vcluster API:    https://${api_route_host}"
  log "  kubeconfig:      ${kubeconfig}"
}

delete_cluster() {
  if (( $# > 1 )); then
    err "usage: delete_cluster <run>"
    return 1
  fi
  local run="${1-${RUN:-}}"
  if [[ -z "${run}" ]]; then
    err "No run name given. Pass it as an argument (delete-cluster <run>) or set RUN."
    return 1
  fi
  validate_run_name "${run}" || return 1
  require_remote_kubeconfig || return 1

  local host_namespace="vc-${run}"

  # 1. The vcluster Helm release, BEFORE the namespace deletion: helm
  #    removes the chart's cluster-scoped RBAC (the ClusterRole and
  #    ClusterRoleBinding the syncer needs), which a namespace deletion
  #    would leave behind. --all, not the status filter: a release stuck
  #    in pending-install is invisible to the default filter and still
  #    owns the name; the name is matched exactly in the shell so no other
  #    release is touched.
  local releases
  if ! releases="$(helm list --all --short --namespace "${host_namespace}" \
      --kubeconfig "${REMOTE_KUBECONFIG}")"; then
    err "Cannot list Helm releases in namespace ${host_namespace}."
    return 1
  fi
  if grep -qx -- "${run}" <<<"${releases}"; then
    if ! helm uninstall "${run}" --namespace "${host_namespace}" --wait --timeout 10m \
        --kubeconfig "${REMOTE_KUBECONFIG}"; then
      err "Could not uninstall the vcluster release ${run} from namespace ${host_namespace}."
      return 1
    fi
  else
    log "No vcluster Helm release ${run} in namespace ${host_namespace}; nothing to uninstall"
  fi

  # 2. The host namespace, then wait for its cleanup: termination is
  #    asynchronous and finalizes every object in it.
  kubectl --kubeconfig "${REMOTE_KUBECONFIG}" delete namespace "${host_namespace}" --ignore-not-found
  KUBECONFIG="${REMOTE_KUBECONFIG}" wait_for_namespace_cleanup "${host_namespace}"

  # 3. The orders namespace, but only when this run created it: the
  #    instance label the create step wrote carries the run's name. An
  #    absent namespace, or one labelled for another run (or not labelled
  #    at all), is left in place; the run's ClusterOrders are gone with the
  #    vcluster anyway.
  local label
  if ! label="$(kubectl --kubeconfig "${REMOTE_KUBECONFIG}" get namespace "${ORDERS_NAMESPACE}" \
      -o jsonpath="{.metadata.labels.${INSTANCE_LABEL_KEY//./\\.}}" 2>&1)"; then
    case "${label}" in
      *"NotFound"*)
        log "Namespace ${ORDERS_NAMESPACE} does not exist on the outer cluster; nothing to delete"
        ;;
      *)
        err "Cannot read namespace ${ORDERS_NAMESPACE} on the outer cluster."
        err "${label}"
        return 1
        ;;
    esac
  elif [[ -z "${label}" ]]; then
    log "Namespace ${ORDERS_NAMESPACE} carries no ${INSTANCE_LABEL_KEY} label; not this run's to delete"
  elif [[ "${label}" != "${run}" ]]; then
    log "Namespace ${ORDERS_NAMESPACE} carries ${INSTANCE_LABEL_KEY}=${label}, not ${run}; leaving it in place"
  else
    kubectl --kubeconfig "${REMOTE_KUBECONFIG}" delete namespace "${ORDERS_NAMESPACE}" --ignore-not-found
    KUBECONFIG="${REMOTE_KUBECONFIG}" wait_for_namespace_cleanup "${ORDERS_NAMESPACE}"
    log "Deleted namespace ${ORDERS_NAMESPACE} (labelled for run ${run})"
  fi
}

# ── Subcommand dispatch (only when executed, not sourced) ────────────────────
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  case "${1:-}" in
    check)          check_prerequisites ;;
    create-cluster) shift; create_cluster "$@" ;;
    delete-cluster) shift; delete_cluster "$@" ;;
    "")
      err "usage: vcluster-runtime.sh {check|create-cluster <run>|delete-cluster <run>}"
      exit 2
      ;;
    *)
      err "unknown subcommand: ${1}"
      err "usage: vcluster-runtime.sh {check|create-cluster <run>|delete-cluster <run>}"
      exit 2
      ;;
  esac
fi
