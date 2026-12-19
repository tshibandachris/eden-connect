#!/usr/bin/env bash
# Applique les migrations SQL non encore enregistrées, dans l'ordre.
set -euo pipefail
: "${DATABASE_URL:?DATABASE_URL requis (rôle propriétaire)}"
DIR="$(cd "$(dirname "$0")/../infrastructure/migrations" && pwd)"
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -qAt -c "CREATE TABLE IF NOT EXISTS schema_migrations (version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now())"
for f in "$DIR"/*.sql; do
  v="$(basename "$f" .sql)"
  if [ "$(psql "$DATABASE_URL" -qAt -c "SELECT 1 FROM schema_migrations WHERE version='$v'")" = "1" ]; then
    echo "skip $v"; continue
  fi
  echo "apply $v"
  psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -f "$f"
done
