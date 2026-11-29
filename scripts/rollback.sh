#!/usr/bin/env bash
#
# rollback.sh - return the backend to a previous known-good revision.
#
# Usage:
#   ./scripts/rollback.sh            # roll back one revision
#   ./scripts/rollback.sh --list     # show the revision history
#   ./scripts/rollback.sh 7          # roll back to a specific revision
#
# This works because every deploy pushes an image tagged with its git SHA and
# records a new ReplicaSet. Deploying :latest would make rollback meaningless -
# the tag would point at whatever was built most recently.
#
# Environment:
#   EKS_CLUSTER_NAME   default: starttech-cluster
#   AWS_REGION         default: us-east-1
#   NAMESPACE          default: default

set -euo pipefail

AWS_REGION="${AWS_REGION:-us-east-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-starttech-cluster}"
NAMESPACE="${NAMESPACE:-default}"
DEPLOYMENT="backend-api"

if [[ -t 1 ]]; then
  BLUE=$'\033[0;34m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'; RED=$'\033[0;31m'; RESET=$'\033[0m'
else
  BLUE=''; GREEN=''; YELLOW=''; RED=''; RESET=''
fi
info() { echo "${BLUE}==>${RESET} $*"; }
ok()   { echo "${GREEN}OK:${RESET} $*"; }
warn() { echo "${YELLOW}WARNING:${RESET} $*" >&2; }
fail() { echo "${RED}ERROR:${RESET} $*" >&2; exit 1; }

command -v kubectl >/dev/null 2>&1 || fail "kubectl is not installed."

# Make sure kubectl is pointed at the right cluster before touching anything.
if ! kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" >/dev/null 2>&1; then
  warn "Deployment not reachable - refreshing kubeconfig."
  command -v aws >/dev/null 2>&1 || fail "aws CLI is not installed."
  aws eks update-kubeconfig --region "$AWS_REGION" --name "$EKS_CLUSTER_NAME"
  kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" >/dev/null 2>&1 \
    || fail "Deployment ${DEPLOYMENT} not found in namespace ${NAMESPACE}."
fi

show_history() {
  info "Revision history for deployment/${DEPLOYMENT}"
  kubectl rollout history "deployment/${DEPLOYMENT}" -n "$NAMESPACE"
  echo
  info "Currently running"
  kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" \
    -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
}

if [[ "${1:-}" == "--list" || "${1:-}" == "-l" ]]; then
  show_history
  exit 0
fi

show_history
echo

TARGET_REVISION="${1:-}"

if [[ -n "$TARGET_REVISION" ]]; then
  [[ "$TARGET_REVISION" =~ ^[0-9]+$ ]] || fail "Revision must be a number. Use --list to see them."
  info "Rolling back to revision ${TARGET_REVISION}"
  read -r -p "Type 'rollback' to confirm: " confirm
  [[ "$confirm" == "rollback" ]] || fail "Aborted."
  kubectl rollout undo "deployment/${DEPLOYMENT}" -n "$NAMESPACE" --to-revision="$TARGET_REVISION"
else
  info "Rolling back to the previous revision"
  read -r -p "Type 'rollback' to confirm: " confirm
  [[ "$confirm" == "rollback" ]] || fail "Aborted."
  kubectl rollout undo "deployment/${DEPLOYMENT}" -n "$NAMESPACE"
fi

info "Waiting for the rollback to complete"
if ! kubectl rollout status "deployment/${DEPLOYMENT}" -n "$NAMESPACE" --timeout=5m; then
  fail "Rollback did not complete. Inspect with:
  kubectl describe deployment/${DEPLOYMENT} -n ${NAMESPACE}
  kubectl get events -n ${NAMESPACE} --sort-by=.lastTimestamp | tail -20"
fi

echo
ok "Rolled back."
kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" \
  -o jsonpath='Now running: {.spec.template.spec.containers[0].image}{"\n"}'
kubectl get pods -n "$NAMESPACE" -l app="$DEPLOYMENT"

cat <<EOF

${YELLOW}Note:${RESET} this rolls back the running pods only. If the bad deploy also
changed the ConfigMap or the manifests in k8s/, revert those in git and
redeploy, or the next rollout reintroduces the problem.

Verify with: ./scripts/health-check.sh

EOF
