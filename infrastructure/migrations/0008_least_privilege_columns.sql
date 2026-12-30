-- Eden Connect — migration 0008 : moindre privilège sur les colonnes sensibles (audit PR #3)
-- 1) eden_app / eden_worker ne peuvent plus modifier users.is_platform_admin, users.email,
--    users.auth_subject, tenants.status ni tenants.slug : ces changements passent par des
--    fonctions SECURITY DEFINER dédiées (identité) ou par l'administration de la plateforme.
-- 2) Fonction de lecture des permissions effectives d'un membre, utilisée par l'API pour
--    interdire d'agir sur un membre plus privilégié que l'acteur.

BEGIN;

REVOKE UPDATE ON public.users FROM eden_app, eden_worker;
GRANT UPDATE (full_name) ON public.users TO eden_app;

REVOKE UPDATE ON public.tenants FROM eden_app, eden_worker;
GRANT UPDATE (name, default_currency) ON public.tenants TO eden_app;

-- Permission effective d'un membre actif du tenant courant :
-- (permission du rôle OU surcharge « grant ») ET aucune surcharge « deny ».
-- SECURITY INVOKER : la RLS de l'appelant s'applique ; hors contexte tenant, le résultat est faux.
CREATE OR REPLACE FUNCTION app.membership_has_permission(p_membership_id uuid, p_code text)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path = pg_catalog, public, pg_temp
AS $has_permission$
  SELECT (
    EXISTS (
      SELECT 1
      FROM public.memberships m
      JOIN public.role_permissions rp ON rp.role_id = m.role_id
      WHERE m.id = p_membership_id
        AND m.tenant_id = app.current_tenant_id()
        AND m.status = 'active'
        AND rp.permission_code = p_code
    )
    OR EXISTS (
      SELECT 1
      FROM public.memberships m
      JOIN public.membership_permission_overrides o
        ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
      WHERE m.id = p_membership_id
        AND m.tenant_id = app.current_tenant_id()
        AND m.status = 'active'
        AND o.permission_code = p_code AND o.effect = 'grant'
    )
  ) AND NOT EXISTS (
    SELECT 1
    FROM public.memberships m
    JOIN public.membership_permission_overrides o
      ON o.tenant_id = m.tenant_id AND o.membership_id = m.id
    WHERE m.id = p_membership_id
      AND m.tenant_id = app.current_tenant_id()
      AND m.status = 'active'
      AND o.permission_code = p_code AND o.effect = 'deny'
  )
$has_permission$;

REVOKE ALL ON FUNCTION app.membership_has_permission(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.membership_has_permission(uuid, text) TO eden_app, eden_worker;

INSERT INTO public.schema_migrations (version)
VALUES ('0008_least_privilege_columns')
ON CONFLICT (version) DO NOTHING;

COMMIT;
