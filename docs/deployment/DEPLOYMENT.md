# Déploiement

Environnements : **development** (local, docker compose) · **staging** (applications Meta de test, données fictives) · **production** (données clients).

Règles : aucun secret dans Git · variables par environnement (`.env.example`) · migrations appliquées par le rôle propriétaire avant la mise en ligne de l'API · aucun déploiement en production sans validation explicite · sauvegardes avec **restauration démontrée** avant la première donnée client.

Infrastructure cible : voir ADR-0008 (Proposed). Redis doit être persistant avec politique `noeviction` (la file ne doit pas évincer de jobs).
