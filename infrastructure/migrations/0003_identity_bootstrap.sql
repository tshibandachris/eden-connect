-- Eden Connect — migration 0003 : identité OIDC et bootstrap du premier tenant (Lot 1)
-- Les fonctions SECURITY DEFINER sont détenues par eden_identity, rôle NOLOGIN/NOBYPASSRLS.
-- Aucune identité ni aucun tenant ne peut être créé par INSERT direct depuis eden_app.

BEGIN;

DO $roles$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'eden_identity') THEN
    CREATE ROLE eden_identity NOLOGIN NOBYPASSRLS;
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_roles
    WHERE rolname = 'eden_identity' AND (rolcanlogin OR rolbypassrls)
  ) THEN
    RAISE EXCEPTION 'Le rôle eden_identity doit être NOLOGIN et NOBYPASSRLS';
  END IF;
END
$roles$;

GRANT USAGE ON SCHEMA app, public TO eden_identity;
GRANT SELECT, INSERT, UPDATE ON public.users TO eden_identity;
GRANT SELECT, INSERT ON public.tenants TO eden_identity;
GRANT SELECT ON public.roles TO eden_identity;
GRANT SELECT, INSERT ON public.memberships TO eden_identity;
GRANT INSERT ON public.audit_logs TO eden_identity;

-- L'identité globale n'est accessible au rôle technique que pour le sujet OIDC
-- défini dans la transaction par la fonction d'authentification.
CREATE POLICY users_identity_self ON public.users
  FOR ALL TO eden_identity
  USING (auth_subject = nullif(current_setting('app.identity_subject', true), ''))
  WITH CHECK (auth_subject = nullif(current_setting('app.identity_subject', true), ''));

-- Le rôle d'identité ne peut lire que les rôles système nécessaires au bootstrap.
CREATE POLICY roles_identity_system_read ON public.roles
  FOR SELECT TO eden_identity
  USING (tenant_id IS NULL AND is_system);

-- Création initiale du tenant réservée à la fonction SECURITY DEFINER.
CREATE POLICY tenants_identity_bootstrap ON public.tenants
  FOR INSERT TO eden_identity
  WITH CHECK (nullif(current_setting('app.user_id', true), '') IS NOT NULL);

-- Le rôle technique ne peut lire que les adhésions de l'utilisateur synchronisé.
CREATE POLICY memberships_identity_self_read ON public.memberships
  FOR SELECT TO eden_identity
  USING (user_id = app.current_user_id());

CREATE POLICY tenants_identity_member_read ON public.tenants
  FOR SELECT TO eden_identity
  USING (EXISTS (
    SELECT 1 FROM public.memberships m
    WHERE m.tenant_id = tenants.id AND m.user_id = app.current_user_id()
      AND m.status = 'active'
  ));

-- Le rôle technique ne peut créer que l'adhésion active de l'utilisateur courant
-- avec le rôle système company_admin. La fonction vérifie aussi ces invariants.
CREATE POLICY memberships_identity_bootstrap ON public.memberships
  FOR INSERT TO eden_identity
  WITH CHECK (
    user_id = app.current_user_id()
    AND status = 'active'
    AND EXISTS (
      SELECT 1 FROM public.roles r
      WHERE r.id = role_id AND r.tenant_id IS NULL
        AND r.is_system AND r.code = 'company_admin'
    )
  );

CREATE POLICY audit_identity_tenant_created ON public.audit_logs
  FOR INSERT TO eden_identity
  WITH CHECK (
    actor_user_id = app.current_user_id()
    AND action = 'tenant.created'
  );

GRANT eden_identity TO CURRENT_USER;
GRANT CREATE ON SCHEMA app TO eden_identity;

CREATE OR REPLACE FUNCTION app.ensure_identity(
  p_auth_subject text,
  p_email public.citext,
  p_full_name text,
  p_email_verified boolean
)
RETURNS TABLE (user_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $ensure_identity$
DECLARE
  v_user_id uuid;
BEGIN
  IF p_auth_subject IS NULL OR length(btrim(p_auth_subject)) = 0 THEN
    RAISE EXCEPTION 'Sujet OIDC manquant' USING ERRCODE = '22023';
  END IF;
  IF p_email IS NULL OR length(btrim(p_email::text)) = 0 THEN
    RAISE EXCEPTION 'Adresse e-mail manquante' USING ERRCODE = '22023';
  END IF;
  IF p_email_verified IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Une adresse e-mail vérifiée est requise' USING ERRCODE = '42501';
  END IF;

  PERFORM set_config('app.identity_subject', p_auth_subject, true);

  INSERT INTO public.users AS existing (auth_subject, email, full_name)
  VALUES (p_auth_subject, p_email, nullif(btrim(p_full_name), ''))
  ON CONFLICT (auth_subject) DO UPDATE
    SET email = EXCLUDED.email,
        full_name = COALESCE(EXCLUDED.full_name, existing.full_name)
  RETURNING id INTO v_user_id;

  PERFORM set_config('app.user_id', v_user_id::text, true);
  RETURN QUERY SELECT v_user_id;
END
$ensure_identity$;

ALTER FUNCTION app.ensure_identity(text, public.citext, text, boolean) OWNER TO eden_identity;

CREATE OR REPLACE FUNCTION app.create_tenant_for_current_user(
  p_name text,
  p_slug public.citext,
  p_default_currency char(3) DEFAULT 'USD'
)
RETURNS TABLE (tenant_id uuid, membership_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $create_tenant$
DECLARE
  v_user_id uuid;
  v_subject text;
  v_tenant_id uuid;
  v_membership_id uuid;
  v_owner_role_id uuid;
BEGIN
  v_user_id := nullif(current_setting('app.user_id', true), '')::uuid;
  v_subject := nullif(current_setting('app.identity_subject', true), '');
  IF v_user_id IS NULL OR v_subject IS NULL THEN
    RAISE EXCEPTION 'Identité authentifiée requise' USING ERRCODE = '42501';
  END IF;
  IF p_name IS NULL OR length(btrim(p_name)) NOT BETWEEN 2 AND 120 THEN
    RAISE EXCEPTION 'Nom d’entreprise invalide' USING ERRCODE = '22023';
  END IF;
  IF p_slug IS NULL OR p_slug::text !~ '^[a-z0-9]([a-z0-9-]{1,46}[a-z0-9])?$' THEN
    RAISE EXCEPTION 'Slug invalide' USING ERRCODE = '22023';
  END IF;
  IF p_default_currency NOT IN ('USD', 'CDF') THEN
    RAISE EXCEPTION 'Devise non prise en charge' USING ERRCODE = '22023';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.users u
    WHERE u.id = v_user_id AND u.auth_subject = v_subject
  ) THEN
    RAISE EXCEPTION 'Identité non synchronisée' USING ERRCODE = '42501';
  END IF;

  SELECT r.id INTO v_owner_role_id
  FROM public.roles r
  WHERE r.tenant_id IS NULL AND r.is_system AND r.code = 'company_admin';

  IF v_owner_role_id IS NULL THEN
    RAISE EXCEPTION 'Rôle système company_admin absent';
  END IF;

  -- IDs générés dans la fonction : INSERT ... RETURNING exigerait une policy SELECT
  -- supplémentaire sur les tables d'identité, inutile au rôle technique.
  v_tenant_id := gen_random_uuid();
  v_membership_id := gen_random_uuid();

  INSERT INTO public.tenants (id, name, slug, default_currency)
  VALUES (v_tenant_id, btrim(p_name), p_slug, p_default_currency);

  INSERT INTO public.memberships (id, tenant_id, user_id, role_id, status)
  VALUES (v_membership_id, v_tenant_id, v_user_id, v_owner_role_id, 'active');

  INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id)
  VALUES (v_tenant_id, v_user_id, 'tenant.created', 'tenant', v_tenant_id::text);

  -- Le contexte reste local à la transaction ; aucune valeur fournie par le client
  -- n'est utilisée sans appartenance créée et validée ici.
  PERFORM set_config('app.tenant_id', v_tenant_id::text, true);

  RETURN QUERY SELECT v_tenant_id, v_membership_id;
END
$create_tenant$;

ALTER FUNCTION app.create_tenant_for_current_user(text, public.citext, char(3)) OWNER TO eden_identity;


-- Sélection du tenant courant : appartenance active et tenant actif obligatoires.
CREATE OR REPLACE FUNCTION app.set_tenant_context(p_tenant_id uuid)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $set_tenant_context$
DECLARE
  v_user_id uuid;
  v_tenant_id uuid;
BEGIN
  v_user_id := nullif(current_setting('app.user_id', true), '')::uuid;
  IF v_user_id IS NULL OR p_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Identité et tenant requis' USING ERRCODE = '42501';
  END IF;

  SELECT t.id INTO v_tenant_id
  FROM public.tenants t
  JOIN public.memberships m ON m.tenant_id = t.id
  WHERE t.id = p_tenant_id
    AND m.user_id = v_user_id
    AND m.status = 'active'
    AND t.status = 'active';

  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Tenant inconnu, suspendu ou sans adhésion active'
      USING ERRCODE = '42501';
  END IF;

  PERFORM set_config('app.tenant_id', v_tenant_id::text, true);
  RETURN v_tenant_id;
END
$set_tenant_context$;

ALTER FUNCTION app.set_tenant_context(uuid) OWNER TO eden_identity;

REVOKE CREATE ON SCHEMA app FROM eden_identity;
REVOKE eden_identity FROM CURRENT_USER;

REVOKE ALL ON FUNCTION app.ensure_identity(text, public.citext, text, boolean) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.create_tenant_for_current_user(text, public.citext, char(3)) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.set_tenant_context(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.ensure_identity(text, public.citext, text, boolean) TO eden_app;
GRANT EXECUTE ON FUNCTION app.create_tenant_for_current_user(text, public.citext, char(3)) TO eden_app;
GRANT EXECUTE ON FUNCTION app.set_tenant_context(uuid) TO eden_app;

INSERT INTO public.schema_migrations (version)
VALUES ('0003_identity_bootstrap')
ON CONFLICT (version) DO NOTHING;

COMMIT;
