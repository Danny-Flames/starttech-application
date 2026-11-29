# starttech-application

Application source and delivery pipelines for the StartTech platform: a React frontend
published to S3 + CloudFront, and a Golang API running on Amazon EKS behind an
Application Load Balancer.

The infrastructure that hosts all of this lives in a separate repository,
**starttech-infra**. Provision that first.

**Author:** Daniel Ekpa Egwoke · AltSchool Africa Cloud Engineering · Baraka 2026 Cohort

---

## Contents

1. [How a request flows](#how-a-request-flows)
2. [Repository layout](#repository-layout)
3. [Prerequisites](#prerequisites)
4. [Configuration](#configuration)
5. [Running locally](#running-locally)
6. [Deploying](#deploying)
7. [Operating](#operating)
8. [Design decisions](#design-decisions)
9. [Troubleshooting](#troubleshooting)

---

## How a request flows

```
browser ──HTTPS──▶ CloudFront ──┬── *       ──▶ S3        (React build)
                                │
                                └── /api/*  ──▶ ALB :80
                                                 │
                                                 ▼
                                         node :30080 (NodePort)
                                                 │
                                                 ▼
                                      Service ──▶ pod :8080 (Golang API)
                                                 │
                                                 ├──▶ MongoDB Atlas (via NAT)
                                                 └──▶ ElastiCache Redis
```

Both tiers are served from one CloudFront domain. That is what lets the frontend call the
API with relative paths such as `/api/v1/health` and never trip the browser's
mixed-content policy — there is no second origin, and no plain-HTTP request.

---

## Repository layout

```
starttech-application/
├── .github/workflows/
│   ├── frontend-ci-cd.yml    # npm ci → audit → build → S3 sync → invalidate
│   └── backend-ci-cd.yml     # go test → build → Trivy scan → ECR → kubectl apply
├── frontend/                 # React 19 + Vite + TanStack Router
│   ├── package.json
│   ├── vite.config.ts        # dev proxy mirroring the CloudFront routing
│   └── src/
├── backend/                  # Golang API (Gin)
│   ├── main.go
│   ├── Dockerfile            # multi-stage, non-root, HEALTHCHECK
│   ├── .dockerignore
│   └── internal/
├── k8s/
│   ├── configmap.yaml        # non-secret config, placeholders filled at deploy
│   ├── deployment.yaml       # rolling update, probes, 8080
│   ├── service.yaml          # NodePort 30080
│   ├── ingress.yaml          # ALB ingress class — documented alternative
│   └── examples/
│       └── secret.example.yaml
├── scripts/
│   ├── deploy-frontend.sh
│   ├── deploy-backend.sh
│   ├── health-check.sh
│   └── rollback.sh
└── README.md
```

### Where the application source came from

`frontend/` and `backend/` are **copies**, not submodules, taken from:

| Source | Lands at |
|---|---|
| [`Innocent9712/much-to-do`](https://github.com/Innocent9712/much-to-do.git), branch **`feature/full-stack`** | — |
| `Client/` | `frontend/` |
| `Server/MuchToDo/` | `backend/` |

The repository's default branch is `master`, which holds only an initial commit — the
application lives on the feature branches, so the branch matters as much as the URL. To
fetch the source yourself:

```bash
git clone -b feature/full-stack https://github.com/Innocent9712/much-to-do.git
```

They are copied in rather than referenced as a git submodule because the assessment's
required structure specifies `frontend/` and `backend/` as directories in this repository,
and the pipelines build straight from those paths.

**Changes made to the upstream source**, all deliberate and explained in
[Design decisions](#design-decisions):

| Change | Why |
|---|---|
| `Server/MuchToDo/cmd/api/main.go` → `backend/main.go` | Matches the required file structure; `Makefile` and the `swag -g` flag updated to suit |
| `internal/routes/routes.go` — every route moved under an `/api/v1` group, `/health` also kept at the root | CloudFront forwards `/api/*` to the ALB without stripping the prefix; the root path serves the ALB and kubelet probes |
| `gofmt -w` across `backend/` | Four upstream files were unformatted, and the backend pipeline fails on unformatted code |
| `frontend/vite.config.ts` — added a `/api` dev-server proxy and an explicit `build` block | Reproduces the CloudFront routing locally, so relative paths behave the same in both environments |
| `frontend/.env.example` — `VITE_API_BASE_URL=/api/v1` | Relative, to avoid the mixed-content block |
| Removed `Server/MuchToDo/docker-compose.yaml` and `handlers_test.go.cp` | Local development tooling for mongo-express and redis-commander, not part of this deployment |
| Added `backend/Dockerfile` and `backend/.dockerignore` | Neither existed upstream |

Everything else under `frontend/` and `backend/` is unmodified upstream code.

---

## Prerequisites

| Tool | Version | For |
|---|---|---|
| Node.js | 22+ | Frontend build |
| Go | 1.25+ | Backend build and tests (`go.mod` pins 1.25.1) |
| Docker | 24+ | Container image |
| kubectl | 1.30+ | Deploying to EKS |
| AWS CLI | v2 | ECR, S3, CloudFront, EKS |
| Trivy | any | Local image scanning (optional; CI always scans) |

Plus: the **starttech-infra** stack applied, and a **MongoDB Atlas** cluster whose IP
access list includes the NAT Gateway Elastic IP from that stack's outputs.

---

## Configuration

### GitHub Actions secrets

Take the values from `terraform output application_repo_secrets` in starttech-infra.

| Secret | Example | Used by |
|---|---|---|
| `AWS_ACCESS_KEY_ID` | `AKIA...` | both pipelines |
| `AWS_SECRET_ACCESS_KEY` | `...` | both pipelines |
| `S3_BUCKET` | `starttech-frontend-bucket-a1b2c3d4` | frontend |
| `CLOUDFRONT_DISTRIBUTION_ID` | `E1A2B3C4D5E6F7` | frontend |
| `CLOUDFRONT_URL` | `https://d111111abcdef8.cloudfront.net` | backend |
| `REDIS_HOST` | `starttech-redis.abc123.0001.use1.cache.amazonaws.com` | backend |
| `REDIS_ADDR` | `starttech-redis.abc123.0001.use1.cache.amazonaws.com:6379` | backend |

Optional repository **variables**: `AWS_REGION` (default `us-east-1`) and
`EKS_CLUSTER_NAME` (default `starttech-cluster`).

### The Kubernetes secret

Created once by hand, never committed:

```bash
aws eks update-kubeconfig --region us-east-1 --name starttech-cluster

kubectl create secret generic backend-secrets \
  --from-literal=MONGO_URI='mongodb+srv://user:pass@cluster0.mongodb.net/much_todo_db?retryWrites=true&w=majority' \
  --from-literal=JWT_SECRET_KEY="$(openssl rand -base64 48)"
```

Both pipelines check this exists before applying, because a Deployment that references a
missing Secret leaves pods in `CreateContainerConfigError` rather than failing loudly.

---

## Running locally

### Backend

```bash
cd backend
cp .env.example .env     # set MONGO_URI and JWT_SECRET_KEY
go run ./main.go         # listens on :8080
```

Or in Docker:

```bash
cd backend
docker build -t starttech-backend-api:local .
docker run --rm -p 8080:8080 --env-file .env starttech-backend-api:local
curl -i http://localhost:8080/health
```

### Frontend

```bash
cd frontend
npm ci
cp .env.example .env.local
npm run dev              # http://localhost:5173
```

`vite.config.ts` proxies `/api` to `localhost:8080`, which reproduces the CloudFront
routing locally. The same relative URLs therefore work unchanged on a laptop and in
production — there is nothing environment-specific in the application code.

### Tests

```bash
cd backend && go test ./...
cd frontend && npm run lint
```

---

## Deploying

Pushing to `main` is the normal path. Changes under `frontend/` run the frontend
pipeline; changes under `backend/` or `k8s/` run the backend pipeline. Pull requests run
tests and a build but never deploy.

### Backend pipeline

1. `go test ./...` plus `gofmt` and `go vet`
2. Build the image, tagged with the short git SHA
3. Scan it with Trivy for HIGH and CRITICAL vulnerabilities
4. Push to ECR (`starttech-backend-api`)
5. Substitute the tag into `k8s/deployment.yaml`
6. `aws eks update-kubeconfig` and `kubectl apply -f k8s/`
7. `kubectl rollout status deployment/backend-api`
8. Roll back automatically if the rollout fails

### Frontend pipeline

1. `npm ci`
2. `npm audit` (advisory, reported in the job summary)
3. `npm run build` with `VITE_API_BASE_URL=/api/v1`
4. `aws s3 sync` — hashed assets cached for a year, `index.html` with `no-cache`
5. `aws cloudfront create-invalidation --paths "/*"`
6. Verify `/` and a deep link both return 200

### Deploying by hand

```bash
export S3_BUCKET=... CLOUDFRONT_DISTRIBUTION_ID=...
./scripts/deploy-frontend.sh

export ECR_REPOSITORY_URL=... REDIS_HOST=... REDIS_ADDR=... CLOUDFRONT_URL=...
./scripts/deploy-backend.sh
```

---

## Operating

```bash
# Verify every layer, inside out
CLOUDFRONT_URL=https://d111111abcdef8.cloudfront.net ./scripts/health-check.sh

# Revision history
./scripts/rollback.sh --list

# Roll back one revision, or to a specific one
./scripts/rollback.sh
./scripts/rollback.sh 7

# Logs (structured JSON on stdout)
kubectl logs -l app=backend-api --tail=100 -f
```

---

## Design decisions

**The API is mounted under `/api/v1`.**
Upstream, every route sat at the root (`/health`, `/auth/*`, `/tasks/*`). CloudFront
routes its `/api/*` behaviour to the ALB and **does not strip the matched prefix**, so a
call to `/api/v1/auth/login` arrives at the backend with that exact path. An ALB cannot
rewrite paths either, so this could not be solved in infrastructure.
`internal/routes/routes.go` now registers everything under an `/api/v1` group.

**`/health` is also served unprefixed.**
The ALB target group and the Kubernetes probes connect straight to the pod, never through
CloudFront, so they have no `/api` prefix to send. Both paths hit the same handler.

**The frontend uses relative paths.**
`VITE_API_BASE_URL=/api/v1` is set on the build step, not committed in a `.env`, because
Vite inlines `VITE_*` variables at build time — a built artefact cannot be
reconfigured afterwards.

**Liveness and readiness probe different endpoints.**
Liveness uses `/ping`, which returns 200 whenever the process is alive. Readiness uses
`/health`, which pings MongoDB and returns 503 when it is unreachable. Pointing liveness
at a dependency-aware endpoint is a classic outage amplifier: a brief Atlas problem would
make the kubelet start killing healthy pods and turn a blip into a CrashLoopBackOff. With
this split, an affected pod is pulled out of the Service endpoints, stops receiving
traffic, and recovers on its own.

**The image ships a placeholder `.env`.**
`internal/config/config.go` loads configuration with viper's `AutomaticEnv()` followed by
`Unmarshal()`. `Unmarshal` only populates keys viper already knows about, and the
application registers defaults for only six of them. `MONGO_URI`, `DB_NAME`,
`JWT_SECRET_KEY`, `REDIS_ADDR`, `LOG_LEVEL` and `LOG_FORMAT` are not registered, so
supplying them purely as container environment variables can unmarshal as empty strings —
and the pod then crash-loops on a MongoDB error that looks like a network fault. The
placeholder registers every key; the Deployment's `env` overrides them, because viper
ranks environment variables above config-file values.

**Both `REDIS_HOST` and `REDIS_ADDR` are set.**
The specification names `REDIS_HOST`; the Golang config struct actually reads
`REDIS_ADDR` (`host:port`). Setting both satisfies the specification without patching
the configuration loader.

**Images are tagged with the git SHA, never `:latest`.**
One tag maps to exactly one commit, which is what makes `rollback.sh` meaningful. With
`:latest`, rolling back would redeploy whatever was built most recently.

**Static assets and `index.html` get different cache headers.**
Vite fingerprints asset filenames with a content hash, so those can be cached for a year.
`index.html` points at the current set of hashed assets and is uploaded with `no-cache` —
cache it and browsers keep loading the previous bundle after every deploy.

**The Service is a NodePort, and `ingress.yaml` is documented but unused.**
The ALB is provisioned by Terraform because CloudFront needs its DNS name at apply time.
`k8s/ingress.yaml` keeps the AWS Load Balancer Controller path documented and is inert
without the controller installed. The file explains how to switch.

**A Redis outage no longer kills the API.**
`internal/cache/cache.go` called `log.Fatalf` when it could not reach Redis, which exits
the process — so an unreachable ElastiCache endpoint, an empty `REDIS_ADDR` or a security
group slip would put every pod into `CrashLoopBackOff`, even though every request could
still be served from MongoDB. The message said *"Caching will be disabled"* and the
function already had `return &NoOpCache{}` immediately below, but that line was
unreachable. It now logs and falls through to the no-op cache, which is what the message
always claimed, with a 5-second dial and ping timeout so an unresponsive endpoint cannot
stall startup. MongoDB is treated differently and deliberately: it is a hard dependency,
so the application exits on a failed connection and Kubernetes restarts it.

**The Go module path is unchanged.**
`go.mod` still declares `github.com/Innocent9712/much-to-do/Server/MuchToDo`. A module
path is an identifier, not a filesystem location, so it builds correctly from
`backend/`. Renaming it would mean rewriting every import in every file for no functional
gain.

**The example secret lives in `k8s/examples/`.**
`kubectl apply -f k8s/` is not recursive. Had the example sat alongside the real
manifests, every deploy would have overwritten the live secret with its placeholders.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Pods in `CreateContainerConfigError` | `backend-secrets` missing | Create it — see [Configuration](#configuration) |
| Pods crash-loop on a Mongo connection error | `MONGO_URI` empty, or Atlas blocking the NAT IP | Check the Secret; add the NAT Gateway IP to the Atlas access list |
| `/api/v1/health` returns HTML with a 200 | The `/api/*` behaviour is missing, so CloudFront served S3 and hit the SPA rewrite | Confirm the ordered cache behaviour exists in starttech-infra |
| `/api/...` returns 404 JSON | Routes not under `/api/v1` | Confirm `APIBasePath` in `internal/routes/routes.go` |
| Target group permanently unhealthy | Readiness failing, or the NodePort does not match | `./scripts/health-check.sh`; `nodePort` must equal `var.backend_node_port` |
| Deep links 404 instead of loading | Custom error responses missing | 403 and 404 must map to `/index.html` with status 200 |
| Frontend still shows the old build | `index.html` was cached | Confirm it was uploaded with `no-cache`, then invalidate |
| API calls go to `localhost:8080` in production | `VITE_API_BASE_URL` not set at build time | It is set on the build step; confirm it was not overridden |
| `rollout status` times out | Image cannot be pulled, or readiness never passes | `kubectl describe pod -l app=backend-api`; check ECR permissions |
| Pods `CrashLoopBackOff`, logs show `could not connect to MongoDB` | The NAT Gateway IP is not on the MongoDB Atlas access list | Add it in Atlas, then `kubectl rollout restart deployment/backend-api` |
| Logs show `Could not connect to Redis ... Caching will be disabled` but pods stay up | Expected — the cache is optional and falls back to a no-op | Check `REDIS_ADDR` in the ConfigMap and the ElastiCache security group if you want caching active |
| Frontend pipeline fails at `npm run build` | `tsc -b` found type errors | Run `npm run build` locally first; the build runs TypeScript before Vite |
| `gofmt` step fails the backend pipeline | Formatting drift | `gofmt -w .` inside `backend/`, then commit |
| `kubectl` says you are not authorised | Your IAM identity has no EKS access entry | Add your ARN to `cluster_admin_principal_arns` in starttech-infra |
