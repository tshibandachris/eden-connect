# ADR-0002 — Multi-tenant par schéma partagé + Row Level Security
**Statut :** Accepted

## Contexte
Eden Connect centralise des conversations privées de plusieurs entreprises. Une fuite inter-tenant est le risque n°1.

## Décision
- Un seul schéma ; chaque table métier porte `tenant_id NOT NULL`.
- **RLS activée et forcée** sur toutes les tables métier ; politique `tenant_id = app.current_tenant_id()`.
- Le contexte est posé par le serveur, par transaction : `SELECT set_config('app.tenant_id', $1, true)` (équivalent `SET LOCAL`). Jamais depuis un en-tête ou un paramètre client sans validation d'appartenance (membership).
- **Fail-closed** : sans contexte, `current_tenant_id()` vaut NULL et aucune ligne n'est visible.
- **Clés étrangères composites** `(tenant_id, id)` : une association entre objets de deux tenants est rejetée par la base, même si la RLS était contournée par erreur.
- Trois rôles applicatifs `NOBYPASSRLS` : `eden_app` (API), `eden_worker` (workers), `eden_ingest` (réception webhooks, insertion seule). Le rôle propriétaire (migrations) n'est jamais utilisé à l'exécution.
- Tables globales par nature : `users`, `permissions`, `plans`, rôles système. `users` est elle-même protégée par RLS.

## Conséquences
- Chaque requête métier s'exécute dans une transaction qui pose le contexte (intercepteur NestJS + wrapper de transaction).
- Un pooler en mode transaction est compatible (le contexte est local à la transaction) ; le mode session est à proscrire sans réinitialisation.
- Tests obligatoires : `tests/security/rls_isolation.sql`, exécuté en CI à chaque PR.
