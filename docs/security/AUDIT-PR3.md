# Audit de sécurité de la PR #3 (Lot 1) — 24 décembre 2026

**Périmètre :** tête `b4be8a59` (authentification JWT/JWKS, multi-tenant, rôles, invitations, migrations 0003 à 0007).
**Méthode :** lecture du code ; migrations et suites SQL sous propriétaire non-superuser ; build et tests HTTP ; scénarios d'attaque sur l'API réelle (JWKS simulé) ; `npm audit`. Environnement : PostgreSQL 19 bêta (la CI utilise la 16) — la CI fait foi.

## Constats corrigés dans cette branche
| # | Constat | Preuve avant | Correctif | Test |
|---|---|---|---|---|
| 1 | Un gestionnaire (rôle personnalisé avec `members.manage`) pouvait rétrograder ou désactiver un `company_admin` | HTTP 200 | `requireCanManageTarget()` + `app.membership_has_permission()` (migration 0008) | `authorization-hardening.test.mjs` |
| 2 | `eden_app` pouvait modifier `users.is_platform_admin`, `users.email`, `users.auth_subject`, `tenants.status`, `tenants.slug` | UPDATE accepté | Privilèges de colonnes (migration 0008) | `column_privileges.sql` (C1 à C4) |
| 3 | Dépendances : Nest ≤ 11.1.17 et chaîne Express vulnérables, aucun lockfile | 14 alertes (8 hautes) | Nest 11.2.12 (publiée depuis plus de 14 jours), `package-lock.json`, `npm ci`, `npm audit --omit=dev --audit-level=high` en CI | CI |

## Constats ouverts (hors de cette branche)
- **Contexte forgeable** : tout SQL exécuté sous `eden_app` peut régler `app.tenant_id` / `app.user_id`. L'isolation repose sur l'intégrité du code API (requêtes paramétrées). À acter dans une ADR, avec lint contre le SQL brut.
- Connexion bloquée (HTTP 409) si l'e-mail est déjà pris par un autre sujet OIDC ; `ensure_identity` écrit à chaque requête ; HTTPS du JWKS exigé seulement si `NODE_ENV=production` .
- `eden_app` garde les droits `INSERT`/`DELETE` directs sur `memberships` (le contrôle repose sur l'API).

## Vérifié sans défaut
`alg=none`, audience, issuer et e-mail non vérifié refusés (401) ; IDOR inter-tenant refusé (403) ; auto-promotion et invitation `company_admin` par un non-admin refusées ; jeton d'invitation à usage unique et non transférable ; `company_admin` en `aal1` refusé ; corps de 2 Mo refusé (413).

## Traité dans la PR « MFA par permissions et limitation de débit »
- **MFA par permissions :** l'AAL2 est exigée dès qu'un membre détient `tenant.manage`, `members.manage`, `channels.manage` ou `billing.manage` (en plus du rôle `company_admin`). Un rôle personnalisé n'y échappe plus.
- **Limitation de débit :** quota par IP en mémoire, appliqué avant l'authentification (600 requêtes/minute en général, 60 sur les routes sensibles : création de tenant, invitation, acceptation), réponse 429 avec `Retry-After`. Limite assumée : compteur par instance, à remplacer par Redis au Lot 2.
- **Quotas métier (base de données, valables avec plusieurs instances) :** 50 invitations par tenant et par heure ; 10 tenants administrés par compte. Réglables par variables d'environnement (voir `apps/api/.env.example`).
- **Démarrage du serveur :** `main.ts` utilisait un `ValidationPipe` sans `class-validator` installé : **le serveur ne démarrait pas** (non détecté, les tests contournant `main.ts`). Le pipe, inutile car chaque contrôleur valide son corps, est retiré et un test démarre désormais le vrai `dist/main.js`.
- **En-têtes :** `X-Powered-By` masqué, `X-Content-Type-Options: nosniff`, en-têtes `RateLimit-*`.

