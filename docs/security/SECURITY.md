# Politique de sécurité

## Principes
Défense en profondeur sur l'isolation des tenants : RLS + FK composites + contexte serveur + tests automatisés. Moindre privilège pour chaque rôle technique.

## Authentification et sessions
OIDC, e-mail vérifié, réinitialisation sécurisée, révocation de sessions, MFA pour les comptes sensibles (ADR-0005).

## Autorisation
Permissions métier en base ; vérification à chaque route (authentification → appartenance au tenant → permission → limites d'usage). Un membre ne reçoit pas automatiquement tous les droits de son rôle.

## Secrets et tokens
Chiffrement applicatif AES-256-GCM (ADR-0006) ; jamais dans les réponses API, les logs ou le frontend ; révocables ; aucun secret dans Git (contrôle CI).

## Webhooks
HTTPS, challenge, signature sur corps brut, limite de taille, déduplication, protection contre les rejeux, traitement asynchrone, erreurs journalisées sans données sensibles. Le `tenant_id` n'est jamais pris dans le payload.

## Journalisation et audit
Identifiant de corrélation sur chaque événement critique. Journal d'audit immuable : connexions, changements de rôles, connexion/révocation de canaux, exports, suspensions.

## Données personnelles
Conversations = données personnelles de tiers. Minimisation, durée de conservation configurable par tenant (Lot 7), export et suppression à la demande.

## Gestion d'incident
Procédure documentée avant la production (Lot 7) : détection, confinement (révocation de tokens, suspension de tenant), analyse, notification, retour d'expérience.
