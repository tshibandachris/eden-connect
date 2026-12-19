# Correctifs de sécurité Lot 0

Cette migration additive corrige les frontières identifiées lors de l'audit statique.

- **EC-SEC-001** : un trigger refuse l'affectation d'un rôle personnalisé appartenant à un autre tenant. Les rôles système (tenant_id NULL) restent partageables.
- **EC-SEC-002** : la résolution des canaux utilise un rôle NOLOGIN NOBYPASSRLS dédié, limité aux colonnes nécessaires, avec search_path fixe.
- **EC-SEC-003** : eden_ingest ne peut insérer que des événements non résolus, sans tenant ni canal, au statut initial, non traités et avec signature validée.
- **EC-SEC-004** : l'accès transversal du worker aux événements reste un privilège système explicite. Les colonnes modifiables sont limitées aux champs de traitement/résolution.

Le runner garde un verrou advisory de session PostgreSQL dans une unique connexion psql pendant le contrôle et l'exécution des migrations. Les migrations restent atomiques.

Les tests de régression sont dans tests/security/lot0_regressions.sql. La CI applique les migrations avec un rôle propriétaire non-superuser et exécute les tests RLS avec un superuser uniquement pour le seed et les assertions administratives.
