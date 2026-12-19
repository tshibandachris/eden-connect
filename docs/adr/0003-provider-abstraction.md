# ADR-0003 — Cœur indépendant de Meta
**Statut :** Accepted

## Décision
Le cœur manipule des événements et messages **normalisés**. Chaque canal implémente `MessagingProvider` (`verifyWebhook`, `parseWebhook`, `sendText`, `sendMedia`, `getCapabilities`) dans `integrations/<provider>`. Le code métier n'importe jamais le SDK ou les types Meta.

## Conséquences
- Ajout d'Instagram ou Telegram = nouveau provider, sans toucher aux conversations ni au CRM.
- `getCapabilities()` pilote l'interface : on n'affiche un statut (livré, lu) ou une action que si le canal le supporte réellement.
- Les types normalisés vivent dans `packages/contracts`.
