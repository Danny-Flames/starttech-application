# syntax=docker/dockerfile:1
#
# Multi-stage build for the MuchToDo Golang API.
#
# Build context is this directory (backend/):
#     docker build -t starttech-backend-api:local ./backend
#
#   Stage 1 (builder): compiles a statically linked binary.
#   Stage 2 (runtime): the binary on a minimal Alpine base, running as a
#                      non-root user.
#
# The final image carries no compiler, no module cache and no source code.

# ---------------------------------------------------------------------------
# Stage 1 - builder
# ---------------------------------------------------------------------------
# go.mod declares `go 1.25.1`, so the builder must be at least 1.25 or the
# build fails with a toolchain error.
FROM golang:1.25-alpine AS builder

WORKDIR /src

# Dependencies first, as their own cache layer. Only invalidated when go.mod
# or go.sum changes, so ordinary code edits reuse the download.
COPY go.mod go.sum ./
RUN go mod download

COPY . .

# CGO_ENABLED=0 gives a statically linked binary with no libc dependency,
# which is what allows the minimal runtime stage.
# -trimpath strips local filesystem paths; -s -w drop the symbol table and
# DWARF debug info.
RUN CGO_ENABLED=0 GOOS=linux go build \
        -trimpath \
        -ldflags="-s -w" \
        -o /out/much-to-do \
        .

# ---------------------------------------------------------------------------
# Stage 2 - runtime
# ---------------------------------------------------------------------------
FROM alpine:3.22 AS runtime

# ca-certificates: required for the TLS connection to MongoDB Atlas.
# tzdata: correct timestamps in structured logs.
# wget comes from busybox and backs the HEALTHCHECK below.
RUN apk add --no-cache ca-certificates tzdata

# An unprivileged user. The process binds to 8080, above the privileged range,
# and writes nothing to disk, so root is never needed.
RUN addgroup -S -g 10001 appgroup \
 && adduser  -S -u 10001 -G appgroup -h /app -s /sbin/nologin appuser

WORKDIR /app

# --- Why this .env file exists -------------------------------------------
# internal/config/config.go loads configuration through viper, using
# AutomaticEnv() followed by Unmarshal(). Unmarshal only populates struct
# fields for keys viper already knows about, and the application registers
# defaults for just PORT, ENABLE_CACHE, JWT_EXPIRATION_HOURS, COOKIE_DOMAINS,
# SECURE_COOKIE and ALLOWED_ORIGINS. MONGO_URI, DB_NAME, JWT_SECRET_KEY,
# REDIS_ADDR, LOG_LEVEL and LOG_FORMAT are not registered, so supplying them
# purely as container environment variables can unmarshal as empty strings -
# and the pod then crash-loops on a MongoDB connection error that looks like a
# networking fault but is not.
#
# This placeholder registers every key. Real values arrive from the Kubernetes
# Deployment's env and envFrom, and take precedence: viper ranks environment
# variables above config-file values.
RUN printf '%s\n' \
    'PORT=8080' \
    'MONGO_URI=' \
    'DB_NAME=much_todo_db' \
    'JWT_SECRET_KEY=' \
    'JWT_EXPIRATION_HOURS=72' \
    'ENABLE_CACHE=false' \
    'REDIS_ADDR=' \
    'REDIS_HOST=' \
    'REDIS_PASSWORD=' \
    'ALLOWED_ORIGINS=' \
    'COOKIE_DOMAINS=' \
    'SECURE_COOKIE=true' \
    'LOG_LEVEL=INFO' \
    'LOG_FORMAT=json' \
    > /app/.env

COPY --from=builder /out/much-to-do /app/much-to-do

RUN chown -R appuser:appgroup /app

USER appuser

EXPOSE 8080

# /health pings MongoDB and returns 503 when it is unreachable, and
# `wget --spider` exits non-zero on any non-2xx response. The container is
# therefore only healthy when it can serve requests AND reach its database.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD wget --quiet --tries=1 --spider http://127.0.0.1:8080/health || exit 1

ENTRYPOINT ["/app/much-to-do"]
