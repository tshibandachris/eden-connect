-- Eden Connect — migration 0001 : fondations multi-tenant (Lot 0)
-- Exécutée par le rôle propriétaire (eden_migrator ou superuser en CI).
-- Principes : tenant_id partout, FK composites, RLS forcée, fail-closed.

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. Rôles techniques (mots de passe définis hors migration)
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'eden_app') THEN
    CREATE ROLE eden_app NOLOGIN NOBYPASSRLS;      -- API NestJS
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'eden_worker') THEN
    CREATE ROLE eden_worker NOLOGIN NOBYPASSRLS;   -- workers BullMQ
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'eden_ingest') THEN
    CREATE ROLE eden_ingest NOLOGIN NOBYPASSRLS;   -- réception des webhooks
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'eden_resolver') THEN
    CREATE ROLE eden_resolver NOLOGIN NOBYPASSRLS; -- propriétaire de resolve_channel() uniquement
  END IF;
END $$;

CREATE EXTENSION IF NOT EXISTS citext;

CREATE SCHEMA IF NOT EXISTS app;
GRANT USAGE ON SCHEMA app, public TO eden_app, eden_worker, eden_ingest, eden_resolver;

-- ---------------------------------------------------------------------------
-- 2. Contexte de session (posé par le serveur, jamais par le client)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION app.current_tenant_id() RETURNS uuid
LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('app.tenant_id', true), '')::uuid $$;

CREATE OR REPLACE FUNCTION app.current_user_id() RETURNS uuid
LANGUAGE sql STABLE AS
$$ SELECT nullif(current_setting('app.user_id', true), '')::uuid $$;

CREATE OR REPLACE FUNCTION app.touch_updated_at() RETURNS trigger
LANGUAGE plpgsql AS
$$ BEGIN NEW.updated_at := now(); RETURN NEW; END $$;

-- ---------------------------------------------------------------------------
-- 3. Types
-- ---------------------------------------------------------------------------
CREATE TYPE channel_provider  AS ENUM ('facebook_page', 'messenger', 'whatsapp');
CREATE TYPE channel_status    AS ENUM ('pending', 'active', 'error', 'revoked');
CREATE TYPE message_direction AS ENUM ('inbound', 'outbound');
CREATE TYPE message_status    AS ENUM ('queued', 'sent', 'delivered', 'read', 'failed');
CREATE TYPE conversation_status AS ENUM ('open', 'pending', 'closed');
CREATE TYPE webhook_event_status AS ENUM ('received', 'queued', 'processed', 'ignored', 'failed');
CREATE TYPE tenant_status     AS ENUM ('active', 'suspended', 'closed');
CREATE TYPE subscription_status AS ENUM ('trialing', 'active', 'past_due', 'suspended', 'canceled');
CREATE TYPE invoice_status    AS ENUM ('draft', 'issued', 'paid', 'void');
CREATE TYPE deal_status       AS ENUM ('open', 'won', 'lost');
CREATE TYPE post_status       AS ENUM ('draft', 'scheduled', 'published', 'failed');

-- ---------------------------------------------------------------------------
-- 4. Identité et tenancy
-- ---------------------------------------------------------------------------
CREATE TABLE tenants (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name        text NOT NULL,
  slug        citext NOT NULL UNIQUE,
  status      tenant_status NOT NULL DEFAULT 'active',
  default_currency char(3) NOT NULL DEFAULT 'USD' CHECK (default_currency IN ('USD','CDF')),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

-- Table d'identité globale (non tenant-scopée par nature) ; accès filtré par RLS.
CREATE TABLE users (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  auth_subject text NOT NULL UNIQUE,            -- claim "sub" du fournisseur OIDC
  email        citext NOT NULL UNIQUE,
  full_name    text,
  is_platform_admin boolean NOT NULL DEFAULT false,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

-- Catalogue global des permissions (lecture seule pour l'application)
CREATE TABLE permissions (
  code        text PRIMARY KEY,                 -- ex: 'conversations.reply'
  description text NOT NULL
);

-- Rôles : système (tenant_id NULL) ou personnalisés par tenant
CREATE TABLE roles (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid REFERENCES tenants(id) ON DELETE CASCADE,
  code       text NOT NULL,
  name       text NOT NULL,
  is_system  boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  CHECK ((is_system AND tenant_id IS NULL) OR (NOT is_system AND tenant_id IS NOT NULL))
);
CREATE UNIQUE INDEX roles_system_code_uq ON roles (code) WHERE tenant_id IS NULL;
CREATE UNIQUE INDEX roles_tenant_code_uq ON roles (tenant_id, code) WHERE tenant_id IS NOT NULL;

CREATE TABLE role_permissions (
  role_id         uuid NOT NULL REFERENCES roles(id) ON DELETE CASCADE,
  permission_code text NOT NULL REFERENCES permissions(code) ON DELETE CASCADE,
  PRIMARY KEY (role_id, permission_code)
);

CREATE TABLE memberships (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  user_id    uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  role_id    uuid NOT NULL REFERENCES roles(id),
  status     text NOT NULL DEFAULT 'active' CHECK (status IN ('invited','active','disabled')),
  created_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, user_id),
  UNIQUE (tenant_id, id)
);

-- Un membre ne peut recevoir qu'un rôle système ou un rôle de SON tenant
-- (la FK simple vers roles(id) ne peut pas l'exprimer : les rôles système ont tenant_id NULL).
CREATE OR REPLACE FUNCTION app.check_membership_role() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public, pg_temp
AS $membership_role$
DECLARE r_tenant uuid; r_found boolean;
BEGIN
  -- Qualification explicite : une table temporaire "roles" ne peut pas usurper
  -- la table de référence, même si pg_temp est présent dans le search_path.
  SELECT true, tenant_id INTO r_found, r_tenant
  FROM public.roles
  WHERE id = NEW.role_id;
  IF r_found IS NOT TRUE THEN
    RAISE EXCEPTION 'role % inconnu ou inaccessible', NEW.role_id USING ERRCODE = 'foreign_key_violation';
  END IF;
  IF r_tenant IS NOT NULL AND r_tenant <> NEW.tenant_id THEN
    RAISE EXCEPTION 'role % appartient a un autre tenant', NEW.role_id USING ERRCODE = 'foreign_key_violation';
  END IF;
  RETURN NEW;
END $membership_role$;
CREATE TRIGGER memberships_role_check BEFORE INSERT OR UPDATE OF role_id, tenant_id ON memberships
  FOR EACH ROW EXECUTE FUNCTION app.check_membership_role();

-- Droits granulaires : un membre ne reçoit pas automatiquement tous les droits du rôle
CREATE TABLE membership_permission_overrides (
  tenant_id       uuid NOT NULL,
  membership_id   uuid NOT NULL,
  permission_code text NOT NULL REFERENCES permissions(code) ON DELETE CASCADE,
  effect          text NOT NULL CHECK (effect IN ('grant','deny')),
  PRIMARY KEY (membership_id, permission_code),
  FOREIGN KEY (tenant_id, membership_id) REFERENCES memberships(tenant_id, id) ON DELETE CASCADE
);

-- ---------------------------------------------------------------------------
-- 5. Canaux et webhooks
-- ---------------------------------------------------------------------------
CREATE TABLE channels (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id           uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  provider            channel_provider NOT NULL,
  external_account_id text NOT NULL,            -- Page ID, phone_number_id, ...
  display_name        text,
  status              channel_status NOT NULL DEFAULT 'pending',
  capabilities        jsonb NOT NULL DEFAULT '{}'::jsonb,
  last_error          text,
  created_at          timestamptz NOT NULL DEFAULT now(),
  updated_at          timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  -- un compte externe n'appartient qu'à un seul tenant : sert à résoudre le tenant d'un webhook
  UNIQUE (provider, external_account_id)
);

CREATE TABLE channel_credentials (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL,
  channel_id    uuid NOT NULL,
  ciphertext    bytea NOT NULL,                 -- AES-256-GCM, jamais en clair
  key_id        text NOT NULL,                  -- identifiant de la clé de chiffrement
  expires_at    timestamptz,
  revoked_at    timestamptz,
  created_at    timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, channel_id) REFERENCES channels(tenant_id, id) ON DELETE CASCADE
);

CREATE TABLE channel_webhooks (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL,
  channel_id uuid NOT NULL,
  fields     text[] NOT NULL DEFAULT '{}',
  subscribed_at timestamptz,
  status     text NOT NULL DEFAULT 'pending',
  FOREIGN KEY (tenant_id, channel_id) REFERENCES channels(tenant_id, id) ON DELETE CASCADE
);

-- Fonction de résolution : seul moyen pour un webhook d'obtenir son tenant.
-- Le tenant_id n'est JAMAIS lu depuis le payload externe.
CREATE OR REPLACE FUNCTION app.resolve_channel(p_provider channel_provider, p_external_account_id text)
RETURNS TABLE (channel_id uuid, tenant_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public, pg_temp
AS $resolve_channel$
  SELECT c.id, c.tenant_id FROM public.channels c
  WHERE c.provider = p_provider
    AND c.external_account_id = p_external_account_id
    AND c.status IN ('pending','active')
$resolve_channel$;
-- Propriétaire dédié : la RLS forcée s'applique aussi au propriétaire d'une fonction SECURITY DEFINER,
-- il faut donc un rôle explicitement autorisé (politique channels_resolve, colonnes limitées).
GRANT eden_resolver TO CURRENT_USER;
GRANT CREATE ON SCHEMA app TO eden_resolver;   -- requis par ALTER ... OWNER TO, retiré aussitôt
ALTER FUNCTION app.resolve_channel(channel_provider, text) OWNER TO eden_resolver;
REVOKE CREATE ON SCHEMA app FROM eden_resolver;
REVOKE ALL ON FUNCTION app.resolve_channel(channel_provider, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.resolve_channel(channel_provider, text) TO eden_worker;

-- Événements reçus : idempotence via (provider, external_event_id).
-- Seuls les événements à signature VALIDE sont persistés (sinon un tiers pourrait réserver un identifiant).
CREATE TABLE webhook_events (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id         uuid REFERENCES tenants(id) ON DELETE CASCADE,  -- NULL tant que non résolu
  channel_id        uuid,
  provider          channel_provider NOT NULL,
  external_event_id text NOT NULL,             -- identifiant fournisseur ou empreinte du corps
  payload           jsonb NOT NULL,
  status            webhook_event_status NOT NULL DEFAULT 'received',
  attempts          integer NOT NULL DEFAULT 0,
  last_error        text,
  received_at       timestamptz NOT NULL DEFAULT now(),
  processed_at      timestamptz,
  UNIQUE (provider, external_event_id)
);
CREATE INDEX webhook_events_status_idx ON webhook_events (status, received_at);

-- ---------------------------------------------------------------------------
-- 6. CRM, conversations, messages
-- ---------------------------------------------------------------------------
CREATE TABLE contacts (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  display_name  text,
  phone_e164    text CHECK (phone_e164 IS NULL OR phone_e164 ~ '^\+[1-9][0-9]{6,14}$'),
  email         citext,
  tags          text[] NOT NULL DEFAULT '{}',
  attributes    jsonb NOT NULL DEFAULT '{}'::jsonb,
  merged_into_id uuid,
  created_at    timestamptz NOT NULL DEFAULT now(),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, merged_into_id) REFERENCES contacts(tenant_id, id)
);
CREATE INDEX contacts_phone_idx ON contacts (tenant_id, phone_e164) WHERE phone_e164 IS NOT NULL;
CREATE INDEX contacts_email_idx ON contacts (tenant_id, email) WHERE email IS NOT NULL;

CREATE TABLE contact_identities (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL,
  contact_id  uuid NOT NULL,
  channel_id  uuid NOT NULL,
  external_id text NOT NULL,                    -- PSID Messenger, wa_id WhatsApp
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, channel_id, external_id),
  FOREIGN KEY (tenant_id, contact_id) REFERENCES contacts(tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, channel_id) REFERENCES channels(tenant_id, id) ON DELETE CASCADE
);

CREATE TABLE contact_notes (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL,
  contact_id  uuid NOT NULL,
  author_membership_id uuid,
  body        text NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, contact_id) REFERENCES contacts(tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, author_membership_id) REFERENCES memberships(tenant_id, id)
);

CREATE TABLE conversations (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id        uuid NOT NULL,
  channel_id       uuid NOT NULL,
  contact_id       uuid NOT NULL,
  contact_identity_id uuid NOT NULL,
  status           conversation_status NOT NULL DEFAULT 'open',
  assigned_membership_id uuid,
  last_message_at  timestamptz,
  closed_at        timestamptz,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, channel_id) REFERENCES channels(tenant_id, id),
  FOREIGN KEY (tenant_id, contact_id) REFERENCES contacts(tenant_id, id),
  FOREIGN KEY (tenant_id, contact_identity_id) REFERENCES contact_identities(tenant_id, id),
  FOREIGN KEY (tenant_id, assigned_membership_id) REFERENCES memberships(tenant_id, id)
);
-- une seule conversation non close par identité de contact
CREATE UNIQUE INDEX conversations_one_open_uq
  ON conversations (tenant_id, contact_identity_id) WHERE status <> 'closed';
CREATE INDEX conversations_inbox_idx ON conversations (tenant_id, status, last_message_at DESC);

CREATE TABLE conversation_assignments (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid NOT NULL,
  conversation_id uuid NOT NULL,
  membership_id   uuid,                          -- NULL = désaffectation
  assigned_by     uuid,
  created_at      timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, conversation_id) REFERENCES conversations(tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, membership_id) REFERENCES memberships(tenant_id, id),
  FOREIGN KEY (tenant_id, assigned_by) REFERENCES memberships(tenant_id, id)
);

CREATE TABLE messages (
  id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id           uuid NOT NULL,
  conversation_id     uuid NOT NULL,
  channel_id          uuid NOT NULL,
  direction           message_direction NOT NULL,
  content_type        text NOT NULL DEFAULT 'text',
  body                text,
  status              message_status NOT NULL,
  provider_message_id text,                      -- conservé pour les messages sortants et entrants
  sender_membership_id uuid,                     -- NULL si contact ou bot
  is_bot              boolean NOT NULL DEFAULT false,
  error_code          text,
  error_detail        text,
  created_at          timestamptz NOT NULL DEFAULT now(),
  sent_at             timestamptz,
  delivered_at        timestamptz,
  read_at             timestamptz,
  UNIQUE (tenant_id, id),
  FOREIGN KEY (tenant_id, conversation_id) REFERENCES conversations(tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, channel_id) REFERENCES channels(tenant_id, id),
  FOREIGN KEY (tenant_id, sender_membership_id) REFERENCES memberships(tenant_id, id),
  CHECK (direction = 'outbound' OR status IN ('delivered','read'))  -- un message reçu est par nature délivré
);
CREATE UNIQUE INDEX messages_provider_uq
  ON messages (tenant_id, channel_id, provider_message_id) WHERE provider_message_id IS NOT NULL;
CREATE INDEX messages_conversation_idx ON messages (tenant_id, conversation_id, created_at);

CREATE TABLE message_attachments (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL,
  message_id uuid NOT NULL,
  mime_type  text NOT NULL,
  size_bytes bigint CHECK (size_bytes IS NULL OR size_bytes >= 0),
  storage_key text NOT NULL,                     -- clé R2, jamais d'URL signée persistée
  created_at timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, message_id) REFERENCES messages(tenant_id, id) ON DELETE CASCADE
);

-- Outbox transactionnelle : un envoi n'est "envoyé" qu'après réponse du fournisseur
CREATE TABLE outbox_events (
  id            uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id     uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  event_type    text NOT NULL,                   -- ex: 'message.send'
  aggregate_id  uuid NOT NULL,
  payload       jsonb NOT NULL,
  available_at  timestamptz NOT NULL DEFAULT now(),
  attempts      integer NOT NULL DEFAULT 0,
  processed_at  timestamptz,
  last_error    text,
  created_at    timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX outbox_pending_idx ON outbox_events (available_at) WHERE processed_at IS NULL;

-- ---------------------------------------------------------------------------
-- 7. Automatisation, catalogue, pipeline commercial
-- ---------------------------------------------------------------------------
CREATE TABLE automation_rules (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id  uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  name       text NOT NULL,
  enabled    boolean NOT NULL DEFAULT false,
  trigger    jsonb NOT NULL,
  conditions jsonb NOT NULL DEFAULT '[]'::jsonb,
  actions    jsonb NOT NULL,
  version    integer NOT NULL DEFAULT 1,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id)
);

CREATE TABLE automation_executions (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid NOT NULL,
  rule_id         uuid NOT NULL,
  conversation_id uuid,
  status          text NOT NULL CHECK (status IN ('running','succeeded','failed','skipped','loop_blocked')),
  detail          jsonb,
  started_at      timestamptz NOT NULL DEFAULT now(),
  finished_at     timestamptz,
  FOREIGN KEY (tenant_id, rule_id) REFERENCES automation_rules(tenant_id, id) ON DELETE CASCADE,
  FOREIGN KEY (tenant_id, conversation_id) REFERENCES conversations(tenant_id, id) ON DELETE SET NULL (conversation_id)
);

CREATE TABLE products (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  name        text NOT NULL,
  description text,
  price_minor bigint CHECK (price_minor IS NULL OR price_minor >= 0),
  currency    char(3) CHECK (currency IS NULL OR currency IN ('USD','CDF')),
  active      boolean NOT NULL DEFAULT true,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id),
  CHECK ((price_minor IS NULL) = (currency IS NULL))
);

CREATE TABLE pipeline_stages (
  id        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  name      text NOT NULL,
  position  integer NOT NULL,
  UNIQUE (tenant_id, id),
  UNIQUE (tenant_id, position)
);

CREATE TABLE deals (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL,
  contact_id  uuid NOT NULL,
  stage_id    uuid NOT NULL,
  title       text NOT NULL,
  amount_minor bigint CHECK (amount_minor IS NULL OR amount_minor >= 0),
  currency    char(3) CHECK (currency IS NULL OR currency IN ('USD','CDF')),
  status      deal_status NOT NULL DEFAULT 'open',
  owner_membership_id uuid,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, contact_id) REFERENCES contacts(tenant_id, id),
  FOREIGN KEY (tenant_id, stage_id) REFERENCES pipeline_stages(tenant_id, id),
  FOREIGN KEY (tenant_id, owner_membership_id) REFERENCES memberships(tenant_id, id)
);

CREATE TABLE social_posts (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id    uuid NOT NULL,
  channel_id   uuid NOT NULL,                    -- Page Facebook
  body         text,
  media_keys   text[] NOT NULL DEFAULT '{}',
  status       post_status NOT NULL DEFAULT 'draft',
  scheduled_at timestamptz,
  published_at timestamptz,
  provider_post_id text,
  last_error   text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (tenant_id, channel_id) REFERENCES channels(tenant_id, id)
);

-- ---------------------------------------------------------------------------
-- 8. Facturation (montants en unités entières, jamais de flottants)
-- ---------------------------------------------------------------------------
CREATE TABLE plans (
  code        text PRIMARY KEY,
  name        text NOT NULL,
  price_minor bigint NOT NULL CHECK (price_minor >= 0),
  currency    char(3) NOT NULL DEFAULT 'USD' CHECK (currency IN ('USD','CDF')),
  quotas      jsonb NOT NULL DEFAULT '{}'::jsonb,
  active      boolean NOT NULL DEFAULT true
);

CREATE TABLE subscriptions (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
  plan_code   text NOT NULL REFERENCES plans(code),
  status      subscription_status NOT NULL DEFAULT 'trialing',
  current_period_start timestamptz,
  current_period_end   timestamptz,
  created_at  timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, id)
);

CREATE TABLE invoices (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id       uuid NOT NULL,
  subscription_id uuid,
  number          text NOT NULL,
  status          invoice_status NOT NULL DEFAULT 'draft',
  currency        char(3) NOT NULL CHECK (currency IN ('USD','CDF')),
  amount_minor    bigint NOT NULL CHECK (amount_minor >= 0),
  fx_rate_to_usd  numeric(18,8),                 -- taux figé au moment de la facturation
  issued_at       timestamptz,
  paid_at         timestamptz,
  created_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (tenant_id, number),
  FOREIGN KEY (tenant_id, subscription_id) REFERENCES subscriptions(tenant_id, id)
);

-- ---------------------------------------------------------------------------
-- 9. Audit immuable
-- ---------------------------------------------------------------------------
CREATE TABLE audit_logs (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id   uuid REFERENCES tenants(id),
  actor_user_id uuid,
  action      text NOT NULL,
  target_type text,
  target_id   text,
  correlation_id text,
  metadata    jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at  timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX audit_logs_tenant_idx ON audit_logs (tenant_id, created_at DESC);

CREATE OR REPLACE FUNCTION app.forbid_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION '% is immutable', TG_TABLE_NAME; END $$;
CREATE TRIGGER audit_logs_immutable BEFORE UPDATE OR DELETE ON audit_logs
  FOR EACH ROW EXECUTE FUNCTION app.forbid_mutation();
CREATE TRIGGER audit_logs_no_truncate BEFORE TRUNCATE ON audit_logs
  FOR EACH STATEMENT EXECUTE FUNCTION app.forbid_mutation();

-- ---------------------------------------------------------------------------
-- 10. updated_at automatique
-- ---------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['tenants','users','channels','contacts','conversations','deals','automation_rules']
  LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE ON %I FOR EACH ROW EXECUTE FUNCTION app.touch_updated_at()', t||'_touch', t);
  END LOOP;
END $$;

-- ---------------------------------------------------------------------------
-- 11. Données de référence (avant l'activation de la RLS : le propriétaire y est soumis)
-- ---------------------------------------------------------------------------
INSERT INTO permissions (code, description) VALUES
  ('tenant.manage',          'Configurer l''entreprise'),
  ('members.manage',         'Gérer les membres et rôles'),
  ('channels.manage',        'Connecter et gérer les canaux'),
  ('conversations.read',     'Lire les conversations'),
  ('conversations.reply',    'Répondre aux conversations'),
  ('conversations.assign',   'Affecter les conversations'),
  ('contacts.read',          'Consulter les contacts'),
  ('contacts.write',         'Créer et modifier les contacts'),
  ('automations.manage',     'Gérer les automatisations'),
  ('social.publish',         'Créer et programmer des publications'),
  ('analytics.read',         'Consulter les rapports'),
  ('billing.manage',         'Gérer facturation et paiements');

INSERT INTO roles (code, name, is_system) VALUES
  ('company_admin', 'Administrateur entreprise', true),
  ('sales_manager', 'Responsable commercial',    true),
  ('sales_agent',   'Agent commercial',          true),
  ('analyst',       'Analyste',                  true),
  ('accountant',    'Comptable',                 true);

INSERT INTO role_permissions (role_id, permission_code)
SELECT r.id, p.code FROM roles r
JOIN (VALUES
  ('company_admin','tenant.manage'),('company_admin','members.manage'),('company_admin','channels.manage'),
  ('company_admin','conversations.read'),('company_admin','conversations.reply'),('company_admin','conversations.assign'),
  ('company_admin','contacts.read'),('company_admin','contacts.write'),('company_admin','automations.manage'),
  ('company_admin','social.publish'),('company_admin','analytics.read'),('company_admin','billing.manage'),
  ('sales_manager','conversations.read'),('sales_manager','conversations.reply'),('sales_manager','conversations.assign'),
  ('sales_manager','contacts.read'),('sales_manager','contacts.write'),('sales_manager','analytics.read'),
  ('sales_agent','conversations.read'),('sales_agent','conversations.reply'),
  ('sales_agent','contacts.read'),('sales_agent','contacts.write'),
  ('analyst','analytics.read'),('analyst','contacts.read'),
  ('accountant','billing.manage')
) AS p(role_code, code) ON p.role_code = r.code AND r.tenant_id IS NULL;

INSERT INTO plans (code, name, price_minor, currency, quotas) VALUES
  ('starter',  'Starter',  1500, 'USD', '{}'),   -- hypothèses à tester, quotas à définir
  ('business', 'Business', 3500, 'USD', '{}'),
  ('premium',  'Premium',  7500, 'USD', '{}');

-- ---------------------------------------------------------------------------
-- 12. Row Level Security (fail-closed : sans contexte tenant, 0 ligne)
-- ---------------------------------------------------------------------------
DO $$
DECLARE t text;
BEGIN
  -- Tables portant tenant_id NOT NULL : politique unique d'isolation
  FOREACH t IN ARRAY ARRAY[
    'memberships','membership_permission_overrides','channels','channel_credentials','channel_webhooks',
    'contacts','contact_identities','contact_notes','conversations','conversation_assignments',
    'messages','message_attachments','outbox_events','automation_rules','automation_executions',
    'products','pipeline_stages','deals','social_posts','subscriptions','invoices'
  ]
  LOOP
    EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('ALTER TABLE %I FORCE ROW LEVEL SECURITY', t);
    EXECUTE format($p$CREATE POLICY tenant_isolation ON %I FOR ALL TO eden_app, eden_worker
                      USING (tenant_id = app.current_tenant_id())
                      WITH CHECK (tenant_id = app.current_tenant_id())$p$, t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON %I TO eden_app, eden_worker', t);
  END LOOP;
END $$;

-- Résolution du tenant d'un webhook : lecture limitée à 5 colonnes, par le seul propriétaire de resolve_channel()
GRANT SELECT (id, tenant_id, provider, external_account_id, status) ON channels TO eden_resolver;
CREATE POLICY channels_resolve ON channels FOR SELECT TO eden_resolver USING (true);

-- tenants : un tenant ne voit que lui-même
ALTER TABLE tenants ENABLE ROW LEVEL SECURITY;
ALTER TABLE tenants FORCE ROW LEVEL SECURITY;
CREATE POLICY tenant_self ON tenants FOR ALL TO eden_app, eden_worker
  USING (id = app.current_tenant_id()) WITH CHECK (id = app.current_tenant_id());
GRANT SELECT, UPDATE ON tenants TO eden_app, eden_worker;

-- users : visibles si membres du tenant courant, ou soi-même
ALTER TABLE users ENABLE ROW LEVEL SECURITY;
ALTER TABLE users FORCE ROW LEVEL SECURITY;
CREATE POLICY users_visible ON users FOR SELECT TO eden_app, eden_worker
  USING (id = app.current_user_id()
         OR EXISTS (SELECT 1 FROM memberships m
                    WHERE m.user_id = users.id AND m.tenant_id = app.current_tenant_id()));
CREATE POLICY users_self_update ON users FOR UPDATE TO eden_app
  USING (id = app.current_user_id()) WITH CHECK (id = app.current_user_id());
GRANT SELECT, UPDATE ON users TO eden_app, eden_worker;
-- Création de comptes / gestion globale : via fonction SECURITY DEFINER ajoutée au Lot 1.

-- roles : système lisibles par tous, personnalisés limités au tenant
ALTER TABLE roles ENABLE ROW LEVEL SECURITY;
ALTER TABLE roles FORCE ROW LEVEL SECURITY;
CREATE POLICY roles_read ON roles FOR SELECT TO eden_app, eden_worker
  USING (tenant_id IS NULL OR tenant_id = app.current_tenant_id());
CREATE POLICY roles_write ON roles FOR ALL TO eden_app
  USING (tenant_id = app.current_tenant_id() AND NOT is_system)
  WITH CHECK (tenant_id = app.current_tenant_id() AND NOT is_system);
GRANT SELECT, INSERT, UPDATE, DELETE ON roles TO eden_app;
GRANT SELECT ON roles TO eden_worker;

ALTER TABLE role_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE role_permissions FORCE ROW LEVEL SECURITY;
CREATE POLICY role_permissions_read ON role_permissions FOR SELECT TO eden_app, eden_worker
  USING (EXISTS (SELECT 1 FROM roles r WHERE r.id = role_id
                 AND (r.tenant_id IS NULL OR r.tenant_id = app.current_tenant_id())));
CREATE POLICY role_permissions_write ON role_permissions FOR ALL TO eden_app
  USING (EXISTS (SELECT 1 FROM roles r WHERE r.id = role_id AND r.tenant_id = app.current_tenant_id()))
  WITH CHECK (EXISTS (SELECT 1 FROM roles r WHERE r.id = role_id AND r.tenant_id = app.current_tenant_id()));
GRANT SELECT, INSERT, UPDATE, DELETE ON role_permissions TO eden_app;
GRANT SELECT ON role_permissions TO eden_worker;

-- catalogues globaux : lecture seule
GRANT SELECT ON permissions, plans TO eden_app, eden_worker;

-- webhook_events : réception (ingest) avant résolution du tenant
ALTER TABLE webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE webhook_events FORCE ROW LEVEL SECURITY;
CREATE POLICY we_ingest ON webhook_events FOR INSERT TO eden_ingest
  WITH CHECK (
    tenant_id IS NULL
    AND channel_id IS NULL
    AND status = 'received'
    AND attempts = 0
    AND last_error IS NULL
    AND processed_at IS NULL
  );
CREATE POLICY we_worker ON webhook_events FOR ALL TO eden_worker USING (true) WITH CHECK (true);
CREATE POLICY we_tenant_read ON webhook_events FOR SELECT TO eden_app
  USING (tenant_id = app.current_tenant_id());
REVOKE INSERT ON webhook_events FROM eden_ingest;
GRANT INSERT (provider, external_event_id, payload) ON webhook_events TO eden_ingest;
GRANT SELECT, UPDATE ON webhook_events TO eden_worker;
GRANT SELECT ON webhook_events TO eden_app;

-- audit_logs : insertion et lecture limitées au tenant ; jamais de mise à jour
ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_logs FORCE ROW LEVEL SECURITY;
CREATE POLICY audit_insert ON audit_logs FOR INSERT TO eden_app, eden_worker
  WITH CHECK (tenant_id IS NULL OR tenant_id = app.current_tenant_id());
CREATE POLICY audit_read ON audit_logs FOR SELECT TO eden_app
  USING (tenant_id = app.current_tenant_id());
GRANT INSERT ON audit_logs TO eden_app, eden_worker;
GRANT SELECT ON audit_logs TO eden_app;

-- Chaque migration enregistre sa version dans sa propre transaction (table créée par scripts/migrate.sh).
INSERT INTO schema_migrations (version) VALUES ('0001_init');

COMMIT;
