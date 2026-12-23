-- Tests d'isolation multi-tenant. Exécuter avec : psql -v ON_ERROR_STOP=1 -f rls_isolation.sql
-- Nécessite la migration 0001. Données de test créées en superuser puis nettoyées par ROLLBACK.
BEGIN;

-- Jeu de données (superuser : RLS contournée uniquement pour le seed)
INSERT INTO tenants (id, name, slug) VALUES
  ('aaaaaaaa-0000-0000-0000-000000000001','Boutique A','boutique-a'),
  ('bbbbbbbb-0000-0000-0000-000000000002','Restaurant B','restaurant-b');
INSERT INTO channels (id, tenant_id, provider, external_account_id, status) VALUES
  ('aaaaaaaa-1000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-000000000001','whatsapp','PHONE_A','active'),
  ('bbbbbbbb-1000-0000-0000-000000000002','bbbbbbbb-0000-0000-0000-000000000002','whatsapp','PHONE_B','active');
INSERT INTO contacts (id, tenant_id, display_name, phone_e164) VALUES
  ('aaaaaaaa-2000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-000000000001','Client A','+243810000001'),
  ('bbbbbbbb-2000-0000-0000-000000000002','bbbbbbbb-0000-0000-0000-000000000002','Client B','+243810000002');
INSERT INTO contact_identities (id, tenant_id, contact_id, channel_id, external_id) VALUES
  ('aaaaaaaa-3000-0000-0000-000000000001','aaaaaaaa-0000-0000-0000-000000000001','aaaaaaaa-2000-0000-0000-000000000001','aaaaaaaa-1000-0000-0000-000000000001','wa_a'),
  ('bbbbbbbb-3000-0000-0000-000000000002','bbbbbbbb-0000-0000-0000-000000000002','bbbbbbbb-2000-0000-0000-000000000002','bbbbbbbb-1000-0000-0000-000000000002','wa_b');
INSERT INTO users (id, auth_subject, email) VALUES
  ('cccccccc-0000-0000-0000-000000000001','sub-1','agent@example.com'),
  ('cccccccc-0000-0000-0000-000000000002','sub-2','agent2@example.com');
INSERT INTO roles (id, tenant_id, code, name) VALUES
  ('bbbbbbbb-9000-0000-0000-000000000002','bbbbbbbb-0000-0000-0000-000000000002','custom_b','Rôle perso B');

-- T1 : sans contexte tenant, aucune ligne visible (fail-closed)
SET LOCAL ROLE eden_app;
DO $$ BEGIN
  IF (SELECT count(*) FROM contacts) <> 0 THEN RAISE EXCEPTION 'T1 FAIL: lignes visibles sans contexte tenant'; END IF;
  IF (SELECT count(*) FROM tenants)  <> 0 THEN RAISE EXCEPTION 'T1 FAIL: tenants visibles sans contexte'; END IF;
END $$;

-- T2 : le tenant A ne voit que ses données
SELECT set_config('app.tenant_id','aaaaaaaa-0000-0000-0000-000000000001', true);
DO $$ BEGIN
  IF (SELECT count(*) FROM contacts) <> 1 THEN RAISE EXCEPTION 'T2 FAIL: contacts A <> 1'; END IF;
  IF (SELECT count(*) FROM contacts WHERE display_name = 'Client B') <> 0 THEN RAISE EXCEPTION 'T2 FAIL: fuite vers B'; END IF;
  IF (SELECT count(*) FROM channels) <> 1 THEN RAISE EXCEPTION 'T2 FAIL: channels'; END IF;
  IF (SELECT count(*) FROM tenants) <> 1 THEN RAISE EXCEPTION 'T2 FAIL: tenants'; END IF;
END $$;

-- T3 : impossible d'écrire pour un autre tenant (WITH CHECK)
DO $$ BEGIN
  BEGIN
    INSERT INTO contacts (tenant_id, display_name) VALUES ('bbbbbbbb-0000-0000-0000-000000000002','Intrus');
    RAISE EXCEPTION 'T3 FAIL: insertion inter-tenant acceptée';
  EXCEPTION WHEN insufficient_privilege THEN NULL;  -- violation de politique RLS attendue
  END;
END $$;

-- T4 : UPDATE / DELETE sur les données d'un autre tenant n'affectent aucune ligne
DO $$ DECLARE n int; BEGIN
  UPDATE contacts SET display_name = 'Piraté' WHERE id = 'bbbbbbbb-2000-0000-0000-000000000002';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'T4 FAIL: UPDATE inter-tenant'; END IF;
  DELETE FROM contacts WHERE id = 'bbbbbbbb-2000-0000-0000-000000000002';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN RAISE EXCEPTION 'T4 FAIL: DELETE inter-tenant'; END IF;
END $$;

-- T5 : les clés étrangères composites interdisent d'associer des objets de tenants différents
DO $$ BEGIN
  BEGIN
    INSERT INTO conversations (tenant_id, channel_id, contact_id, contact_identity_id)
    VALUES ('aaaaaaaa-0000-0000-0000-000000000001',
            'aaaaaaaa-1000-0000-0000-000000000001',
            'bbbbbbbb-2000-0000-0000-000000000002',   -- contact du tenant B
            'aaaaaaaa-3000-0000-0000-000000000001');
    RAISE EXCEPTION 'T5 FAIL: association inter-tenant acceptée';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $$;

-- T6 : changement de contexte → B ne voit que B
SELECT set_config('app.tenant_id','bbbbbbbb-0000-0000-0000-000000000002', true);
DO $$ BEGIN
  IF (SELECT count(*) FROM contacts WHERE display_name = 'Client A') <> 0 THEN RAISE EXCEPTION 'T6 FAIL: fuite vers A'; END IF;
  IF (SELECT count(*) FROM contacts) <> 1 THEN RAISE EXCEPTION 'T6 FAIL'; END IF;
END $$;

-- T7 : audit_logs immuable
SELECT set_config('app.tenant_id','aaaaaaaa-0000-0000-0000-000000000001', true);
INSERT INTO audit_logs (tenant_id, action) VALUES ('aaaaaaaa-0000-0000-0000-000000000001','test.event');
DO $$ BEGIN
  BEGIN
    UPDATE audit_logs SET action = 'altéré';
    RAISE EXCEPTION 'T7 FAIL: audit_logs modifiable';
  EXCEPTION WHEN insufficient_privilege OR raise_exception THEN
    IF SQLERRM LIKE 'T7 FAIL%' THEN RAISE; END IF;
  END;
END $$;

-- T8 : résolution du tenant d'un webhook depuis le canal enregistré
RESET ROLE;
SET LOCAL ROLE eden_worker;
DO $t8$ DECLARE t uuid; BEGIN
  SELECT tenant_id INTO t FROM app.resolve_channel('whatsapp','PHONE_A');
  IF t IS DISTINCT FROM 'aaaaaaaa-0000-0000-0000-000000000001'::uuid THEN RAISE EXCEPTION 'T8 FAIL: mauvaise résolution'; END IF;
  IF EXISTS (SELECT 1 FROM app.resolve_channel('whatsapp','INCONNU')) THEN RAISE EXCEPTION 'T8 FAIL: canal inconnu résolu'; END IF;
END $t8$;

-- T15 : une table temporaire channels ne peut pas usurper public.channels.
CREATE TEMP TABLE channels (
  id uuid,
  tenant_id uuid,
  provider public.channel_provider,
  external_account_id text,
  status public.channel_status
);
INSERT INTO pg_temp.channels (id, tenant_id, provider, external_account_id, status)
VALUES ('bbbbbbbb-1000-0000-0000-000000000099',
        'bbbbbbbb-0000-0000-0000-000000000002',
        'whatsapp','PHONE_A','active');
DO $t15$ DECLARE t uuid; BEGIN
  SELECT tenant_id INTO t FROM app.resolve_channel('whatsapp','PHONE_A');
  IF t IS DISTINCT FROM 'aaaaaaaa-0000-0000-0000-000000000001'::uuid THEN
    RAISE EXCEPTION 'T15 FAIL: table temporaire channels a usurpé la table de référence';
  END IF;
END $t15$;

-- T9 : idempotence des webhooks (même événement reçu deux fois)
RESET ROLE;
SET LOCAL ROLE eden_ingest;
INSERT INTO webhook_events (provider, external_event_id, payload)
VALUES ('whatsapp','evt-1', '{}');
DO $$ BEGIN
  BEGIN
    INSERT INTO webhook_events (provider, external_event_id, payload)
    VALUES ('whatsapp','evt-1', '{}');
    RAISE EXCEPTION 'T9 FAIL: doublon accepté';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
END $$;
-- l'ingestion ne peut pas lire les données métier
DO $$ BEGIN
  BEGIN
    PERFORM count(*) FROM contacts;
    RAISE EXCEPTION 'T9 FAIL: eden_ingest lit contacts';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;

RESET ROLE;

-- T10 : un membre du tenant A ne peut pas recevoir le rôle personnalisé du tenant B
SET LOCAL ROLE eden_app;
SELECT set_config('app.tenant_id','aaaaaaaa-0000-0000-0000-000000000001', true);
DO $$ BEGIN
  BEGIN
    INSERT INTO memberships (tenant_id, user_id, role_id)
    VALUES ('aaaaaaaa-0000-0000-0000-000000000001','cccccccc-0000-0000-0000-000000000001','bbbbbbbb-9000-0000-0000-000000000002');
    RAISE EXCEPTION 'T10 FAIL: rôle inter-tenant accepté';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
  -- un rôle système reste utilisable
  INSERT INTO memberships (tenant_id, user_id, role_id)
  SELECT 'aaaaaaaa-0000-0000-0000-000000000001','cccccccc-0000-0000-0000-000000000001', id
  FROM roles WHERE code = 'sales_agent' AND tenant_id IS NULL;
END $$;

-- T11 : l'API ne peut pas appeler resolve_channel (énumération des comptes externes)
DO $$ BEGIN
  BEGIN
    PERFORM * FROM app.resolve_channel('whatsapp','PHONE_A');
    RAISE EXCEPTION 'T11 FAIL: eden_app résout les canaux';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;

-- T12 : une table temporaire "roles" ne peut pas usurper public.roles.
SET LOCAL ROLE eden_app;
SELECT set_config('app.tenant_id','aaaaaaaa-0000-0000-0000-000000000001', true);
CREATE TEMP TABLE roles (id uuid, tenant_id uuid);
INSERT INTO pg_temp.roles (id, tenant_id)
VALUES ('bbbbbbbb-9000-0000-0000-000000000002', NULL);
DO $t12$ BEGIN
  BEGIN
    INSERT INTO memberships (tenant_id, user_id, role_id)
    VALUES ('aaaaaaaa-0000-0000-0000-000000000001',
            'cccccccc-0000-0000-0000-000000000002',
            'bbbbbbbb-9000-0000-0000-000000000002');
    RAISE EXCEPTION 'T12 FAIL: table temporaire roles a usurpé la table de référence';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;
END $t12$;
RESET ROLE;

-- T13 : eden_ingest ne peut pas renseigner tenant_id.
SET LOCAL ROLE eden_ingest;
DO $t13$ BEGIN
  BEGIN
    INSERT INTO webhook_events (tenant_id, provider, external_event_id, payload)
    VALUES ('aaaaaaaa-0000-0000-0000-000000000001','whatsapp','evt-forged','{}');
    RAISE EXCEPTION 'T13 FAIL: eden_ingest peut imposer tenant_id';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $t13$;

-- T14 : eden_ingest ne peut pas résoudre les canaux.
DO $t14$ BEGIN
  BEGIN
    PERFORM * FROM app.resolve_channel('whatsapp','PHONE_A');
    RAISE EXCEPTION 'T14 FAIL: eden_ingest peut résoudre un canal';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $t14$;
RESET ROLE;

-- T16 : les rôles techniques sont non-login et ne contournent jamais la RLS.
DO $t16$ BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_roles
    WHERE rolname IN ('eden_app','eden_worker','eden_ingest','eden_resolver')
      AND (rolcanlogin OR rolbypassrls)
  ) THEN RAISE EXCEPTION 'T16 FAIL: attribut LOGIN/BYPASSRLS'; END IF;
  IF (SELECT count(*) FROM pg_catalog.pg_roles
      WHERE rolname IN ('eden_app','eden_worker','eden_ingest','eden_resolver')) <> 4
  THEN RAISE EXCEPTION 'T16 FAIL: rôle technique manquant'; END IF;
END $t16$;

-- T17 : propriétaire et privilèges minimaux de resolve_channel().
DO $t17$ DECLARE fn_oid oid; BEGIN
  SELECT p.oid INTO fn_oid FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'app' AND p.proname = 'resolve_channel';
  IF fn_oid IS NULL OR pg_catalog.pg_get_userbyid(
    (SELECT proowner FROM pg_catalog.pg_proc WHERE oid = fn_oid)
  ) <> 'eden_resolver' THEN
    RAISE EXCEPTION 'T17 FAIL: propriétaire SECURITY DEFINER incorrect';
  END IF;
  IF has_function_privilege('eden_app', fn_oid, 'EXECUTE')
     OR has_function_privilege('eden_ingest', fn_oid, 'EXECUTE')
     OR NOT has_function_privilege('eden_worker', fn_oid, 'EXECUTE') THEN
    RAISE EXCEPTION 'T17 FAIL: privilèges EXECUTE incorrects';
  END IF;
  IF NOT has_column_privilege('eden_resolver','public.channels','id','SELECT')
     OR NOT has_column_privilege('eden_resolver','public.channels','status','SELECT')
     OR has_column_privilege('eden_resolver','public.channels','display_name','SELECT') THEN
    RAISE EXCEPTION 'T17 FAIL: privilèges de colonnes du resolver incorrects';
  END IF;
END $t17$;

-- T18 : l'ingestion ne peut pas écrire les colonnes de routage ou d'état.
DO $t18$ BEGIN
  IF has_column_privilege('eden_ingest','public.webhook_events','tenant_id','INSERT')
     OR has_column_privilege('eden_ingest','public.webhook_events','channel_id','INSERT')
     OR has_column_privilege('eden_ingest','public.webhook_events','status','INSERT')
     OR NOT has_column_privilege('eden_ingest','public.webhook_events','payload','INSERT') THEN
    RAISE EXCEPTION 'T18 FAIL: privilèges de colonnes webhook incorrects';
  END IF;
  IF EXISTS (SELECT 1 FROM information_schema.columns
    WHERE table_schema='public' AND table_name='webhook_events' AND column_name='signature_valid') THEN
    RAISE EXCEPTION 'T18 FAIL: signature_valid encore présente';
  END IF;
END $t18$;

-- T19 : les événements non validés hérités ne sont jamais conservés après upgrade.
DO $t19$ BEGIN
  IF EXISTS (SELECT 1 FROM public.webhook_events WHERE external_event_id = 'legacy-invalid') THEN
    RAISE EXCEPTION 'T19 FAIL: événement historique non signé conservé';
  END IF;
END $t19$;

\echo 'RLS isolation: TOUS LES TESTS PASSENT'
ROLLBACK;
