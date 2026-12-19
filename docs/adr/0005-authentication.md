# ADR-0005 — Authentification OIDC et autorisations métier
**Statut :** Accepted

## Décision
- **Supabase Auth** est le fournisseur d'identité OIDC dédié à Eden Connect. Il est utilisé pour l'authentification ; les identités sont synchronisées dans `public.users` à partir du `sub` OIDC.
- Le backend NestJS vérifie les JWT avec les clés publiques JWKS du projet, en autorisant explicitement ES256 et en validant signature, `iss`, `aud`, `exp`, `nbf` si présent, `sub` et `email_verified=true`. Aucun secret partagé HS256 n'est accepté en production.
- Le projet Supabase doit être dédié à Eden Connect, distinct des autres produits Eden. Son URL et son issuer sont configurés par variables d'environnement ; aucun identifiant de projet n'est codé en dur.
- Les **autorisations métier restent dans PostgreSQL** (`memberships`, `roles`, `permissions`, `membership_permission_overrides`) et sont recalculées depuis la base ; les rôles et permissions ne sont pas considérés fiables lorsqu'ils proviennent de claims contrôlés par l'utilisateur.
- Le tenant actif est choisi par l'utilisateur parmi ses memberships. Le serveur vérifie le statut du tenant et l'adhésion active avant de poser `app.tenant_id` dans la transaction. Aucun tenant n'est accepté depuis un claim JWT ou un payload non vérifié.
- Les fonctions de bootstrap d'identité sont détenues par `eden_identity`, rôle `NOLOGIN NOBYPASSRLS`, et accessibles uniquement à `eden_app` par EXECUTE. Aucun INSERT direct de l'application dans `users`, `tenants` ou `memberships` n'est accordé.
- MFA obligatoire pour `company_admin` et le super administrateur Eden ; son application opérationnelle sera finalisée avant le pilote.

## Conséquences
- L'API doit valider l'identité avant toute opération métier et synchroniser uniquement une adresse e-mail vérifiée.
- Les opérations métier sont exécutées dans une transaction PostgreSQL qui pose le contexte utilisateur et tenant avec `SET LOCAL` / `set_config(..., true)`.
- La révocation d'une adhésion doit être vérifiée en base et prend effet sans attendre l'expiration du JWT.
- Les clés JWKS sont mises en cache avec une durée bornée et une stratégie de rafraîchissement pour la rotation.
- L'URL du projet Supabase dédié et les secrets d'envoi d'e-mails restent des paramètres d'environnement ; ils ne sont pas committés.
