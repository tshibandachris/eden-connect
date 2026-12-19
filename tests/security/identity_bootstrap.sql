\set ON_ERROR_STOP on
-- Tests Lot 1 : bootstrap identité et création atomique du premier tenant.
-- Exécuté dans une transaction et annulé : aucune donnée persistante.
BEGIN;
SET LOCAL ROLE eden_app;

DO $$
DECLARE
  v_user_id uuid;
  v_tenant_id uuid;
  v_membership_id uuid;
  v_other_user_id uuid;
  v_other_tenant_id uuid;
  v_count integer;
BEGIN
  SELECT user_id INTO v_user_id
  FROM app.ensure_identity(
    'lot1-test-subject-0001',
    'lot1-owner@example.invalid',
    'Lot 1 Test Owner',
    true
  );

  IF v_user_id IS NULL OR app.current_user_id() <> v_user_id THEN
    RAISE EXCEPTION 'AU-01 : identité OIDC non synchronisée dans le contexte transactionnel';
  END IF;

  SELECT tenant_id, membership_id
  INTO v_tenant_id, v_membership_id
  FROM app.create_tenant_for_current_user(
    'Lot 1 Test Tenant',
    'lot1-test-tenant-0001',
    'USD'
  );

  IF v_tenant_id IS NULL OR v_membership_id IS NULL THEN
    RAISE EXCEPTION 'MT-01 : création du tenant ou adhésion propriétaire absente';
  END IF;

  SELECT count(*) INTO v_count
  FROM app.list_my_tenants()
  WHERE tenant_id = v_tenant_id AND membership_id = v_membership_id;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'MT-06 : liste des tenants de l’utilisateur incorrecte';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.role_permissions rp
  WHERE rp.role_id = (SELECT role_id FROM public.memberships WHERE id = v_membership_id)
    AND rp.permission_code = 'members.manage';
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'AU-03 : rôle company_admin sans permission members.manage';
  END IF;

  IF app.current_tenant_id() <> v_tenant_id THEN
    RAISE EXCEPTION 'MT-02 : contexte tenant non défini par le bootstrap';
  END IF;

  SELECT count(*) INTO v_count FROM public.tenants WHERE id = v_tenant_id;
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'MT-03 : le propriétaire ne voit pas son tenant';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.memberships
  WHERE id = v_membership_id AND tenant_id = v_tenant_id
    AND user_id = v_user_id AND status = 'active';
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'MT-04 : adhésion owner non créée correctement';
  END IF;

  SELECT count(*) INTO v_count
  FROM public.audit_logs
  WHERE tenant_id = v_tenant_id AND actor_user_id = v_user_id
    AND action = 'tenant.created';
  IF v_count <> 1 THEN
    RAISE EXCEPTION 'AU-02 : événement de création du tenant non journalisé';
  END IF;

  -- Une identité distincte ne peut pas sélectionner le tenant créé par le premier utilisateur.
  SELECT user_id INTO v_other_user_id
  FROM app.ensure_identity(
    'lot1-test-subject-0002',
    'lot1-other@example.invalid',
    'Lot 1 Other User',
    true
  );
  SELECT tenant_id INTO v_other_tenant_id
  FROM app.create_tenant_for_current_user(
    'Lot 1 Other Tenant',
    'lot1-other-tenant-0002',
    'CDF'
  );

  -- Revenir à l'identité initiale puis tenter de sélectionner le tenant étranger.
  PERFORM * FROM app.ensure_identity(
    'lot1-test-subject-0001',
    'lot1-owner@example.invalid',
    'Lot 1 Test Owner',
    true
  );
  BEGIN
    PERFORM app.set_tenant_context(v_other_tenant_id);
    RAISE EXCEPTION 'MT-05 : sélection d’un tenant étranger acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
  PERFORM app.set_tenant_context(v_tenant_id);

  -- Le client ne peut pas contourner les fonctions et insérer directement une identité.
  BEGIN
    INSERT INTO public.users(auth_subject, email)
    VALUES ('forged-subject', 'forged@example.invalid');
    RAISE EXCEPTION 'SEC-01 : INSERT direct dans users accepté';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;

  -- L'adresse e-mail non vérifiée doit être refusée par la fonction.
  BEGIN
    PERFORM * FROM app.ensure_identity(
      'lot1-unverified-subject',
      'unverified@example.invalid',
      'Unverified',
      false
    );
    RAISE EXCEPTION 'AU-02 : identité avec e-mail non vérifié acceptée';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END
$$;

ROLLBACK;
