# Intégration Meta

## Canaux
| Capacité | Facebook (Page) | Messenger | WhatsApp Cloud API |
|---|---|---|---|
| Publication | Oui | Non | Non |
| Messages privés | Selon fonctionnalité | Oui | Oui |
| Webhooks | Oui | Oui | Oui |
| Statuts livré/lu | — | Si fourni par la plateforme | Si fourni par la plateforme |

Les capacités réelles sont stockées dans `channels.capabilities` et pilotent l'interface. Ce tableau est indicatif : **vérifier dans la documentation officielle** avant chaque implémentation.

## Prérequis externes (à lancer tôt, ils conditionnent le calendrier)
1. Créer l'application Eden Connect dans Meta for Developers.
2. Disposer d'actifs professionnels de test (portefeuille professionnel, Page, compte WhatsApp Business, numéro dédié).
3. Préparer démonstrations et justificatifs pour l'App Review et l'accès avancé ; les examinateurs doivent pouvoir tester chaque fonctionnalité demandée.

## Règles d'implémentation
- Version de l'API : `META_GRAPH_API_VERSION` uniquement (ADR-0009).
- Signature : HMAC-SHA256 du **corps brut** avec le secret de l'application ; comparaison à temps constant.
- Souscription : challenge avec `META_WEBHOOK_VERIFY_TOKEN`.
- Rejeux : déduplication par identifiant d'événement, sinon empreinte du corps.
- Fenêtres et modèles de messages WhatsApp, limites de débit, codes d'erreur : encapsulés dans le provider, jamais dans le code métier.
- Coûts de conversation WhatsApp : suivis par tenant (module de consommation) et séparés de l'abonnement.

## Documentation officielle
Graph API · Messenger Platform · WhatsApp Business Platform · Meta App Review (developers.facebook.com).
