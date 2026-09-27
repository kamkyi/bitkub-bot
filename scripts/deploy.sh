#!/usr/bin/env bash
#
# Build and (re)start the whole stack, then verify it actually came up.
#
#   ./scripts/deploy.sh            # incremental build
#   ./scripts/deploy.sh --no-cache # clean rebuild
#
# This script never enables live trading. Trading mode is read from .env and
# only reported here; switching it is a deliberate, separate act.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

NO_CACHE=""
if [[ "${1:-}" == "--no-cache" ]]; then
  NO_CACHE="--no-cache"
fi

# ---------------------------------------------------------------- preflight
if [[ ! -f .env ]]; then
  echo "error: .env not found. Run: cp .env.example .env  — then edit it." >&2
  exit 1
fi

set -a; source .env; set +a

FATAL=0
if [[ -z "${POSTGRES_PASSWORD:-}" ]]; then
  echo "FATAL: POSTGRES_PASSWORD is empty in .env" >&2
  FATAL=1
fi
if [[ -z "${JWT_SECRET:-}" || "${JWT_SECRET}" == CHANGE_ME* ]]; then
  echo "FATAL: JWT_SECRET is unset or still the placeholder." >&2
  echo "       Generate one with: openssl rand -hex 32" >&2
  FATAL=1
fi
(( FATAL )) && exit 1

# A backup before every deploy, once there is something to back up.
if docker compose ps --status running --services 2>/dev/null | grep -qx postgres; then
  echo "==> Backing up the database before deploying"
  "$ROOT/scripts/backup-db.sh" >/dev/null || {
    echo "error: pre-deploy backup failed. Refusing to deploy." >&2
    exit 1
  }
fi

echo "==> Validating the compose file"
docker compose config >/dev/null

echo "==> Building images ${NO_CACHE}"
docker compose build ${NO_CACHE}

echo "==> Starting services"
docker compose up -d

echo "==> Waiting for health checks"
DEADLINE=$(( SECONDS + 180 ))
while (( SECONDS < DEADLINE )); do
  UNHEALTHY="$(docker compose ps --format '{{.Service}} {{.Health}}' \
              | awk '$2 != "healthy" && $2 != "" {print $1}')"
  [[ -z "$UNHEALTHY" ]] && break
  sleep 5
done

docker compose ps

if [[ -n "${UNHEALTHY:-}" ]]; then
  echo
  echo "WARNING: these services are not healthy: $UNHEALTHY" >&2
  echo "Inspect with: docker compose logs --tail 100 $UNHEALTHY" >&2
  exit 1
fi

# ---------------------------------------------------------------- verify
BACKEND_PORT="${BACKEND_PORT:-8000}"
FRONTEND_PORT="${FRONTEND_PORT:-3000}"

echo "==> Checking the API"
curl -fsS "http://127.0.0.1:${BACKEND_PORT}/api/health" | head -c 400
echo

echo "==> Checking the dashboard"
curl -fsS -o /dev/null -w 'HTTP %{http_code}\n' "http://127.0.0.1:${FRONTEND_PORT}/"

cat <<SUMMARY

------------------------------------------------------------------
Deployed.

  Dashboard : http://localhost:${FRONTEND_PORT}
  API       : http://127.0.0.1:${BACKEND_PORT}/api  (loopback only)

  TRADING_MODE          = ${TRADING_MODE:-paper}
  LIVE_TRADING_ENABLED  = ${LIVE_TRADING_ENABLED:-false}

The bot does not start trading on its own. Sign in, review the System
page, then start it deliberately.
------------------------------------------------------------------
SUMMARY
