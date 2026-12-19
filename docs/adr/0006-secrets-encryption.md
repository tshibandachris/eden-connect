# ADR-0006 — Chiffrement des tokens de canaux
**Statut :** Accepted

## Décision
Les tokens Meta sont chiffrés au niveau applicatif (AES-256-GCM, nonce unique par valeur) avant écriture dans `channel_credentials.ciphertext`. La clé est fournie par l'environnement (puis KMS si disponible) et identifiée par `key_id` pour permettre la **rotation**. Les tokens ne sont jamais renvoyés par l'API, jamais journalisés, et le frontend n'en a jamais connaissance.

## Conséquences
- Rotation = rechiffrement progressif piloté par `key_id`.
- Révocation = `revoked_at` + statut du canal `revoked`.
- Les journaux appliquent une liste de champs masqués (`token`, `access_token`, `authorization`, `app_secret`).
