# ADR-0001 — Monolithe modulaire
**Statut :** Accepted

## Contexte
Équipe réduite, coûts d'exploitation à maîtriser, produit encore à valider commercialement.

## Décision
Un seul dépôt et un seul déploiement API NestJS découpé en modules à frontières explicites, plus un processus `worker` séparé (mêmes modules, point d'entrée différent) et un frontend Next.js. Pas de microservices.

## Conséquences
- Un module n'accède aux tables d'un autre module que via son service public, jamais par import de ses repositories.
- Les frontières sont vérifiées par lint (règles d'import) à partir du Lot 1.
- Extraction future possible d'un module (ex. connecteurs) si la charge le justifie ; ce n'est pas un objectif du MVP.
