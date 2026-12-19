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
| ADR | `docs/adr/` (9) | 7 Accepted, 2 Proposed (0005 auth, 0008 infra) |
| Schéma PostgreSQL initial + RLS | `infrastructure/migrations/0001_init.sql` | Appliqué et testé sur PostgreSQL 16 (local) |
| Stratégie de migration | `scripts/migrate.sh`, `CONTRIBUTING.md` | Testée (idempotente) |
| Tests d'isolation | `tests/security/rls_isolation.sql` | 11 groupes passent, y compris sous un propriétaire non-superuser ; tests de mutation échouent comme attendu |
| CI de base | `.github/workflows/ci.yml` | Verte (run n°1) ; renforcée pour migrer avec un propriétaire non-superuser |
| Conventions de code | `CONTRIBUTING.md`, `.editorconfig` | Rédigé |
| Environnements | `docker-compose.yml`, `.env.example`, `DEPLOYMENT.md` | Dev prêt ; staging/prod non créés |

## Actions requises de la direction avant le Lot 2 (délais externes)
1. Créer l'application Meta et les actifs de test.
2. Trancher ADR-0005 (fournisseur OIDC) et ADR-0008 (hébergement).

## Preuves de validation
| Lot | SHA | Tests exécutés | CI |
|---|---|---|---|
| 0 | `accd22f` (état initial) | DB-01 à DB-09 | Verte (run n°1) |
| 0 (audit) | voir PR de correction | DB-01 à DB-11, migration sous propriétaire non-superuser | à constater sur la PR |

## Audit du Lot 0 (19 déc. 2026)
Trois défauts, invisibles tant que la CI migrait en superuser, corrigés : (1) la migration échouait sous un propriétaire non-superuser (données de référence insérées après l'activation de la RLS) ; (2) `resolve_channel()` ne renvoyait aucune ligne sous ce même propriétaire ; (3) un membre pouvait recevoir le rôle personnalisé d'un autre tenant. S'y ajoutent : `resolve_channel()` retiré à `eden_app`, colonne `signature_valid` supprimée (événements non signés jamais persistés).
