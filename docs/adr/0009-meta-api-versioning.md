# ADR-0009 — Version de la Graph API configurable
**Statut :** Accepted

La version est lue depuis `META_GRAPH_API_VERSION` et utilisée par un unique client HTTP (`packages/meta-sdk`). Aucune version écrite en dur ailleurs. La valeur réelle est confirmée dans le changelog officiel Meta à chaque intégration et avant chaque déploiement ; un test de contrat vérifie que le client lit bien la configuration.
