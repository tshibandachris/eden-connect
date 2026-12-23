# Plan de tests et critères de validation

Un lot est validé sur **preuves** (SHA, fichiers modifiés, tests exécutés, résultat CI), pas sur une CI verte seule.

## Seuils de qualité avant commercialisation
- Zéro vulnérabilité critique ou élevée non corrigée.
- Zéro fuite inter-tenant dans les tests.
- Tous les scénarios E2E critiques réussis.
- Aucune perte silencieuse d'événement accepté.
- Aucun faux statut de livraison.
- Restauration de sauvegarde démontrée.
- Procédures d'incident documentées.

## Catalogue des tests
| ID | Domaine | Test exigé | Lot | État |
|---|---|---|---|---|
| DB-01 | Multi-tenant | Sans contexte, 0 ligne visible | 0 | ✅ `rls_isolation.sql` T1 |
| DB-02 | Multi-tenant | Un tenant ne lit que ses données | 0 | ✅ T2, T6 |
| DB-03 | Multi-tenant | Écriture inter-tenant refusée | 0 | ✅ T3 |
| DB-04 | Multi-tenant | UPDATE/DELETE inter-tenant sans effet | 0 | ✅ T4 |
| DB-05 | Multi-tenant | FK composites refusent les associations inter-tenant | 0 | ✅ T5 |
| DB-06 | Audit | `audit_logs` immuable | 0 | ✅ T7 |
| DB-07 | Webhooks | Tenant résolu depuis le canal, pas le payload | 0 | ✅ T8 |
| DB-08 | Webhooks | Doublon d'événement rejeté ; `eden_ingest` sans accès métier | 0 | ✅ T9 |
| DB-09 | Migrations | Runner idempotent, numérotation valide et verrou concurrent | 0 | ✅ CI run #24 |
| DB-10 | Autorisations | Une table temporaire `roles` ne contourne pas le trigger membership | 0 | ✅ T12 |
| DB-11 | Webhooks | `eden_ingest` ne peut pas imposer un tenant/canal | 0 | ✅ T13 |
| DB-12 | Webhooks | `eden_ingest` ne peut pas résoudre les canaux | 0 | ✅ T14 |
| DB-13 | Webhooks | Une table temporaire `channels` ne détourne pas `resolve_channel()` | 0 | ✅ T15 |
| DB-14 | Rôles DB | Les rôles techniques sont NOLOGIN et NOBYPASSRLS | 0 | ✅ T16 |
| DB-15 | Résolution | `resolve_channel()` appartient à `eden_resolver`, seul `eden_worker` peut l'exécuter et le resolver ne lit que 5 colonnes | 0 | ✅ T17 |
| DB-16 | Webhooks | `eden_ingest` ne peut écrire les colonnes de routage/état ; ancienne colonne de signature absente | 0 | ✅ T18 |
| DB-17 | Migrations | Une base ayant déjà appliqué l'ancienne `0001` reçoit `0002` sous propriétaire non-superuser ; les événements historiquement non validés sont purgés | 0 | ✅ CI run #23 et #24 |
| AU-01 | Auth | Synchronisation du sujet OIDC, e-mail vérifié, création du tenant et adhésion propriétaire atomiques | 1 | PASS — CI #106 |
| AU-02 | Auth | E-mail non vérifié et insertion directe dans users refusés | 1 | PASS — CI #106 |
| INV-01 | Invitations | Rôle système disponible pour une invitation | 1 | PASS — CI #86 |
| INV-02 | Invitations | Acceptation d'une invitation retourne un tenant et un membership | 1 | PASS — CI #86 |
| INV-03 | Membres | Membership actif avec rôle prévu après acceptation | 1 | PASS — CI #86 |
| INV-04 | Invitations | Invitation marquée comme consommée | 1 | PASS — CI #86 |
| INV-05 | Audit | Acceptation d'invitation auditée | 1 | PASS — CI #86 |
| INV-06 | Sécurité | Rejeu du jeton refusé | 1 | PASS — CI #86 |
| INV-07 | Sécurité | Adresse différente de l'e-mail invité refusée | 1 | PASS — CI #86 |
| INV-08 | Sécurité | Invitation révoquée refusée | 1 | PASS — CI #86 |
| INV-09 | RLS | Table des invitations sans contexte invisible et écriture inter-tenant refusée | 1 | PASS — CI #86 |
| INV-10 | Rôles | Acceptation avec rôle personnalisé du tenant | 1 | PASS — CI #86 |
| INV-11 | Invitations | Invitation expirée refusée | 1 | PASS — CI #86 |
| MEM-01 | API | Contrôle members.manage sur lecture et gestion des membres | 1 | PASS — CI #86 |
| MEM-02 | API | company_admin exige tenant.manage ; dernier admin protégé | 1 | dernier admin PASS — CI #86 ; test d'attribution elevated restant |
| MT-01 | Multi-tenant (API) | Aucun accès croisé via l'API (IDOR) sur chaque route | 1+ | à faire |
| HTTP-01 | API | Création invitation, acceptation OIDC et liste membres via HTTP | 1 | PASS — CI #86 |
| HTTP-02 | API | members.manage requis pour lister/inviter | 1 | PASS — CI #86 |
| HTTP-03 | API | IDOR : un utilisateur ne peut pas lire les membres d'un autre tenant | 1 | PASS — CI #86 |
| HTTP-04 | API | Dernier admin protégé contre rétrogradation et auto-révocation | 1 | PASS — CI #86 |
| HTTP-05 | Auth | E-mail non vérifié et audience JWT incorrecte rejetés via HTTP | 1 | PASS — CI #86 |
| HTTP-06 | Membres | Changement de rôle, désactivation et réactivation via HTTP | 1 | PASS — CI #86 |
| HTTP-07 | Auth | JWT expiré, issuer incorrect et kid JWKS inconnu rejetés en 401 | 1 | PASS — CI #97 |
| HTTP-08 | Invitations | Deux acceptations concurrentes du même jeton : exactement une réussit | 1 | PASS — CI #97 |
| HTTP-09 | RBAC | members.manage sans tenant.manage ne peut inviter/promouvoir un rôle élevé | 1 | PASS — CI #97 |
| HTTP-10 | Auth | Rotation JWKS à chaud : nouvelle clé/kid acceptée après rafraîchissement | 1 | en CI |
| HTTP-11 | Auth | Timeout du fournisseur JWKS : réponse 503, pas de faux 401 | 1 | PASS — CI #106 |
| HTTP-12 | Membres | Deux révocations simultanées du même membership : une seule transition effective | 1 | ajouté, CI à confirmer |
| HTTP-13 | Membres | Deux réactivations simultanées du même membership : une seule transition effective | 1 | ajouté, CI à confirmer |
| ME-01 | Meta | Token invalide, expiré, révoqué → canal en erreur | 2 | à faire |
| WH-01 | Webhooks | Signature invalide rejetée ; doublons ; rejeux ; corps volumineux | 2 | à faire |
| MS-01 | Messagerie | Réception, envoi, échec, statuts sans faux positif | 3 | à faire |
| QU-01 | Files | Retry, saturation, reprise après arrêt Redis | 3 | à faire |
| CR-01 | CRM | Doublons, permissions, historique | 4 | à faire |
| AT-01 | Automatisation | Boucles bloquées, erreurs, reprise humaine | 5 | à faire |
| BI-01 | Billing | Quotas, dépassements, suspension/réactivation | 7 | à faire |
| SE-01 | Sécurité | Injection, IDOR, fuite de données, dépendances | 7 | à faire |
| PE-01 | Performance | Charge concurrente | 7 | à faire |
| OP-01 | Exploitation | Sauvegarde **et restauration** démontrées | 7 | à faire |

## Règle d'évolution
Toute nouvelle table métier ajoute ses cas au test d'isolation. Toute régression d'isolation bloque la fusion.

| MAIL-01 | Invitations | Envoi Resend simulé, jeton absent de la réponse API, ID fournisseur et statut sent persistés | 1 | CI à confirmer |
