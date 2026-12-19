# ADR-0004 — Ingestion des webhooks et outbox
**Statut :** Accepted

## Décision
Réception (synchrone, rapide) :
1. Conserver le **corps brut**, vérifier la signature (HMAC-SHA256 avec le secret de l'application) puis le challenge de souscription. Un événement à signature invalide est rejeté (401) et **jamais persisté** (seulement compté en métrique) : sinon un tiers pourrait « réserver » un identifiant d'événement et faire rejeter le vrai comme doublon.
2. Insérer dans `webhook_events` via le rôle `eden_ingest`, limité aux colonnes `provider`, `external_event_id` et `payload` ; la ligne reste non résolue (`tenant_id` et `channel_id` NULL) ; contrainte unique `(provider, external_event_id)` pour l'idempotence.
3. Répondre 200 puis publier le traitement sur BullMQ.

Traitement (asynchrone, worker) : normalisation, **résolution du tenant par `app.resolve_channel()` exécutée par `eden_worker` uniquement** (jamais depuis le payload), pose du contexte RLS, création contact/conversation/message, règles d'automatisation, notification.

Envoi sortant : le message est créé en `queued` et un `outbox_events` est écrit **dans la même transaction**. Un relais publie vers BullMQ. Le statut passe à `sent` uniquement sur réponse du fournisseur ; `delivered` et `read` uniquement sur événement fournisseur.

## Conséquences
- Redis indisponible : aucune perte (la vérité est en PostgreSQL, le relais reprend).
- Réception, traitement et résultat métier sont trois états distincts (`webhook_event_status`).
- Retries bornés avec backoff ; erreur permanente = `failed` visible, pas de retry silencieux.
