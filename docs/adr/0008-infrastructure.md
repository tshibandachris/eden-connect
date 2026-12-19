# ADR-0008 — Infrastructure initiale
**Statut :** Proposed (à confirmer avant le Lot 7, et avant tout hébergement de données clients)

## Proposition
Render (API, worker, web), PostgreSQL géré, Redis, Cloudflare (DNS, CDN, R2), GitHub Actions. Trois environnements : development, staging (applications Meta de test), production.

## À vérifier avant décision
Coûts réels et limites des offres, localisation des données, politique de sauvegarde et **restauration testée**, latence depuis Kinshasa, persistance et politique d'éviction de Redis (la file ne doit pas évincer des jobs).
