-- Eden Connect — migration 0005 : liste des tenants de l'utilisateur authentifié
-- Fonction SECURITY DEFINER limitée aux memberships de l'identité synchronisée.

BEGIN;

GRANT eden_identity TO CURRENT_USER;
GRANT CREATE ON SCHEMA app TO eden_identity;

CREATE OR REPLACE FUNCTION app.list_my_tenants()
RETURNS TABLE (
  tenant_id uuid,
  name text,
  slug public.citext,
  tenant_status public.tenant_status,
  default_currency char(3),
  membership_id uuid,
  membership_status text,
  role_id uuid
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $list_my_tenants$
DECLARE
  v_user_id uuid;
BEGIN
  v_user_id := nullif(current_setting('app.user_id', true), '')::uuid;
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Identité authentifiée requise' USING ERRCODE = '42501';
  END IF;

  RETURN QUERY
  SELECT t.id, t.name, t.slug, t.status, t.default_currency,
         m.id, m.status, m.role_id
  FROM public.memberships m
  JOIN public.tenants t ON t.id = m.tenant_id
  WHERE m.user_id = v_user_id
    AND m.status = 'active'
    AND t.status = 'active'
  ORDER BY t.name, t.id;
END
$list_my_tenants$;

ALTER FUNCTION app.list_my_tenants() OWNER TO eden_identity;
REVOKE CREATE ON SCHEMA app FROM eden_identity;
REVOKE eden_identity FROM CURRENT_USER;
REVOKE ALL ON FUNCTION app.list_my_tenants() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.list_my_tenants() TO eden_app;

INSERT INTO public.schema_migrations (version)
VALUES ('0005_list_my_tenants')
ON CONFLICT (version) DO NOTHING;

COMMIT;
