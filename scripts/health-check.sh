#!/usr/bin/env bash
#
# health-check.sh - verify the deployment at every layer.
#
# Usage:
#   ./scripts/health-check.sh
#   CLOUDFRONT_URL=https://d111111abcdef8.cloudfront.net ./scripts/health-check.sh
#
# Checks run from the inside out, so the first failure tells you which layer
# is broken rather than just that the site is down:
#
#   1. pods running and ready
#   2. the Service has endpoints
#   3. the API answers from inside the cluster
#   4. the SPA is served through CloudFront
#   5. the API answers through CloudFront at /api/v1/health
#   6. SPA deep links return 200 rather than 403/404
#
# Exits non-zero if any check fails, so it is usable as a post-deploy gate.

set -uo pipefail

AWS_REGION="${AWS_REGION:-us-east-1}"
EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-starttech-cluster}"
NAMESPACE="${NAMESPACE:-default}"
DEPLOYMENT="backend-api"
CLOUDFRONT_URL="${CLOUDFRONT_URL:-}"

if [[ -t 1 ]]; then
  BLUE=$'\033[0;34m'; GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YELLOW=$'\033[0;33m'; RESET=$'\033[0m'
else
  BLUE=''; GREEN=''; RED=''; YELLOW=''; RESET=''
fi

FAILURES=0
step()  { echo; echo "${BLUE}[$1]${RESET} $2"; }
pass()  { echo "  ${GREEN}PASS${RESET}  $*"; }
fail()  { echo "  ${RED}FAIL${RESET}  $*"; FAILURES=$((FAILURES + 1)); }
skip()  { echo "  ${YELLOW}SKIP${RESET}  $*"; }

command -v kubectl >/dev/null 2>&1 || { echo "kubectl is not installed."; exit 1; }

# --- 1. Pods ----------------------------------------------------------------
step 1/6 "Pod status"
READY="$(kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" \
         -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
DESIRED="$(kubectl get deployment "$DEPLOYMENT" -n "$NAMESPACE" \
           -o jsonpath='{.spec.replicas}' 2>/dev/null || echo 0)"
READY="${READY:-0}"

if [[ "$READY" == "$DESIRED" && "$READY" != "0" ]]; then
  pass "${READY}/${DESIRED} replicas ready"
else
  fail "${READY}/${DESIRED} replicas ready"
  kubectl get pods -n "$NAMESPACE" -l app="$DEPLOYMENT" 2>/dev/null || true
fi

# --- 2. Service endpoints ---------------------------------------------------
# A Service with no endpoints means the selector matches nothing, or every pod
# is failing its readiness probe. The ALB target group goes unhealthy here.
step 2/6 "Service endpoints"
ENDPOINTS="$(kubectl get endpoints "$DEPLOYMENT" -n "$NAMESPACE" \
             -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null || true)"
if [[ -n "$ENDPOINTS" ]]; then
  pass "backed by: ${ENDPOINTS}"
else
  fail "no endpoints - the selector matches nothing, or readiness probes are failing"
fi

# --- 3. API from inside the cluster -----------------------------------------
# Isolates the application from the ingress path: if this passes but the
# CloudFront checks fail, the problem is in the ALB or CloudFront, not the app.
step 3/6 "API from inside the cluster"
IN_CLUSTER="$(kubectl run healthcheck-$RANDOM \
  --namespace "$NAMESPACE" --rm -i --restart=Never --quiet \
  --image=curlimages/curl:8.11.1 --command -- \
  curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
  "http://${DEPLOYMENT}.${NAMESPACE}.svc.cluster.local:8080/health" 2>/dev/null || echo "000")"

if [[ "$IN_CLUSTER" == "200" ]]; then
  pass "/health returned 200 (MongoDB reachable)"
elif [[ "$IN_CLUSTER" == "503" ]]; then
  fail "/health returned 503 - the API is up but a dependency is down.
         Usually MongoDB Atlas: check the NAT Gateway IP is on its access list."
else
  fail "/health returned ${IN_CLUSTER}"
fi

# --- CloudFront URL ---------------------------------------------------------
if [[ -z "$CLOUDFRONT_URL" ]]; then
  echo
  skip "CLOUDFRONT_URL not set - skipping the external checks."
  echo "       Get it with: terraform -chdir=../starttech-infra/terraform output -raw application_url"
  echo
  [[ "$FAILURES" -eq 0 ]] && exit 0 || exit 1
fi

CLOUDFRONT_URL="${CLOUDFRONT_URL%/}"

# --- 4. Frontend through CloudFront -----------------------------------------
step 4/6 "Frontend through CloudFront"
ROOT_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${CLOUDFRONT_URL}/")"
if [[ "$ROOT_CODE" == "200" ]]; then
  pass "GET / returned 200"
else
  fail "GET / returned ${ROOT_CODE} - the S3 origin or the OAC bucket policy is wrong"
fi

# --- 5. API through CloudFront ----------------------------------------------
# The end-to-end check: viewer -> CloudFront -> ALB -> NodePort -> pod.
step 5/6 "API through CloudFront"
API_BODY="$(curl -s --max-time 15 "${CLOUDFRONT_URL}/api/v1/health")"
API_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${CLOUDFRONT_URL}/api/v1/health")"

if [[ "$API_CODE" == "200" ]]; then
  pass "GET /api/v1/health returned 200"
  echo "        ${API_BODY}"
elif [[ "$API_CODE" == "403" || "$API_CODE" == "404" ]]; then
  fail "GET /api/v1/health returned ${API_CODE} and was served as HTML.
         The /api/* cache behaviour is missing, so the request went to S3
         instead of the ALB and hit the SPA error rewrite."
else
  fail "GET /api/v1/health returned ${API_CODE}"
fi

# --- 6. SPA deep links ------------------------------------------------------
# A refresh on a client-side route must return index.html with a 200, not the
# S3 403/404 that would otherwise surface.
step 6/6 "SPA deep-link rewrite"
for route in /todos /profile /health; do
  CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "${CLOUDFRONT_URL}${route}")"
  if [[ "$CODE" == "200" ]]; then
    pass "${route} returned 200"
  else
    fail "${route} returned ${CODE} - check the 403/404 custom error responses"
  fi
done

# --- Summary ----------------------------------------------------------------
echo
if [[ "$FAILURES" -eq 0 ]]; then
  echo "${GREEN}All checks passed.${RESET}  ${CLOUDFRONT_URL}"
  exit 0
else
  echo "${RED}${FAILURES} check(s) failed.${RESET}"
  echo "Logs: kubectl logs -n ${NAMESPACE} -l app=${DEPLOYMENT} --tail=50"
  exit 1
fi
