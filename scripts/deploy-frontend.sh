#!/usr/bin/env bash
#
# deploy-frontend.sh - build the React app and publish it to S3 + CloudFront.
#
# Usage:
#   ./scripts/deploy-frontend.sh
#
# Required environment (or pass as flags):
#   S3_BUCKET                   target bucket, from the starttech-infra outputs
#   CLOUDFRONT_DISTRIBUTION_ID  distribution to invalidate
#   AWS_REGION                  default: us-east-1
#
# This mirrors what .github/workflows/frontend-ci-cd.yml does, so you can
# deploy by hand when the pipeline is unavailable.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(dirname "$SCRIPT_DIR")"
FRONTEND_DIR="${REPO_ROOT}/frontend"

AWS_REGION="${AWS_REGION:-us-east-1}"
S3_BUCKET="${S3_BUCKET:-}"
CLOUDFRONT_DISTRIBUTION_ID="${CLOUDFRONT_DISTRIBUTION_ID:-}"

# Relative, so the browser calls the API on the same CloudFront origin it
# loaded the page from. Anything absolute here reintroduces mixed content.
VITE_API_BASE_URL="${VITE_API_BASE_URL:-/api/v1}"

# Git Bash (MSYS) rewrites values that look like absolute POSIX paths into
# Windows paths when invoking a native program, turning /api/v1 into
# "C:/Program Files/Git/api/v1". frontend/.env.production is the real source of
# this value for that reason; this guard stops the shell mangling it as well.
export MSYS_NO_PATHCONV=1
export MSYS2_ARG_CONV_EXCL='*' 

if [[ -t 1 ]]; then
  BLUE=$'\033[0;34m'; GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; RESET=$'\033[0m'
else
  BLUE=''; GREEN=''; RED=''; RESET=''
fi
info() { echo "${BLUE}==>${RESET} $*"; }
ok()   { echo "${GREEN}OK:${RESET} $*"; }
fail() { echo "${RED}ERROR:${RESET} $*" >&2; exit 1; }

# --- Preflight --------------------------------------------------------------
for cmd in node npm aws; do
  command -v "$cmd" >/dev/null 2>&1 || fail "$cmd is not installed."
done

[[ -n "$S3_BUCKET" ]] || fail "S3_BUCKET is not set. Get it with: terraform -chdir=../starttech-infra/terraform output -raw frontend_bucket_name"
[[ -n "$CLOUDFRONT_DISTRIBUTION_ID" ]] || fail "CLOUDFRONT_DISTRIBUTION_ID is not set."

aws sts get-caller-identity >/dev/null 2>&1 || fail "AWS credentials are not configured."

cd "$FRONTEND_DIR"

# --- Build ------------------------------------------------------------------
info "Installing dependencies (npm ci)"
npm ci

info "Running security audit"
# Advisory only. A new high-severity advisory in a transitive dependency
# should be visible, but should not block a deploy that is otherwise fine.
npm audit --audit-level=high || echo "Audit reported findings - review them, continuing."

info "Building with VITE_API_BASE_URL=${VITE_API_BASE_URL}"
VITE_API_BASE_URL="$VITE_API_BASE_URL" npm run build

[[ -d dist ]] || fail "Build produced no dist/ directory."

# --- Upload -----------------------------------------------------------------
# Two passes, because the cache headers differ.
#
# Vite fingerprints every asset filename with a content hash, so those files
# can be cached effectively forever - a new build produces new names.
# index.html must never be cached, because it is the file that points at the
# current set of hashed assets. Cache it and browsers keep loading the old
# bundle after a deploy.

info "Uploading hashed assets with long-lived caching"
aws s3 sync dist/ "s3://${S3_BUCKET}/" \
  --region "$AWS_REGION" \
  --delete \
  --cache-control "public,max-age=31536000,immutable" \
  --exclude "index.html" \
  --exclude "*.map"

info "Uploading index.html with no-cache"
aws s3 cp dist/index.html "s3://${S3_BUCKET}/index.html" \
  --region "$AWS_REGION" \
  --cache-control "no-cache,no-store,must-revalidate" \
  --content-type "text/html"

# --- Invalidate -------------------------------------------------------------
info "Creating CloudFront invalidation"
INVALIDATION_ID="$(aws cloudfront create-invalidation \
  --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" \
  --paths "/*" \
  --query 'Invalidation.Id' --output text)"

ok "Invalidation ${INVALIDATION_ID} created."

info "Waiting for the invalidation to complete (usually under 2 minutes)"
aws cloudfront wait invalidation-completed \
  --distribution-id "$CLOUDFRONT_DISTRIBUTION_ID" \
  --id "$INVALIDATION_ID"

DOMAIN="$(aws cloudfront get-distribution --id "$CLOUDFRONT_DISTRIBUTION_ID" \
  --query 'Distribution.DomainName' --output text)"

ok "Frontend deployed: https://${DOMAIN}"
