BEGIN;
CREATE OR REPLACE FUNCTION app.enforce_membership_role_tenant()
RETURNS trigger LANGUAGE plpgsql
SET search_path = pg_catalog, public, app AS $$
DECLARE role_tenant uuid;
BEGIN
  SELECT r.tenant_id INTO role_tenant FROM public.roles r
   WHERE r.id = NEW.role_id FOR KEY SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'membership role does not exist' USING ERRCODE = 'foreign_key_violation';
  END IF;
  IF role_tenant IS NOT NULL AND role_tenant <> NEW.tenant_id THEN
    RAISE EXCEPTION 'membership role belongs to another tenant' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER memberships_role_tenant_guard
BEFORE INSERT OR UPDATE OF tenant_id, role_id ON memberships
FOR EACH ROW EXECUTE FUNCTION app.enforce_membership_role_tenant();

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'eden_channel_resolver') THEN
    CREATE ROLE eden_channel_resolver NOLOGIN NOBYPASSRLS;
  END IF;
END
$$;
GRANT USAGE ON SCHEMA public, app TO eden_channel_resolver;
GRANT SELECT (id, tenant_id, provider, external_account_id, status)
  ON public.channels TO eden_channel_resolver;
CREATE POLICY channels_resolver_lookup ON public.channels
  FOR SELECT TO eden_channel_resolver USING (true);

CREATE OR REPLACE FUNCTION app.resolve_channel(
  p_provider public.channel_provider, p_external_account_id text
)
RETURNS TABLE (channel_id uuid, tenant_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
  SELECT c.id, c.tenant_id FROM public.channels c
   WHERE c.provider = p_provider
     AND c.external_account_id = p_external_account_id
     AND c.status IN ('pending', 'active')
$$;
ALTER FUNCTION app.resolve_channel(public.channel_provider, text)
  OWNER TO eden_channel_resolver;
REVOKE ALL ON FUNCTION app.resolve_channel(public.channel_provider, text)
  FROM PUBLIC, eden_app, eden_worker, eden_ingest;
GRANT EXECUTE ON FUNCTION app.resolve_channel(public.channel_provider, text)
  TO eden_ingest, eden_worker;

DROP POLICY we_ingest ON public.webhook_events;
CREATE POLICY we_ingest ON public.webhook_events
  FOR INSERT TO eden_ingest
  WITH CHECK (tenant_id IS NULL AND channel_id IS NULL
    AND status = 'received' AND attempts = 0
    AND processed_at IS NULL AND signature_valid = true);

REVOKE UPDATE ON public.webhook_events FROM eden_worker;
GRANT UPDATE (tenant_id, channel_id, status, attempts, last_error, processed_at)
  ON public.webhook_events TO eden_worker;
COMMIT;
INSERT INTO schema_migrations (version) VALUES ('0002_lot0_security_hardening');
