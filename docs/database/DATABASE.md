# Modèle de données

Source de vérité : `infrastructure/migrations/`. Ce document décrit les règles ; le SQL fait foi.

## Règles
1. Toute table métier porte `tenant_id NOT NULL` ; RLS activée **et forcée** (ADR-0002).
2. Toute référence entre tables métier est une **FK composite** `(tenant_id, id)`.
3. Événements entrants idempotents : `UNIQUE (provider, external_event_id)`.
4. Messages sortants : `provider_message_id` conservé ; unicité `(tenant_id, channel_id, provider_message_id)`.
5. `audit_logs` immuable (triggers + aucun droit UPDATE/DELETE).
6. Montants en `bigint` + devise ; taux figé sur la facture (ADR-0007).
7. Un compte externe (`provider`, `external_account_id`) n'appartient qu'à un tenant.
8. Une seule conversation non close par identité de contact.
9. `memberships.role_id` : rôle système ou rôle du même tenant, garanti par le déclencheur `memberships_role_check` (une FK composite est impossible car les rôles système ont `tenant_id` NULL).
10. Les migrations s'exécutent avec un propriétaire **non-superuser** (la CI le vérifie) ; les données de référence sont insérées avant l'activation de la RLS.

## Migrations
- `0001_init.sql` : schéma initial.
- `0002_lot0_security_hardening.sql` : correctifs rétrocompatibles pour les bases ayant déjà enregistré `0001_init` (trigger d'appartenance, ingestion limitée, rôle resolver dédié, suppression des événements historiquement non signés).
- `0003_identity_bootstrap.sql` : fonctions sécurisées de synchronisation OIDC et de création du premier tenant.
- `0004_api_runtime_role.sql` : rôle de connexion `eden_api` sans héritage implicite ni bypass RLS.
- `0005_list_my_tenants.sql` : fonction de lecture des seuls tenants actifs de l'identité synchronisée.
- `0006_member_invitations.sql` : invitations à jeton hashé, acceptation atomique liée à l'e-mail OIDC vérifié, policies RLS et audit.
- `0007_resend_invitation_delivery.sql` : suivi de livraison des invitations ; ajoute `delivery_status` (`pending`, `sent`, `failed`), `provider_message_id` et `email_sent_at`, avec la contrainte `tenant_invitations_delivery_consistency` qui impose la cohérence entre le statut et les métadonnées d'envoi.
- Une base existante doit exécuter `0002` avec le propriétaire des objets historiques ou un administrateur DB ; vérifier les droits et sauvegarder avant application.

## Tables (migration 0001)
- **Identité :** `tenants`, `users`, `memberships`, `tenant_invitations`, `roles`, `permissions`, `role_permissions`, `membership_permission_overrides`
- **Canaux :** `channels`, `channel_credentials`, `channel_webhooks`, `webhook_events`
- **Messagerie :** `contacts`, `contact_identities`, `contact_notes`, `conversations`, `conversation_assignments`, `messages`, `message_attachments`, `outbox_events`
- **Commercial :** `automation_rules`, `automation_executions`, `products`, `pipeline_stages`, `deals`, `social_posts`
- **Plateforme :** `plans`, `subscriptions`, `invoices`, `audit_logs`

## Rôles base de données
| Rôle | Usage | Particularités |
|---|---|---|
| propriétaire / `eden_migrator` | migrations | jamais utilisé à l'exécution |
| `eden_app` | API | NOBYPASSRLS, contexte tenant obligatoire |
| `eden_worker` | workers | NOBYPASSRLS ; lit `webhook_events` de **tous** les tenants (exposition assumée, à surveiller), puis pose le contexte du tenant résolu |
| `eden_ingest` | réception des webhooks | INSERT limité à `provider`, `external_event_id`, `payload` ; `tenant_id` et `channel_id` restent NULL ; aucun accès métier ni droit de résolution |
| `eden_resolver` | propriétaire de `resolve_channel()` | NOLOGIN/NOBYPASSRLS ; SELECT sur 5 colonnes de `channels` via une politique dédiée ; seul `eden_worker` exécute la fonction ; la RLS forcée s'applique aussi au propriétaire `SECURITY DEFINER` |

## Limites connues du schéma initial (à traiter dans les lots indiqués)
- Partitionnement de `messages` / `webhook_events` : à évaluer selon la volumétrie (Lot 3+).
- Création de comptes et administration globale (`users`, super admin) : fonctions `SECURITY DEFINER` au Lot 1.
- Recherche plein texte des messages et détection de doublons avancée : Lots 3 et 4.
- Quotas et consommation par tenant : tables de compteurs au Lot 7.

### Livraison des invitations (migration 0007)

Les invitations conservent uniquement le hash SHA-256 du jeton. La migration ajoute :
- `delivery_status`, non NULL, avec la valeur initiale `pending` et les valeurs autorisées `pending`, `sent` ou `failed` ;
- `provider_message_id`, qui conserve l'identifiant du message retourné par le fournisseur d'e-mail ;
- `email_sent_at`, qui conserve l'horodatage de l'envoi confirmé.

La contrainte `tenant_invitations_delivery_consistency` exige que les invitations `sent` aient un identifiant fournisseur et un horodatage ; pour les états `pending` et `failed`, ces deux champs doivent être NULL. En cas d'échec d'envoi, l'application marque l'invitation `failed` et la révoque. Le jeton en clair n'est pas renvoyé par l'API et n'est pas stocké dans la base.
