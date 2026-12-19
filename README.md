# Eden Connect

Plateforme omnicanale de relation client et d'automatisation commerciale (Facebook, Messenger, WhatsApp) — éditeur : **Eden Devs Corp**. Marché initial : RDC (Kinshasa).

**État :** Lot 0 — cadrage et fondations. Aucun code applicatif ; le dépôt contient les spécifications, les ADR, le schéma PostgreSQL initial et la CI de validation.

## Démarrage rapide (base de données)

```bash
docker compose up -d postgres redis
bash scripts/migrate.sh                    # applique infrastructure/migrations/*.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f tests/security/rls_isolation.sql
```

## Documentation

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
