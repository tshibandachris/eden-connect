# PRD — Eden Connect (MVP)

**Éditeur :** Eden Devs Corp · **Marché :** RDC (Kinshasa) · **Modèle :** SaaS multi-tenant + prestations (installation, chatbots spécifiques, intégrations, formation, support).

## Problème
Les échanges commerciaux des entreprises congolaises sont dispersés entre téléphones, Pages Facebook, comptes WhatsApp et employés.

## Objectifs MVP
Centraliser les conversations, gérer prospects et clients, automatiser les tâches répétitives, organiser le travail des commerciaux, mesurer la performance.

## Périmètre par module
| Code | Module | MVP |
|---|---|---|
| EC-01 | Inbox | Conversations Messenger/WhatsApp, affectation, historique, médias, recherche, transfert, clôture, notifications temps réel |
| EC-02 | CRM | Fiches, identités par canal, tags, notes, pipeline, détection de doublons |
| EC-03 | Bot | Règles déclencheur/condition/action, bienvenue, FAQ, catalogue, qualification, passage à un humain, journal d'exécution |
| EC-04 | Social | Connexion de Pages, publication, programmation, historique, statistiques disponibles |
| EC-05 | Analytics | Volumes, temps de réponse, prospects, conversions, performance agents, export CSV |
| EC-06 | Billing | Formules, quotas, factures, suspension/réactivation, suivi de consommation |

## Rôles
Super administrateur Eden, administrateur entreprise, responsable commercial, agent commercial, analyste, comptable. Droits **granulaires** (surcharges par membre).

## Hors périmètre MVP
Instagram, Telegram, application mobile native, IA générative avancée, gestion publicitaire, marketplace de bots, automatisations à nombreuses branches, microservices.

## Hypothèses commerciales à valider (non validées)
Starter 15 $/mois · Business 35 $/mois · Premium 75 $/mois · Enterprise sur devis. Coûts WhatsApp/Meta suivis séparément ; pas de promesse de messages illimités.

## Dépendances externes
Application Meta for Developers, actifs professionnels de test, App Review et accès avancé (voir `architecture/META-INTEGRATION.md`). Aucun fournisseur de paiement n'est considéré comme intégré avant vérification (contrat, API, disponibilité en RDC).
