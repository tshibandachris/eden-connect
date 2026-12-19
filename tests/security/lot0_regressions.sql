BEGIN;
INSERT INTO tenants (id, name, slug) VALUES
 ('cccccccc-0000-0000-0000-000000000003','Tenant C','tenant-c'),
 ('dddddddd-0000-0000-0000-000000000004','Tenant D','tenant-d');
INSERT INTO users (id, auth_subject, email)
VALUES ('cccccccc-9000-0000-0000-000000000003','lot0-test-user','lot0-test@example.invalid');
INSERT INTO roles (id, tenant_id, code, name, is_system) VALUES
 ('cccccccc-8000-0000-0000-000000000003','cccccccc-0000-0000-0000-000000000003','custom-c','Custom C',false),
 ('dddddddd-8000-0000-0000-000000000004','dddddddd-0000-0000-0000-000000000004','custom-d','Custom D',false);
DO $$
BEGIN
  BEGIN
    INSERT INTO memberships (tenant_id,user_id,role_id) VALUES
    ('cccccccc-0000-0000-0000-000000000003','cccccccc-9000-0000-0000-000000000003','dddddddd-8000-0000-0000-000000000004');
    RAISE EXCEPTION 'EC-SEC-001 FAIL: cross-tenant role assignment accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END
$$;
INSERT INTO memberships (tenant_id,user_id,role_id) VALUES
 ('cccccccc-0000-0000-0000-000000000003','cccccccc-9000-0000-0000-000000000003','cccccccc-8000-0000-0000-000000000003');
DO $$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='eden_channel_resolver' AND NOT rolcanlogin AND NOT rolbypassrls)
 THEN RAISE EXCEPTION 'EC-SEC-002 FAIL: resolver role is not least-privileged'; END IF;
END
$$;
INSERT INTO channels (id,tenant_id,provider,external_account_id,status) VALUES
 ('cccccccc-1000-0000-0000-000000000003','cccccccc-0000-0000-0000-000000000003','whatsapp','PHONE_C','active');
SET LOCAL ROLE eden_ingest;
DO $$
DECLARE resolved_tenant uuid;
BEGIN
 SELECT tenant_id INTO resolved_tenant FROM app.resolve_channel('whatsapp','PHONE_C');
 IF resolved_tenant IS DISTINCT FROM 'cccccccc-0000-0000-0000-000000000003'::uuid
 THEN RAISE EXCEPTION 'EC-SEC-002 FAIL: resolver blocked by FORCE RLS'; END IF;
END
$$;
DO $$
BEGIN
 BEGIN
  INSERT INTO webhook_events (tenant_id,channel_id,provider,external_event_id,signature_valid,payload)
  VALUES ('cccccccc-0000-0000-0000-000000000003','cccccccc-1000-0000-0000-000000000003','whatsapp','forged-tenant',true,'{}');
  RAISE EXCEPTION 'EC-SEC-003 FAIL: ingest selected tenant/channel';
 EXCEPTION WHEN insufficient_privilege THEN NULL;
 END;
END
$$;
INSERT INTO webhook_events (provider,external_event_id,signature_valid,payload)
VALUES ('whatsapp','valid-unresolved-event',true,'{}');
RESET ROLE;
ROLLBACK;
\echo 'Lot 0 security regressions: ALL TESTS PASSED'
