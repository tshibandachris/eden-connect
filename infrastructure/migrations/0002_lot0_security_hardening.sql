-- Eden Connect — migration 0002 : durcissement rétrocompatible du Lot 0
-- Applique les correctifs de sécurité aux bases ayant déjà enregistré 0001_init.
-- Exécuter avec le propriétaire des objets historiques ou un administrateur DB.
-- Les migrations nouvelles restent testées avec eden_migrator non-superuser.

BEGIN;

-- 1. Verrouiller les attributs des rôles techniques, même s'ils préexistaient.
DO $roles$
DECLARE role_name text;
BEGIN
  -- Le rôle resolver n'existait pas dans la migration historique 0001.
  IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = 'eden_resolver') THEN
    CREATE ROLE eden_resolver NOLOGIN NOBYPASSRLS;
  END IF;
  FOREACH role_name IN ARRAY ARRAY['eden_app','eden_worker','eden_ingest','eden_resolver']
  LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = role_name) THEN
      RAISE EXCEPTION 'Rôle technique requis absent : %', role_name;
    END IF;
    -- Un propriétaire CREATEROLE non-superuser ne peut pas modifier BYPASSRLS.
    -- Les rôles non conformes font échouer la migration : réparation DBA explicite requise.
    IF EXISTS (
      SELECT 1 FROM pg_catalog.pg_roles
      WHERE rolname = role_name AND (rolcanlogin OR rolbypassrls)
    ) THEN
      RAISE EXCEPTION 'Rôle technique % doit être NOLOGIN et NOBYPASSRLS', role_name;
    END IF;
  END LOOP;
END
$roles$;

GRANT USAGE ON SCHEMA app, public TO eden_app, eden_worker, eden_ingest, eden_resolver;

-- 2. Empêcher l'attribution d'un rôle personnalisé appartenant à un autre tenant.
CREATE OR REPLACE FUNCTION app.check_membership_role() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $membership_role$
DECLARE r_tenant uuid; r_found boolean;
BEGIN
  SELECT true, tenant_id INTO r_found, r_tenant
  FROM public.roles
  WHERE id = NEW.role_id;

  IF r_found IS NOT TRUE THEN
    RAISE EXCEPTION 'role % inconnu ou inaccessible', NEW.role_id
      USING ERRCODE = 'foreign_key_violation';
  END IF;
  IF r_tenant IS NOT NULL AND r_tenant <> NEW.tenant_id THEN
    RAISE EXCEPTION 'role % appartient a un autre tenant', NEW.role_id
      USING ERRCODE = 'foreign_key_violation';
  END IF;
  RETURN NEW;
END
$membership_role$;

DROP TRIGGER IF EXISTS memberships_role_check ON public.memberships;
CREATE TRIGGER memberships_role_check
  BEFORE INSERT OR UPDATE OF role_id, tenant_id ON public.memberships
  FOR EACH ROW EXECUTE FUNCTION app.check_membership_role();

-- 3. Retirer les événements explicitement invalides de l'ancien schéma,
-- puis supprimer le marqueur devenu inutile : seuls les événements validés
-- par le contrôleur d'entrée doivent désormais être persistés.
DO $signature$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_catalog.pg_attribute
    WHERE attrelid = 'public.webhook_events'::regclass
      AND attname = 'signature_valid' AND NOT attisdropped
  ) THEN
    -- Le propriétaire historique est soumis à FORCE RLS : neutraliser temporairement
    -- FORCE sous verrou DDL transactionnel pour purger les lignes, puis le rétablir.
    ALTER TABLE public.webhook_events NO FORCE ROW LEVEL SECURITY;
    EXECUTE 'DELETE FROM public.webhook_events WHERE signature_valid IS FALSE';
    ALTER TABLE public.webhook_events FORCE ROW LEVEL SECURITY;
    ALTER TABLE public.webhook_events DROP COLUMN signature_valid;
  END IF;
END
$signature$;

-- 4. Restreindre l'ingestion : tenant/canal et état ne sont pas fournis par l'appelant.
DROP POLICY IF EXISTS we_ingest ON public.webhook_events;
CREATE POLICY we_ingest ON public.webhook_events
  FOR INSERT TO eden_ingest
  WITH CHECK (
    tenant_id IS NULL
    AND channel_id IS NULL
    AND status = 'received'
    AND attempts = 0
    AND last_error IS NULL
    AND processed_at IS NULL
  );
REVOKE INSERT ON public.webhook_events FROM eden_ingest;
GRANT INSERT (provider, external_event_id, payload)
  ON public.webhook_events TO eden_ingest;

-- 5. Déplacer SECURITY DEFINER vers un rôle dédié et limiter ses lectures.
-- Cette opération exige d'être propriétaire de l'ancienne fonction ou superuser.
GRANT eden_resolver TO CURRENT_USER;
GRANT CREATE ON SCHEMA app TO eden_resolver;

CREATE OR REPLACE FUNCTION app.resolve_channel(
  p_provider channel_provider,
  p_external_account_id text
)
RETURNS TABLE (channel_id uuid, tenant_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $resolve_channel$
  SELECT c.id, c.tenant_id
  FROM public.channels AS c
  WHERE c.provider = p_provider
    AND c.external_account_id = p_external_account_id
    AND c.status IN ('pending','active')
$resolve_channel$;

ALTER FUNCTION app.resolve_channel(channel_provider, text) OWNER TO eden_resolver;
REVOKE CREATE ON SCHEMA app FROM eden_resolver;
REVOKE ALL ON FUNCTION app.resolve_channel(channel_provider, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION app.resolve_channel(channel_provider, text) FROM eden_app, eden_ingest;
GRANT EXECUTE ON FUNCTION app.resolve_channel(channel_provider, text) TO eden_worker;

GRANT SELECT (id, tenant_id, provider, external_account_id, status)
  ON public.channels TO eden_resolver;
DROP POLICY IF EXISTS channels_resolve ON public.channels;
CREATE POLICY channels_resolve ON public.channels
  FOR SELECT TO eden_resolver USING (true);

-- La membership n'est nécessaire que pour transférer la propriété.
REVOKE eden_resolver FROM CURRENT_USER;

INSERT INTO public.schema_migrations (version)
VALUES ('0002_lot0_security_hardening')
ON CONFLICT (version) DO NOTHING;

COMMIT;
