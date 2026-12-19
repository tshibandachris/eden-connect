# Eden Connect

Plateforme omnicanale de relation client et d'automatisation commerciale (Facebook, Messenger, WhatsApp) — éditeur : **Eden Devs Corp**. Marché initial : RDC (Kinshasa).

**État :** Lot 1 — première tranche API (authentification OIDC, synchronisation d'identité et création du premier tenant) en cours de validation. Le périmètre fonctionnel complet du Lot 1 reste à terminer.

## Démarrage rapide (base de données)

```bash
docker compose up -d postgres redis
bash scripts/migrate.sh                    # applique infrastructure/migrations/*.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f tests/security/rls_isolation.sql
```

## API NestJS (première tranche Lot 1)\n\n```bash\ncd apps/api\ncp .env.example .env  # renseigner les valeurs locales ; ne jamais committer .env\nnpm install\nnpm run build\nnpm start\n```\n\nRoutes protégées : `GET /v1/auth/me` synchronise l'identité OIDC vérifiée ; `GET /v1/tenants` liste les adhésions actives ; `POST /v1/tenants` crée le premier tenant et son adhésion administrateur ; `POST /v1/tenants/:tenantId/select` valide le tenant actif ; `GET /v1/tenants/:tenantId/permissions` calcule les permissions effectives. Le client doit transmettre le tenant choisi à chaque requête métier ; le serveur revalide l'adhésion et pose le contexte avec `SET LOCAL` dans la transaction. L'API utilise le rôle PostgreSQL `eden_api` et passe explicitement à `eden_app` dans chaque transaction.\n\n## Documentation

| Document | Contenu |
|---|---|
| [docs/product/PRD.md](docs/product/PRD.md) | Périmètre fonctionnel du MVP |
| [docs/architecture/ARCHITECTURE.md](docs/architecture/ARCHITECTURE.md) | Architecture et flux |
| [docs/adr/](docs/adr/README.md) | Décisions d'architecture |
| [docs/database/DATABASE.md](docs/database/DATABASE.md) | Modèle de données et règles |
| [docs/security/SECURITY.md](docs/security/SECURITY.md) | Politique de sécurité |
| [docs/architecture/META-INTEGRATION.md](docs/architecture/META-INTEGRATION.md) | Connecteurs Meta |
| [docs/TEST-PLAN.md](docs/TEST-PLAN.md) | Stratégie de tests et critères de validation |
| [docs/ROADMAP.md](docs/ROADMAP.md) | Lots et critères de sortie |
| [docs/deployment/DEPLOYMENT.md](docs/deployment/DEPLOYMENT.md) | Environnements et déploiement |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Branches, PR, conventions |

## Principes non négociables

1. Chaque donnée métier appartient à un `tenant_id`, protégée par RLS (fail-closed).
2. Aucun secret dans Git ; tokens Meta chiffrés, jamais exposés.
3. Un événement accepté n'est jamais perdu silencieusement ; aucun faux statut de livraison.
4. Aucun déploiement de production sans validation explicite.
