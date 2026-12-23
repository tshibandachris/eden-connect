-- Eden Connect — migration 0007 : suivi de livraison des invitations
BEGIN;

ALTER TABLE public.tenant_invitations
  ADD COLUMN delivery_status text NOT NULL DEFAULT 'pending'
    CHECK (delivery_status IN ('pending', 'sent', 'failed')),
  ADD COLUMN provider_message_id text,
  ADD COLUMN email_sent_at timestamptz;

ALTER TABLE public.tenant_invitations
  ADD CONSTRAINT tenant_invitations_delivery_consistency
  CHECK (
    (delivery_status = 'sent' AND provider_message_id IS NOT NULL AND email_sent_at IS NOT NULL)
    OR (delivery_status IN ('pending', 'failed') AND provider_message_id IS NULL AND email_sent_at IS NULL)
  );

INSERT INTO public.schema_migrations (version)
VALUES ('0007_resend_invitation_delivery')
ON CONFLICT (version) DO NOTHING;

COMMIT;
