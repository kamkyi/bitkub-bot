#!/usr/bin/env bash
#
# Back up the PostgreSQL database to a compressed dump.
#
#   ./scripts/backup-db.sh [output-directory]
#
# What the dump DOES contain: trading history, positions, orders, signals,
# settings versions, audit logs, and the operator password *hashes* (scrypt).
#
# What it does NOT contain: Bitkub API keys or secrets, and the JWT secret.
# Those live only in .env and are never written to the database, so a database
# backup can never leak an exchange credential. Protect .env separately —
# and do not put it in the same place as these dumps.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

OUT_DIR="${1:-$ROOT/backups}"
STAMP="$(date +%Y%m%d-%H%M%S)"
FILE="$OUT_DIR/bitkub-bot-$STAMP.sql.gz"

if [[ ! -f .env ]]; then
  echo "error: .env not found. Copy .env.example to .env first." >&2
  exit 1
fi

# Read only the two values needed. Nothing is echoed.
set -a; source .env; set +a
DB_USER="${POSTGRES_USER:-bitkub_bot}"
DB_NAME="${POSTGRES_DB:-bitkub_bot}"

if ! docker compose ps --status running --services | grep -qx postgres; then
  echo "error: the postgres service is not running. Start it with 'docker compose up -d postgres'." >&2
  exit 1
fi

mkdir -p "$OUT_DIR"

echo "Dumping database '$DB_NAME' ..."
# --clean --if-exists makes the dump safely restorable over an existing schema.
docker compose exec -T postgres \
  pg_dump --username "$DB_USER" --dbname "$DB_NAME" --clean --if-exists --no-owner \
  | gzip -9 > "$FILE"

# A dump of a trading database is sensitive. Owner-only.
chmod 600 "$FILE"

SIZE="$(du -h "$FILE" | cut -f1)"
echo "Wrote $FILE ($SIZE)"

# Prune old dumps, keeping the most recent 30.
KEEP=30
COUNT="$(find "$OUT_DIR" -maxdepth 1 -name 'bitkub-bot-*.sql.gz' | wc -l | tr -d ' ')"
if (( COUNT > KEEP )); then
  find "$OUT_DIR" -maxdepth 1 -name 'bitkub-bot-*.sql.gz' -print0 \
    | xargs -0 ls -t \
    | tail -n +$((KEEP + 1)) \
    | while read -r old; do
        echo "Pruning $old"
        rm -f "$old"
      done
fi

echo "Done. Verify a restore periodically — an untested backup is not a backup."
