#!/usr/bin/env bash
#
# Restore the PostgreSQL database from a dump made by backup-db.sh.
#
#   ./scripts/restore-db.sh backups/bitkub-bot-20260830-120000.sql.gz
#
# THIS IS DESTRUCTIVE. It overwrites the current database: every position,
# order, trade, setting and audit-log entry is replaced by the dump's contents.
#
# The backend is stopped first, on purpose. Restoring underneath a running bot
# would leave the engine holding in-memory state that no longer matches the
# database — exactly the kind of inconsistency that must never be allowed to
# result in a trade.
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DUMP="${1:-}"
if [[ -z "$DUMP" ]]; then
  echo "usage: $0 <dump.sql.gz>" >&2
  exit 1
fi
if [[ ! -f "$DUMP" ]]; then
  echo "error: '$DUMP' does not exist." >&2
  exit 1
fi
if [[ ! -f .env ]]; then
  echo "error: .env not found." >&2
  exit 1
fi

set -a; source .env; set +a
DB_USER="${POSTGRES_USER:-bitkub_bot}"
DB_NAME="${POSTGRES_DB:-bitkub_bot}"

cat <<WARNING

  ############################################################
  #  DESTRUCTIVE OPERATION                                   #
  ############################################################

  Restoring : $DUMP
  Into      : database '$DB_NAME' (user '$DB_USER')

  The CURRENT contents of that database will be DESTROYED and
  replaced. This cannot be undone.

  The backend will be stopped for the duration of the restore.

WARNING

read -r -p "Type RESTORE to continue: " CONFIRM
if [[ "$CONFIRM" != "RESTORE" ]]; then
  echo "Aborted. Nothing was changed."
  exit 1
fi

echo "==> Taking a safety dump of the current database first"
"$ROOT/scripts/backup-db.sh" "$ROOT/backups/pre-restore" || {
  echo "error: the pre-restore safety backup failed. Refusing to continue." >&2
  exit 1
}

echo "==> Stopping the backend"
docker compose stop backend

echo "==> Ensuring postgres is up"
docker compose up -d postgres
until docker compose exec -T postgres pg_isready -U "$DB_USER" -d "$DB_NAME" >/dev/null 2>&1; do
  sleep 1
done

echo "==> Restoring"
gunzip -c "$DUMP" | docker compose exec -T postgres psql --username "$DB_USER" --dbname "$DB_NAME" -v ON_ERROR_STOP=1

echo "==> Starting the backend (it will run 'alembic upgrade head' on boot)"
docker compose up -d backend

cat <<'NEXT'

Restore complete.

Before letting the bot trade again:
  1. Open the dashboard and check the System page.
  2. Run "Reconcile with exchange" — the restored database may disagree with
     the exchange about open orders and positions.
  3. Check the Positions page: confirm every open position has a stop.
  4. Only then start the bot.

The bot does NOT resume trading automatically after a restore.
NEXT
