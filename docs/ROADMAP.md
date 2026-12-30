# Feuille de route

Durée indicative : 16 à 22 semaines pour une première version commercialisable, **sous réserve des délais d'accès et de validation Meta**. Estimations de travail, pas des engagements.

| Lot | Contenu | Durée | Critère de sortie |
|---|---|---|---|
| 0 | Cadrage et fondations | 1–2 sem. | Projet initialisé, documenté et reproductible |
| 1 | Authentification, multi-tenant, rôles, RLS, audit | 2 sem. | Tests démontrant qu'aucun tenant n'accède aux données d'un autre |
| 2 | Connecteurs Meta, webhooks, tokens | 3 sem. | Événements de test reçus et traités sur les trois canaux |
| 3 | Inbox | 3 sem. | Un agent traite une conversation de bout en bout |
| 4 | CRM | 2 sem. | Un prospect est créé, suivi, converti |
| 5 | Bot | 3 sem. | Un scénario s'exécute sans humain, reprise manuelle possible |
| 6 | Social et Analytics | 2 sem. | Données affichées vérifiables face aux fournisseurs |
| 7 | Billing, sécurité, lancement | 2–3 sem. | Une entreprise pilote s'inscrit, connecte, utilise et est facturée |

## Lot 0 — livrables et état

| Livrable | Fichier | État |
|---|---|---|
| Cahier des charges / PRD | `docs/product/PRD.md` | Rédigé |
| Architecture technique | `docs/architecture/ARCHITECTURE.md`, `META-INTEGRATION.md` | Rédigé |
| ADR | `docs/adr/` (9) | 8 Accepted, 1 Proposed (0008 infra) |
| Schéma PostgreSQL + RLS | `infrastructure/migrations/0001_init.sql`, `0002_lot0_security_hardening.sql` | Lot 0 validé ; migration 0003 ouvre le bootstrap d'identité |
| Stratégie de migration | `scripts/migrate.sh`, `CONTRIBUTING.md` | Testée (idempotente) |
| Tests d'isolation et privilèges | `tests/security/rls_isolation.sql`, `identity_bootstrap.sql` | 19 tests Lot 0 + tests AU-01/AU-02 en cours CI |
| CI | `.github/workflows/ci.yml` | Migration vierge et upgrade historique sous propriétaire non-superuser + tests bootstrap + RLS + verrou + idempotence |
| Conventions de code | `CONTRIBUTING.md`, `.editorconfig` | Rédigé |
| Environnements | `docker-compose.yml`, `.env.example`, `DEPLOYMENT.md` | Dev prêt ; staging/prod non créés |

## Lot 1 — en cours

- Branche dédiée : `feat/lot-1-auth-multitenant`, créée depuis le SHA de référence Lot 0 `245d447583b7c76f5a456fbfc2462c189d756295`.
- ADR-0005 accepté : Supabase Auth dédié à Eden Connect ; JWT asymétriques vérifiés via JWKS ; autorisations métier en PostgreSQL.
- Migration `0003_identity_bootstrap.sql` : rôle `eden_identity` NOLOGIN/NOBYPASSRLS, synchronisation de l'identité OIDC vérifiée, création atomique du tenant et adhésion owner.
- Les tests SQL AU-01/AU-02 sont intégrés à la CI ; résultat à confirmer sur le head de branche.
- API NestJS : validation JWT ES256/JWKS, synchronisation d'identité, création/liste/sélection des tenants, calcul des permissions effectives, invitations, acceptation, liste des membres, changement de rôle, désactivation et réactivation.
- Migrations `0004_api_runtime_role.sql` et `0005_list_my_tenants.sql` : rôle runtime dédié `eden_api` et lecture contrôlée des tenants de l'utilisateur.
- Migration `0006_member_invitations.sql` : jetons hashés, acceptation atomique par e-mail vérifié, RLS et audit.
- Tests SQL INV-01 à INV-11 : PASS — CI run #86 (`50535198355`).
- Tests HTTP d'intégration/IDOR : PASS — CI run #86 (`50535198355`) pour invitation/acceptation, permissions, IDOR, dernier administrateur, rôles, révocation/réactivation et JWT de base.
- Renforcement HTTP : PASS — CI run #97 (`50551439984`) : JWT expiré, issuer incorrect et kid JWKS inconnu rejetés ; acceptation concurrente du même jeton avec exactement un succès ; rôle `members.manage` sans `tenant.manage` incapable d'inviter ou promouvoir un administrateur.
- Le traitement d'un `kid` inconnu renvoie désormais 401 (jeton invalide) ; les timeouts JWKS restent des erreurs 503 (indisponibilité temporaire).
- Renforcement final : rotation JWKS à chaud et timeout JWKS validés — CI run #106 (`50551624177`). Les scénarios de révocation/réactivation concurrentes sont ajoutés au test HTTP ; résultat à confirmer sur le nouveau head.
- MFA/AAL2 : l'API exige `aal=aal2` pour chaque accès tenant-scoped d'un `company_admin` ; le test HTTP AAL1 refusé est inclus. Le fournisseur OIDC doit néanmoins être configuré pour imposer le second facteur. MFA du super administrateur Eden reste à intégrer.
- Resend est retenu et intégré via HTTPS : clé Sending Access, idempotency key stable, lien d'acceptation transmis dans le fragment URL, statut de livraison et révocation automatique si l'envoi échoue. La configuration réelle (clé, domaine expéditeur vérifié, URL front) reste requise.

## Actions requises avant le Lot 2
1. Créer l'application Meta et les actifs de test.
2. Trancher ADR-0008 (hébergement).

## Preuves de validation
| Lot | SHA | Tests exécutés | CI |
|---|---|---|---|
| 0 | `accd22f` (état initial) | DB-01 à DB-09 | Verte (run n°1) |
| 0 (audit) | `7cfe40a` | DB-01 à DB-19, installation vierge et upgrade depuis `0001` historique sous propriétaire non-superuser | CI run #24 — 2/2 PASS |

## Audit du Lot 0 (19 déc. 2026)
Trois défauts, invisibles tant que la CI migrait en superuser, corrigés : (1) la migration échouait sous un propriétaire non-superuser (données de référence insérées après l'activation de la RLS) ; (2) `resolve_channel()` ne renvoyait aucune ligne sous ce même propriétaire ; (3) un membre pouvait recevoir le rôle personnalisé d'un autre tenant. S'y ajoutent : `resolve_channel()` retiré à `eden_app`, colonne `signature_valid` supprimée (événements non signés jamais persistés).

## Compatibilité des migrations

La migration initiale `0001_init.sql` a déjà été utilisée avant l'audit. Les corrections ne reposent donc plus uniquement sur une modification de ce fichier : `0002_lot0_security_hardening.sql` applique les changements aux bases qui ont déjà enregistré `0001_init`. L'upgrade supprime les événements historiques dont la signature était invalide, puis retire l'ancien marqueur. Cette opération doit être précédée d'une sauvegarde et exécutée par le propriétaire des objets historiques ou un administrateur DB.

## Gouvernance avant fusion

La politique de protection de `main` est active via le ruleset `protect-main`. Toute fusion reste soumise à ses vérifications CI, à l'approbation requise et à la résolution des discussions.
