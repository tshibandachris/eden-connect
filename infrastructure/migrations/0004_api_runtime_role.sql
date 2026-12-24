-- Eden Connect — migration 0004 : rôle de connexion de l'API NestJS
-- Le mot de passe est provisionné hors migration (secret manager / DBA).
-- L'API doit exécuter SET LOCAL ROLE eden_app dans chaque transaction métier.

BEGIN;

DO $role$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'eden_api'
  ) THEN
    CREATE ROLE eden_api LOGIN NOINHERIT NOBYPASSRLS;
  ELSIF EXISTS (
    SELECT 1 FROM pg_catalog.pg_roles
    WHERE rolname = 'eden_api'
      AND (NOT rolcanlogin OR rolinherit OR rolsuper OR rolbypassrls)
  ) THEN
    RAISE EXCEPTION 'Le rôle eden_api doit être LOGIN, NOINHERIT, NOSUPERUSER et NOBYPASSRLS';
  END IF;
END
$role$;

GRANT eden_app TO eden_api;

INSERT INTO public.schema_migrations (version)
VALUES ('0004_api_runtime_role')
ON CONFLICT (version) DO NOTHING;

COMMIT;
