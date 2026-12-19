# Contribuer

## Branches
`main` (protection GitHub à vérifier/activer) · `develop` · `feature/*` · `fix/*` · `release/*`. Aucun commit direct sur `main`.

## Pull Requests
- PR obligatoire, CI verte obligatoire, au moins une revue.\n- La politique attendue ne prouve pas que GitHub l'applique : vérifier les règles effectives dans les paramètres du dépôt avant toute fusion. Ne jamais considérer `main` protégée sur la seule base de ce document.
- Toute PR touchant `infrastructure/migrations/`, l'authentification, les webhooks ou les secrets exige une **revue de sécurité**.
- La PR décrit : objectif, fichiers modifiés, tests exécutés et résultat. Les preuves de validation d'un lot (SHA, tests, CI) sont consignées dans `docs/ROADMAP.md`.

## Migrations
- Fichiers `NNNN_description.sql`, numérotés, **jamais modifiés après fusion** : on ajoute une nouvelle migration.
- Toute nouvelle table métier : `tenant_id NOT NULL`, FK composites `(tenant_id, id)`, RLS + politique, test d'isolation ajouté.

## Commits
Conventional Commits : `feat:`, `fix:`, `docs:`, `chore:`, `test:`, `refactor:`.

## Secrets
Jamais dans Git. Utiliser `.env` local (ignoré) et les variables d'environnement des plateformes. `.env.example` ne contient que des clés vides.

## Code (à partir du Lot 1)
TypeScript strict, ESLint + Prettier, frontières de modules vérifiées par lint, DTO validés à l'entrée de chaque route.
