# Eden Connect

Plateforme omnicanale de relation client et d'automatisation commerciale (Facebook, Messenger, WhatsApp) — éditeur : **Eden Devs Corp**. Marché initial : RDC (Kinshasa).

**État :** Lot 1 — authentification OIDC, multi-tenant, invitations et gestion des membres en cours de validation. Le Lot 1 n'est pas terminé.

## Démarrage rapide (base de données)

```bash
docker compose up -d postgres redis
bash scripts/migrate.sh
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f tests/security/rls_isolation.sql
```

## API NestJS

```bash
cd apps/api
cp .env.example .env  # renseigner les valeurs locales ; ne jamais committer .env
npm install
npm run build
npm start
```

Toutes les routes sont protégées par JWT OIDC ES256/JWKS et exigent un e-mail vérifié.

| Méthode | Route | Fonction |
|---|---|---|
| GET | `/v1/auth/me` | Synchroniser/consulter l'identité |
| GET | `/v1/tenants` | Lister les tenants actifs |
| POST | `/v1/tenants` | Créer le premier tenant et son owner |
| POST | `/v1/tenants/:tenantId/select` | Vérifier l'adhésion et sélectionner un tenant |
| GET | `/v1/tenants/:tenantId/permissions` | Lire les permissions effectives |
| GET | `/v1/tenants/:tenantId/members` | Lister les membres (permission `members.manage`) |
| POST | `/v1/tenants/:tenantId/members/invitations` | Créer une invitation |
| GET | `/v1/tenants/:tenantId/members/invitations` | Lister les invitations sans jeton |
| DELETE | `/v1/tenants/:tenantId/members/invitations/:invitationId` | Révoquer une invitation |
| POST | `/v1/invitations/accept` | Accepter une invitation avec son jeton |
| PATCH | `/v1/tenants/:tenantId/members/:membershipId/role` | Changer le rôle |
| DELETE | `/v1/tenants/:tenantId/members/:membershipId` | Révoquer l'adhésion (désactivation) |
| POST | `/v1/tenants/:tenantId/members/:membershipId/reactivate` | Réactiver une adhésion désactivée |

La création d'une invitation génère un jeton aléatoire dont seule l'empreinte SHA-256 est stockée. L'API transmet le jeton au destinataire par e-mail via Resend, dans le fragment de l'URL d'acceptation ; le jeton n'est jamais renvoyé dans la réponse API ni dans les listes d'invitations. L'identifiant du message fournisseur et l'horodatage sont conservés après confirmation de soumission. Si l'envoi échoue, l'invitation est marquée `failed` et révoquée. La livraison réelle nécessite une clé Resend Sending Access, un domaine expéditeur vérifié et les variables `RESEND_API_KEY`, `RESEND_FROM_EMAIL` et `INVITATION_ACCEPT_URL` configurées hors de Git.

Chaque requête métier revalide l'adhésion et pose le contexte tenant avec `SET LOCAL` dans la transaction. Les opérations sensibles vérifient les permissions en base et écrivent un événement dans `audit_logs`. L'attribution du rôle `company_admin` exige aussi `tenant.manage`, et le dernier administrateur ne peut pas être rétrogradé ou désactivé.

L'API se connecte avec le rôle PostgreSQL `eden_api` puis passe explicitement à `eden_app` dans chaque transaction. La CI exécute aussi des tests HTTP contre PostgreSQL avec un vrai rôle runtime, un JWKS ES256 de test et des scénarios d'isolation/IDOR.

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
