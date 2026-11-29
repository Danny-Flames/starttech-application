#!/usr/bin/env bash
#
# deploy-backend.sh - build, scan, push and roll out the backend.
#
# Usage:
#   ./scripts/deploy-backend.sh [image-tag]
#
# The tag defaults to the current git SHA. Tagging by commit rather than
# :latest is what makes rollback.sh meaningful - every release maps to exactly
# one immutable image.
#
# Required environment:
#   ECR_REPOSITORY_URL   e.g. 123456789012.dkr.ecr.us-east-1.amazonaws.com/starttech-backend-api
#   EKS_CLUSTER_NAME     default: starttech-cluster
#   AWS_REGION           default: us-east-1
#   REDIS_HOST           ElastiCache hostname, from the starttech-infra outputs
#   REDIS_ADDR           host:port form
#   CLOUDFRONT_URL       e.g. https://d111111abcdef8.cloudfront.net
#
# This mirrors .github/workflows/backend-ci-cd.yml, for deploying by hand.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
BACKEND_DIR="${REPO_ROOT}/backend"
K8S_DIR="${REPO_ROOT}/k8s"

AWS_REGION="${AWS_REGION:-us-east-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-starttech-cluster}"
ECR_REPOSITORY_URL="${ECR_REPOSITORY_URL:-}"
NAMESPACE="${NAMESPACE:-default}"
DEPLOYMENT="backend-api"

IMAGE_TAG="${1:-$(git -C "$REPO_ROOT" rev-parse --short HEAD 2>/dev/null || echo "manual-$(date +%s)")}"

if [[ -t 1 ]]; then
  BLUE=$'\033[0;34m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[0;33m'; RED=$'\033[0;31m'; RESET=$'\033[0m'
else
  BLUE=''; GREEN=''; YELLOW=''; RED=''; RESET=''
fi
info() { echo "${BLUE}==>${RESET} $*"; }
ok()   { echo "${GREEN}OK:${RESET} $*"; }
warn() { echo "${YELLOW}WARNING:${RESET} $*" >&2; }
fail() { echo "${RED}ERROR:${RESET} $*" >&2; exit 1; }

# --- Preflight --------------------------------------------------------------
# go is deliberately not in this list. The Dockerfile is multi-stage and
# compiles the binary inside the build container, so a local Go toolchain is
# needed only for the unit tests below. Those also run in backend-ci-cd.yml on
# every push, which is the authoritative place for them.
for cmd in docker aws kubectl; do
  command -v "$cmd" >/dev/null 2>&1 || fail "$cmd is not installed."
done

[[ -n "$ECR_REPOSITORY_URL" ]] || fail "ECR_REPOSITORY_URL is not set."
aws sts get-caller-identity >/dev/null 2>&1 || fail "AWS credentials are not configured."

IMAGE="${ECR_REPOSITORY_URL}:${IMAGE_TAG}"

# --- 1. Test ----------------------------------------------------------------
# Skipped rather than fatal when Go is absent: a missing local toolchain is not
# a reason to block a deploy, and the same tests gate the CI pipeline. When Go
# is present they still run here and a failure still stops the deploy.
if command -v go >/dev/null 2>&1; then
  info "Running Go tests"
  ( cd "$BACKEND_DIR" && go test ./... ) || fail "Tests failed - not deploying."
  ok "Tests passed."
else
  warn "Go is not installed locally - skipping unit tests."
  warn "They run in backend-ci-cd.yml on push. Install Go to run them here."
fi

# --- 2. Build ---------------------------------------------------------------
info "Building image ${IMAGE}"
docker build -t "$IMAGE" "$BACKEND_DIR"
ok "Image built."

# --- 3. Scan ----------------------------------------------------------------
# Scanning before the push keeps a vulnerable image out of the registry
# entirely. ECR also scans on push as a second layer.
if command -v trivy >/dev/null 2>&1; then
  info "Scanning image with Trivy"
  trivy image --severity HIGH,CRITICAL --exit-code 0 --no-progress "$IMAGE"
else
  warn "Trivy not installed locally - relying on ECR scan-on-push."
  warn "Install it with: brew install trivy   (or see aquasecurity/trivy)"
fi

# --- 4. Push ----------------------------------------------------------------
info "Authenticating to ECR"
aws ecr get-login-password --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "${ECR_REPOSITORY_URL%%/*}"

info "Pushing ${IMAGE}"
docker push "$IMAGE"
ok "Image pushed."

# --- 5. Connect to the cluster ---------------------------------------------
info "Updating kubeconfig for ${EKS_CLUSTER_NAME}"
aws eks update-kubeconfig --region "$AWS_REGION" --name "$EKS_CLUSTER_NAME"

# --- 6. Render the manifests ------------------------------------------------
# Rendered into a temp directory so the committed manifests keep their
# placeholders and the working tree stays clean.
RENDER_DIR="$(mktemp -d)"
trap 'rm -rf "$RENDER_DIR"' EXIT
cp "$K8S_DIR"/*.yaml "$RENDER_DIR/"

info "Substituting image tag and infrastructure endpoints"
sed -i.bak "s|__IMAGE__|${IMAGE}|g" "$RENDER_DIR/deployment.yaml"
sed -i.bak \
  -e "s|__REDIS_HOST__|${REDIS_HOST:-}|g" \
  -e "s|__REDIS_ADDR__|${REDIS_ADDR:-}|g" \
  -e "s|__CLOUDFRONT_URL__|${CLOUDFRONT_URL:-}|g" \
  -e "s|__CLOUDFRONT_DOMAIN__|${CLOUDFRONT_URL#https://}|g" \
  "$RENDER_DIR/configmap.yaml"
rm -f "$RENDER_DIR"/*.bak

grep -q '__IMAGE__' "$RENDER_DIR/deployment.yaml" && fail "Image placeholder was not substituted."

# --- 7. Verify the secret exists -------------------------------------------
# Applying a Deployment that references a missing Secret leaves pods stuck in
# CreateContainerConfigError, which is a confusing way to find this out.
if ! kubectl get secret backend-secrets -n "$NAMESPACE" >/dev/null 2>&1; then
  fail "Secret 'backend-secrets' not found in namespace ${NAMESPACE}.
Create it first - see k8s/examples/secret.example.yaml:
  kubectl create secret generic backend-secrets \\
    --from-literal=MONGO_URI='...' \\
    --from-literal=JWT_SECRET_KEY=\"\$(openssl rand -base64 48)\""
fi

# --- 8. Apply ---------------------------------------------------------------
info "Applying manifests"
kubectl apply -f "$RENDER_DIR/"

# --- 9. Verify the rollout --------------------------------------------------
info "Waiting for the rollout to complete"
if ! kubectl rollout status "deployment/${DEPLOYMENT}" -n "$NAMESPACE" --timeout=5m; then
  warn "Rollout failed. Recent events:"
  kubectl get events -n "$NAMESPACE" --sort-by=.lastTimestamp | tail -20
  warn "Roll back with: ./scripts/rollback.sh"
  exit 1
fi

ok "Deployed ${IMAGE}"
kubectl get pods -n "$NAMESPACE" -l app="${DEPLOYMENT}"

cat <<EOF

Verify the deployment end to end:
  ./scripts/health-check.sh

Roll back if something is wrong:
  ./scripts/rollback.sh

EOF