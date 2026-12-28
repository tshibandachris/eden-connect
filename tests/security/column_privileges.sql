\set ON_ERROR_STOP on
-- Tests de moindre privilège sur les colonnes sensibles et de membership_has_permission (migration 0008).
-- Données créées en superuser, annulées par ROLLBACK.
BEGIN;

INSERT INTO tenants (id, name, slug, status) VALUES
  ('aaaaaaaa-0000-0000-0000-0000000000c1', 'Tenant CP', 'tenant-cp', 'suspended');
INSERT INTO users (id, auth_subject, email) VALUES
  ('cccccccc-0000-0000-0000-0000000000c1', 'sub-cp', 'cp@example.com');
INSERT INTO memberships (id, tenant_id, user_id, role_id)
  SELECT 'dddddddd-0000-0000-0000-0000000000c1', 'aaaaaaaa-0000-0000-0000-0000000000c1',
         'cccccccc-0000-0000-0000-0000000000c1', id
  FROM roles WHERE code = 'sales_agent' AND tenant_id IS NULL;
INSERT INTO membership_permission_overrides (tenant_id, membership_id, permission_code, effect) VALUES
  ('aaaaaaaa-0000-0000-0000-0000000000c1', 'dddddddd-0000-0000-0000-0000000000c1', 'analytics.read', 'grant'),
  ('aaaaaaaa-0000-0000-0000-0000000000c1', 'dddddddd-0000-0000-0000-0000000000c1', 'conversations.read', 'deny');

SET LOCAL ROLE eden_app;
SELECT set_config('app.tenant_id', 'aaaaaaaa-0000-0000-0000-0000000000c1', true);
SELECT set_config('app.user_id',   'cccccccc-0000-0000-0000-0000000000c1', true);

-- C1 : eden_app ne peut pas se promouvoir administrateur de la plateforme
DO $$ BEGIN
  BEGIN
    UPDATE users SET is_platform_admin = true WHERE id = app.current_user_id();
    RAISE EXCEPTION 'C1 FAIL: is_platform_admin modifiable';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;

-- C2 : ni changer son e-mail ni son sujet OIDC (usurpation / contournement des invitations)
DO $$ BEGIN
  BEGIN
    UPDATE users SET email = 'autre@example.com' WHERE id = app.current_user_id();
    RAISE EXCEPTION 'C2 FAIL: email modifiable';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE users SET auth_subject = 'autre' WHERE id = app.current_user_id();
    RAISE EXCEPTION 'C2 FAIL: auth_subject modifiable';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;

-- C3 : ni réactiver un tenant suspendu ni changer son slug
DO $$ BEGIN
  BEGIN
    UPDATE tenants SET status = 'active' WHERE id = app.current_tenant_id();
    RAISE EXCEPTION 'C3 FAIL: tenants.status modifiable';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    UPDATE tenants SET slug = 'autre-slug' WHERE id = app.current_tenant_id();
    RAISE EXCEPTION 'C3 FAIL: tenants.slug modifiable';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;

-- C4 : les modifications légitimes restent possibles
DO $$ DECLARE n int; BEGIN
  UPDATE users SET full_name = 'Nom affiché' WHERE id = app.current_user_id();
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'C4 FAIL: full_name non modifiable'; END IF;
  UPDATE tenants SET name = 'Nouveau nom' WHERE id = app.current_tenant_id();
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 1 THEN RAISE EXCEPTION 'C4 FAIL: tenants.name non modifiable'; END IF;
END $$;

-- C5 : permissions effectives (rôle + grant - deny)
DO $$ DECLARE m uuid := 'dddddddd-0000-0000-0000-0000000000c1'; BEGIN
  IF NOT app.membership_has_permission(m, 'conversations.reply') THEN RAISE EXCEPTION 'C5 FAIL: permission du rôle absente'; END IF;
  IF app.membership_has_permission(m, 'members.manage') THEN RAISE EXCEPTION 'C5 FAIL: permission non détenue accordée'; END IF;
  IF NOT app.membership_has_permission(m, 'analytics.read') THEN RAISE EXCEPTION 'C5 FAIL: surcharge grant ignorée'; END IF;
  IF app.membership_has_permission(m, 'conversations.read') THEN RAISE EXCEPTION 'C5 FAIL: surcharge deny ignorée'; END IF;
  IF app.membership_has_permission(NULL, 'conversations.reply') THEN RAISE EXCEPTION 'C5 FAIL: membre NULL accepté'; END IF;
END $$;

-- C6 : hors contexte tenant, aucune permission n'est reconnue
RESET ROLE;
SET LOCAL ROLE eden_app;
SELECT set_config('app.tenant_id', '', true);
DO $$ BEGIN
  IF app.membership_has_permission('dddddddd-0000-0000-0000-0000000000c1', 'conversations.reply') THEN
    RAISE EXCEPTION 'C6 FAIL: permission reconnue sans contexte tenant';
  END IF;
END $$;

RESET ROLE;
\echo 'Column privileges: TOUS LES TESTS PASSENT'
ROLLBACK;
