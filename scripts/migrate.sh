#!/usr/bin/env bash
set -euo pipefail
: "${DATABASE_URL:?DATABASE_URL requis (rôle propriétaire des migrations)}"
DIR="$(cd "$(dirname "$0")/../infrastructure/migrations" && pwd)"
shopt -s nullglob
migrations=("$DIR"/*.sql)
if (("${#migrations[@]}" == 0)); then echo "Aucune migration SQL trouvée" >&2; exit 1; fi
previous=""
for f in "${migrations[@]}"; do
  name="$(basename "$f")"
  if [[ ! "$name" =~ ^[0-9]{4}_[a-z0-9_]+\.sql$ ]]; then echo "Nom de migration invalide : $name" >&2; exit 1; fi
  prefix="${name:0:4}"
  if [[ "$prefix" == "$previous" ]]; then echo "Préfixe de migration dupliqué : $prefix" >&2; exit 1; fi
  previous="$prefix"
done
{
  echo "SELECT pg_advisory_lock(20261219, 1);"
  echo "CREATE TABLE IF NOT EXISTS public.schema_migrations (version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT now());"
  for f in "${migrations[@]}"; do
    version="$(basename "$f" .sql)"
    printf "SELECT EXISTS (SELECT 1 FROM public.schema_migrations WHERE version = '%s') AS migration_applied \\gset\n" "$version"
    printf '\\if :migration_applied\n'
    printf '\\echo skip %s\n' "$version"
    printf '\\else\n'
    printf '\\echo apply %s\n' "$version"
    printf "\\i '%s'\n" "$f"
    printf '\\endif\n'
  done
  echo "SELECT pg_advisory_unlock(20261219, 1);"
} | psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q
