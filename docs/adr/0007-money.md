# ADR-0007 — Représentation monétaire
**Statut :** Accepted

Montants en **entiers (unités mineures)** : `bigint` + `currency` (`USD` ou `CDF`), jamais de flottants. USD = devise de référence. Le taux de change est **figé sur la facture** (`fx_rate_to_usd numeric(18,8)`) au moment de l'émission. Les coûts de messagerie facturés par Meta/fournisseurs sont suivis à part des abonnements Eden.
