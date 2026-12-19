\set ON_ERROR_STOP on
-- Tests de sécurité invitations/membres Lot 1.
-- Exécutés comme eden_app avec les politiques RLS réellement actives.
BEGIN;
SET LOCAL ROLE eden_app;

DO $test$
DECLARE
  v_owner_id uuid;
  v_tenant_id uuid;
  v_owner_membership_id uuid;
  v_invited_user_id uuid;
  v_membership_id uuid;
  v_role_id uuid;
  v_custom_role_id uuid;
  v_custom_user_id uuid;
  v_custom_membership_id uuid;
  v_count integer;
BEGIN
  SELECT user_id INTO v_owner_id
  FROM app.ensure_identity(
    'member-invite-owner-subject',
    'invite-owner@example.invalid',
    'Invitation Owner',
    true
  );

  SELECT tenant_id, membership_id
    INTO v_tenant_id, v_owner_membership_id
  FROM app.create_tenant_for_current_user(
    'Invitation Security Tenant',
    'invitation-security-tenant',
    'USD'
  );

  SELECT id INTO v_role_id
  FROM public.roles
  WHERE tenant_id IS NULL AND is_system AND code = 'sales_agent';

  IF v_role_id IS NULL THEN
    RAISE EXCEPTION 'INV-01 : rôle système sales_agent absent';
  END IF;

  INSERT INTO public.roles (tenant_id, code, name, is_system)
  VALUES (v_tenant_id, 'invited_custom', 'Rôle invité personnalisé', false)
  RETURNING id INTO v_custom_role_id;

  -- L'isolation des invitations échoue fermée sans contexte ou avec un tenant étranger.
  PERFORM set_config('app.tenant_id', 'ffffffff-ffff-ffff-ffff-ffffffffffff', true);
  SELECT count(*) INTO v_count FROM public.tenant_invitations;
  IF v_count <> 0 THEN RAISE EXCEPTION 'INV-09 : fuite de la table invitations entre tenants'; END IF;
  BEGIN
    INSERT INTO public.tenant_invitations
      (tenant_id, email, role_id, token_hash, invited_by_membership_id, expires_at)
    VALUES
      ('ffffffff-ffff-ffff-ffff-ffffffffffff', 'forged@example.invalid', v_role_id,
       decode(repeat('99', 32), 'hex'), v_owner_membership_id, now() + interval '7 days');
    RAISE EXCEPTION 'INV-09 : écriture inter-tenant acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
  PERFORM set_config('app.tenant_id', v_tenant_id::text, true);

  -- Invitation destinée au second utilisateur. Seule l'empreinte du jeton est stockée.
  INSERT INTO public.tenant_invitations
    (tenant_id, email, role_id, token_hash, invited_by_membership_id, expires_at)
  VALUES
    (v_tenant_id, 'invitee@example.invalid', v_role_id,
     decode(repeat('11', 32), 'hex'), v_owner_membership_id, now() + interval '7 days');

  SELECT user_id INTO v_invited_user_id
  FROM app.ensure_identity(
    'member-invite-invitee-subject',
    'invitee@example.invalid',
    'Invitation Invitee',
    true
  );

  SELECT tenant_id, membership_id
    INTO v_tenant_id, v_membership_id
  FROM app.accept_tenant_invitation(decode(repeat('11', 32), 'hex'));

  IF v_membership_id IS NULL OR v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'INV-02 : acceptation ne retourne pas de membership';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.memberships
  WHERE id = v_membership_id AND tenant_id = v_tenant_id
    AND user_id = v_invited_user_id AND role_id = v_role_id AND status = 'active';
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'INV-03 : membership actif/role incorrect après acceptation';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.tenant_invitations
  WHERE token_hash = decode(repeat('11', 32), 'hex') AND accepted_at IS NOT NULL;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'INV-04 : invitation non marquée comme acceptée';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.audit_logs
  WHERE tenant_id = v_tenant_id AND actor_user_id = v_invited_user_id
    AND action = 'membership.invitation.accepted'
    AND target_id = v_membership_id::text;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'INV-05 : acceptation non auditée';
  END IF;

  -- Un jeton consommé ne peut pas être rejoué.
  BEGIN
    PERFORM * FROM app.accept_tenant_invitation(decode(repeat('11', 32), 'hex'));
    RAISE EXCEPTION 'INV-06 : réutilisation du jeton acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  -- Une invitation pour une autre adresse ne peut pas être consommée.
  PERFORM * FROM app.ensure_identity(
    'member-invite-owner-subject',
    'invite-owner@example.invalid',
    'Invitation Owner',
    true
  );
  INSERT INTO public.tenant_invitations
    (tenant_id, email, role_id, token_hash, invited_by_membership_id, expires_at)
  VALUES
    (v_tenant_id, 'different@example.invalid', v_role_id,
     decode(repeat('22', 32), 'hex'), v_owner_membership_id, now() + interval '7 days');

  PERFORM * FROM app.ensure_identity(
    'member-invite-invitee-subject',
    'invitee@example.invalid',
    'Invitation Invitee',
    true
  );
  BEGIN
    PERFORM * FROM app.accept_tenant_invitation(decode(repeat('22', 32), 'hex'));
    RAISE EXCEPTION 'INV-07 : invitation d’une autre adresse acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  -- Une invitation révoquée ne peut pas être consommée.
  PERFORM * FROM app.ensure_identity(
    'member-invite-owner-subject',
    'invite-owner@example.invalid',
    'Invitation Owner',
    true
  );
  INSERT INTO public.tenant_invitations
    (tenant_id, email, role_id, token_hash, invited_by_membership_id, expires_at, revoked_at)
  VALUES
    (v_tenant_id, 'invitee@example.invalid', v_role_id,
     decode(repeat('33', 32), 'hex'), v_owner_membership_id,
     now() + interval '7 days', now());

  PERFORM * FROM app.ensure_identity(
    'member-invite-invitee-subject',
    'invitee@example.invalid',
    'Invitation Invitee',
    true
  );
  BEGIN
    PERFORM * FROM app.accept_tenant_invitation(decode(repeat('33', 32), 'hex'));
    RAISE EXCEPTION 'INV-08 : invitation révoquée acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  -- Une invitation avec rôle personnalisé doit aussi être acceptée par le rôle d'identité.
  PERFORM * FROM app.ensure_identity(
    'member-invite-owner-subject',
    'invite-owner@example.invalid',
    'Invitation Owner',
    true
  );
  INSERT INTO public.tenant_invitations
    (tenant_id, email, role_id, token_hash, invited_by_membership_id, expires_at)
  VALUES
    (v_tenant_id, 'custom@example.invalid', v_custom_role_id,
     decode(repeat('44', 32), 'hex'), v_owner_membership_id, now() + interval '7 days');

  SELECT user_id INTO v_custom_user_id
  FROM app.ensure_identity(
    'member-invite-custom-subject',
    'custom@example.invalid',
    'Custom Invitee',
    true
  );
  SELECT membership_id INTO v_custom_membership_id
  FROM app.accept_tenant_invitation(decode(repeat('44', 32), 'hex'));
  SELECT count(*) INTO v_count FROM public.memberships
  WHERE id = v_custom_membership_id AND user_id = v_custom_user_id
    AND role_id = v_custom_role_id AND status = 'active';
  IF v_count <> 1 THEN RAISE EXCEPTION 'INV-10 : acceptation du rôle personnalisé impossible'; END IF;

  -- Une invitation expirée ne peut pas être consommée.
  PERFORM * FROM app.ensure_identity(
    'member-invite-owner-subject',
    'invite-owner@example.invalid',
    'Invitation Owner',
    true
  );
  INSERT INTO public.tenant_invitations
    (tenant_id, email, role_id, token_hash, invited_by_membership_id, created_at, expires_at)
  VALUES
    (v_tenant_id, 'expired@example.invalid', v_role_id,
     decode(repeat('55', 32), 'hex'), v_owner_membership_id,
     now() - interval '2 days', now() - interval '1 day');

  PERFORM * FROM app.ensure_identity(
    'member-invite-expired-subject',
    'expired@example.invalid',
    'Expired Invitee',
    true
  );
  BEGIN
    PERFORM * FROM app.accept_tenant_invitation(decode(repeat('55', 32), 'hex'));
    RAISE EXCEPTION 'INV-11 : invitation expirée acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END
$test$;

\echo 'Invitations et membres : TOUS LES TESTS PASSENT'
ROLLBACK;
