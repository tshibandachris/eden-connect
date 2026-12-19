# Architecture

## Vue d'ensemble
```
Canaux (Facebook · Messenger · WhatsApp)
        │ webhooks / API
┌───────▼─────────────────────────────────────────────────┐
│ apps/api (NestJS)         apps/worker (NestJS+BullMQ)│
│  webhooks · auth · REST    webhook-processor          │
│  conversations · crm       message-dispatcher         │
│  automation · social       automation-runner          │
│  analytics · billing       analytics-processor        │
└───────┬───────────────┬───────────────┬─────────────┘
   PostgreSQL (RLS)   Redis/BullMQ   Cloudflare R2
        ▲
   apps/web (Next.js) — Inbox · CRM · Bot · Social · Analytics · Admin
```

## Modules du cœur
Identity & Tenancy · Channel Registry · Messaging Engine · Conversation Manager · Contact & CRM · Automation Engine · Social Publisher · Analytics & Reporting · Billing & Subscription · Audit & Security.

## Structure du dépôt cible (créée au Lot 1)
`apps/{api,worker,web}` · `packages/{database,contracts,meta-sdk,shared,config}` · `infrastructure/{migrations,docker,deployment}` · `docs/` · `tests/{integration,e2e,security}`.

## Flux entrant
Webhook → vérification signature (corps brut) → `webhook_events` (idempotent) → BullMQ → normalisation → résolution du tenant par le canal enregistré → contact/conversation → automatisation → notification agent.

## Flux sortant
Agent/Bot → permissions → règles du canal → message `queued` + `outbox_events` (même transaction) → BullMQ → provider → `sent` sur réponse fournisseur → `delivered`/`read` sur événement fournisseur (si le canal les fournit) ; sinon `failed` avec cause.

## Propriétés de fiabilité
Idempotence à l'entrée · outbox à la sortie · retries bornés avec backoff · échec permanent visible · aucune fausse confirmation lorsque PostgreSQL est indisponible · identifiant de corrélation propagé du webhook à l'audit.

## Frontières
Le code métier ne dépend jamais des types Meta (ADR-0003). Un module n'accède aux tables d'un autre que par son service public (ADR-0001).
