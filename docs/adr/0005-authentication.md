# ADR-0005 — Authentification OIDC et autorisations métier
**Statut :** Proposed (à valider au démarrage du Lot 1)

## Décision proposée
- Fournisseur d'identité OIDC (Supabase Auth ou équivalent) pour l'authentification uniquement : le backend valide les JWT via JWKS (signature, `iss`, `aud`, `exp`).
- Les **autorisations métier restent dans PostgreSQL** (`memberships`, `roles`, `permissions`, `membership_permission_overrides`), pas dans les claims du JWT.
- Le tenant actif est choisi par l'utilisateur parmi ses memberships ; le serveur vérifie l'appartenance avant de poser le contexte RLS.
- Utiliser un **projet Supabase dédié à Eden Connect**, distinct de celui des autres produits Eden.
- MFA obligatoire pour `company_admin` et le super administrateur Eden (à implémenter au Lot 1 ou 7).

## À trancher
Supabase Auth vs service OIDC auto-hébergé : coût, disponibilité depuis la RDC, localisation des données.
