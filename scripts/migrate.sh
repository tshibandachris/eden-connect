#!/usr/bin/env bash
# Applique les migrations dans une session PostgreSQL unique et sérialisée.
set -euo pipefail
: "${DATABASE_URL:?DATABASE_URL requis (rôle propriétaire)}"
DIR="$(cd "$(dirname "$0")/../infrastructure/migrations" && pwd)"
shopt -s nullglob
migrations=("$DIR"/*.sql)
(("${#migrations[@]}" > 0)) || { echo "Aucune migration SQL trouvée" >&2; exit 1; }

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

cat > "$tmp" <<'SQL'
\set ON_ERROR_STOP on
-- Verrou de session conservé pendant toute l'application des migrations.
SELECT pg_advisory_lock(1162104142, 1);
SET search_path = pg_catalog, public;
CREATE TABLE IF NOT EXISTS public.schema_migrations (
  version text PRIMARY KEY,
  applied_at timestamptz NOT NULL DEFAULT now()
);
SQL

declare -A seen_prefixes=()
for f in "${migrations[@]}"; do
  name="$(basename "$f")"
  if [[ ! "$name" =~ ^([0-9]{4})_[a-z0-9_]+\.sql$ ]]; then
    echo "Nom de migration invalide : $name" >&2
    exit 1
  fi
  prefix="${BASH_REMATCH[1]}"
  if [[ -n "${seen_prefixes[$prefix]+x}" ]]; then
    echo "Préfixe de migration dupliqué : $prefix" >&2
    exit 1
  fi
  seen_prefixes[$prefix]=1
  version="${name%.sql}"
  printf "\\set migration_version '%s'\n" "$version" >> "$tmp"
  printf "\\set migration_file '%s'\n" "$f" >> "$tmp"
  cat >> "$tmp" <<'SQL'
SELECT EXISTS (
  SELECT 1 FROM public.schema_migrations WHERE version = :'migration_version'
) AS already_applied \gset
\if :already_applied
  \echo skip :migration_version
\else
  \echo apply :migration_version
  \i :migration_file
\endif
SQL
done

cat >> "$tmp" <<'SQL'
SELECT pg_advisory_unlock(1162104142, 1);
SQL

psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q -f "$tmp"
