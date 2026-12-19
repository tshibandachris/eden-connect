-- Eden Connect — migration 0006 : invitations et acceptation sécurisée des membres
-- Les jetons en clair ne sont jamais persistés. L'API ne stocke que SHA-256(token).

BEGIN;

-- Nécessaire pour transférer la fonction SECURITY DEFINER à son rôle dédié.
GRANT eden_identity TO CURRENT_USER;

CREATE TABLE public.tenant_invitations (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  email public.citext NOT NULL,
  role_id uuid NOT NULL REFERENCES public.roles(id),
  token_hash bytea NOT NULL UNIQUE CHECK (octet_length(token_hash) = 32),
  invited_by_membership_id uuid NOT NULL,
  expires_at timestamptz NOT NULL,
  accepted_at timestamptz,
  revoked_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, invited_by_membership_id)
    REFERENCES public.memberships(tenant_id, id),
  CHECK (expires_at > created_at),
  CHECK (accepted_at IS NULL OR revoked_at IS NULL)
);

CREATE INDEX tenant_invitations_tenant_created_idx
  ON public.tenant_invitations (tenant_id, created_at DESC);
CREATE INDEX tenant_invitations_pending_email_idx
  ON public.tenant_invitations (email, expires_at)
  WHERE accepted_at IS NULL AND revoked_at IS NULL;

-- Une seule invitation en attente par tenant/adresse. Les anciennes invitations
-- expirées restent historisées ; l'API les révoque avant d'en créer une nouvelle.
CREATE UNIQUE INDEX tenant_invitations_pending_unique
  ON public.tenant_invitations (tenant_id, email)
  WHERE accepted_at IS NULL AND revoked_at IS NULL;

ALTER TABLE public.tenant_invitations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.tenant_invitations FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_invitations_isolation
  ON public.tenant_invitations FOR ALL TO eden_app
  USING (tenant_id = app.current_tenant_id())
  WITH CHECK (tenant_id = app.current_tenant_id());
GRANT SELECT, INSERT, UPDATE ON public.tenant_invitations TO eden_app;

-- Le rôle d'identité ne voit que les invitations adressées à l'utilisateur
-- authentifié. Il ne reçoit aucun droit d'accès global à cette table.
GRANT SELECT, INSERT, UPDATE ON public.tenant_invitations TO eden_identity;
CREATE POLICY tenant_invitations_identity_recipient
  ON public.tenant_invitations FOR SELECT TO eden_identity
  USING (email = (SELECT u.email FROM public.users u WHERE u.id = app.current_user_id()));
CREATE POLICY tenant_invitations_identity_accept
  ON public.tenant_invitations FOR UPDATE TO eden_identity
  USING (email = (SELECT u.email FROM public.users u WHERE u.id = app.current_user_id()))
  WITH CHECK (email = (SELECT u.email FROM public.users u WHERE u.id = app.current_user_id()));

-- Autoriser l'identité à résoudre le tenant et le rôle uniquement à travers
-- une invitation destinée à son adresse, dans le cadre de l'acceptation.
CREATE POLICY tenants_identity_invitation_read ON public.tenants
  FOR SELECT TO eden_identity
  USING (
    status = 'active' AND EXISTS (
      SELECT 1 FROM public.tenant_invitations i
      WHERE i.tenant_id = tenants.id
        AND i.email = (SELECT u.email FROM public.users u WHERE u.id = app.current_user_id())
        AND i.accepted_at IS NULL AND i.revoked_at IS NULL
        AND i.expires_at > now()
    )
  );

CREATE POLICY roles_identity_invitation_read ON public.roles
  FOR SELECT TO eden_identity
  USING (
    tenant_id IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.tenant_invitations i
      WHERE i.role_id = roles.id
        AND i.email = (SELECT u.email FROM public.users u WHERE u.id = app.current_user_id())
        AND i.accepted_at = transaction_timestamp()
    )
  );

-- L'insertion de membership par eden_identity est possible uniquement après
-- l'acceptation transactionnelle d'une invitation correspondant à l'e-mail.
CREATE POLICY memberships_identity_invitation_accept ON public.memberships
  FOR INSERT TO eden_identity
  WITH CHECK (
    user_id = app.current_user_id()
    AND status = 'active'
    AND EXISTS (
      SELECT 1 FROM public.tenant_invitations i
      WHERE i.tenant_id = memberships.tenant_id
        AND i.role_id = memberships.role_id
        AND i.email = (SELECT u.email FROM public.users u WHERE u.id = app.current_user_id())
        AND i.accepted_at = transaction_timestamp()
    )
  );

CREATE POLICY audit_identity_invitation_accepted ON public.audit_logs
  FOR INSERT TO eden_identity
  WITH CHECK (
    actor_user_id = app.current_user_id()
    AND action = 'membership.invitation.accepted'
    AND tenant_id = app.current_tenant_id()
  );

GRANT CREATE ON SCHEMA app TO eden_identity;

CREATE OR REPLACE FUNCTION app.accept_tenant_invitation(p_token_hash bytea)
RETURNS TABLE (tenant_id uuid, membership_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $accept_invitation$
DECLARE
  v_user_id uuid;
  v_email public.citext;
  v_tenant_id uuid;
  v_role_id uuid;
  v_invitation_id uuid;
  v_membership_id uuid;
BEGIN
  v_user_id := nullif(current_setting('app.user_id', true), '')::uuid;
  IF v_user_id IS NULL OR p_token_hash IS NULL OR octet_length(p_token_hash) <> 32 THEN
    RAISE EXCEPTION 'Identité ou jeton invalide' USING ERRCODE = '22023';
  END IF;

  SELECT u.email INTO v_email
  FROM public.users u
  WHERE u.id = v_user_id;
  IF v_email IS NULL THEN
    RAISE EXCEPTION 'Identité authentifiée introuvable' USING ERRCODE = '42501';
  END IF;

  -- FOR UPDATE rend l'acceptation atomique : deux requêtes concurrentes ne
  -- peuvent pas consommer le même jeton.
  SELECT i.id, i.tenant_id, i.role_id
    INTO v_invitation_id, v_tenant_id, v_role_id
  FROM public.tenant_invitations i
  JOIN public.tenants t ON t.id = i.tenant_id
  WHERE i.token_hash = p_token_hash
    AND i.email = v_email
    AND i.accepted_at IS NULL
    AND i.revoked_at IS NULL
    AND i.expires_at > now()
    AND t.status = 'active'
  FOR UPDATE OF i;

  IF v_invitation_id IS NULL THEN
    RAISE EXCEPTION 'Invitation invalide, expirée, révoquée ou non destinée à cette adresse'
      USING ERRCODE = '42501';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.memberships m
    WHERE m.tenant_id = v_tenant_id AND m.user_id = v_user_id
  ) THEN
    RAISE EXCEPTION 'Un accès existe déjà pour cet utilisateur'
      USING ERRCODE = '23505';
  END IF;

  UPDATE public.tenant_invitations
  SET accepted_at = transaction_timestamp()
  WHERE id = v_invitation_id;

  v_membership_id := gen_random_uuid();
  INSERT INTO public.memberships (id, tenant_id, user_id, role_id, status)
  VALUES (v_membership_id, v_tenant_id, v_user_id, v_role_id, 'active');

  PERFORM set_config('app.tenant_id', v_tenant_id::text, true);
  PERFORM app.set_tenant_context(v_tenant_id);

  INSERT INTO public.audit_logs (tenant_id, actor_user_id, action, target_type, target_id)
  VALUES (v_tenant_id, v_user_id, 'membership.invitation.accepted',
          'membership', v_membership_id::text);

  RETURN QUERY SELECT v_tenant_id, v_membership_id;
END
$accept_invitation$;

ALTER FUNCTION app.accept_tenant_invitation(bytea) OWNER TO eden_identity;
REVOKE CREATE ON SCHEMA app FROM eden_identity;
REVOKE eden_identity FROM CURRENT_USER;
REVOKE ALL ON FUNCTION app.accept_tenant_invitation(bytea) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.accept_tenant_invitation(bytea) TO eden_app;

INSERT INTO public.schema_migrations (version)
VALUES ('0006_member_invitations')
ON CONFLICT (version) DO NOTHING;

COMMIT;
