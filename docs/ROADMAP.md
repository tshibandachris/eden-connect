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
| Schéma PostgreSQL + RLS | `infrastructure/migrations/0001_init.sql`, `0002_lot0_security_hardening.sql` | Initialisation + migration corrective rétrocompatible ; upgrade historique couvert par CI |
| Stratégie de migration | `scripts/migrate.sh`, `CONTRIBUTING.md` | Testée (idempotente) |
| Tests d'isolation et privilèges | `tests/security/rls_isolation.sql` | 19 scénarios ; rôles, resolver, ingestion et upgrade historique vérifiés en CI |
| CI | `.github/workflows/ci.yml` | Migration vierge et upgrade historique sous propriétaire non-superuser + RLS + verrou + idempotence ; `actions/checkout` épinglée par SHA |
| Conventions de code | `CONTRIBUTING.md`, `.editorconfig` | Rédigé |
| Environnements | `docker-compose.yml`, `.env.example`, `DEPLOYMENT.md` | Dev prêt ; staging/prod non créés |

## Actions requises de la direction avant le Lot 2 (délais externes)
1. Créer l'application Meta et les actifs de test.
2. Trancher ADR-0005 (fournisseur OIDC) et ADR-0008 (hébergement).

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

La politique de protection de `main` doit être vérifiée et activée dans les paramètres GitHub du dépôt. Le fichier `CONTRIBUTING.md` décrit une politique attendue, mais ne prouve pas son application effective. Cette vérification reste un préalable externe à la PR.