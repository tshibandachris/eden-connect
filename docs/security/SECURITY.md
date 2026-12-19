# Politique de sécurité

## Principes
Défense en profondeur sur l'isolation des tenants : RLS + FK composites + contexte serveur + tests automatisés. Moindre privilège pour chaque rôle technique.

## Authentification et sessions
Supabase Auth OIDC sur un projet dédié à Eden Connect. Le backend vérifie les JWT via JWKS et n'accepte que l'algorithme asymétrique configuré (ES256). Vérifier issuer, audience, expiration, sujet et e-mail confirmé. Aucun secret partagé HS256 en production. Réinitialisation sécurisée, révocation des sessions et MFA pour les comptes sensibles.

## Autorisation
Permissions métier en base ; vérification à chaque route (authentification → synchronisation identité → appartenance active au tenant → permission → limites d'usage). Un membre ne reçoit pas automatiquement tous les droits de son rôle. Les claims du JWT ne remplacent pas la vérification des memberships et permissions en base.

## Contexte multi-tenant
Le tenant demandé est une sélection, pas une preuve d'autorisation. L'API vérifie le statut du tenant et l'adhésion active avant de poser `app.tenant_id` dans la transaction. Le contexte est local à la transaction et n'est jamais accepté directement depuis un en-tête ou un paramètre sans validation.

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

## Invitations et gestion des membres

Les jetons d'invitation sont générés aléatoirement, transmis une seule fois au créateur autorisé et stockés uniquement sous forme d'empreinte SHA-256. L'acceptation exige un JWT valide avec e-mail vérifié, une correspondance exacte avec l'adresse invitée, un tenant actif et une invitation non expirée, non révoquée et non consommée. La consommation du jeton et la création du membership sont atomiques et verrouillées contre les rejeux concurrents.

Les opérations de création/révocation d'invitation, changement de rôle, désactivation et réactivation sont auditées. L'attribution du rôle `company_admin` exige aussi `tenant.manage`. Le dernier administrateur actif ne peut pas être rétrogradé ou désactivé. L'envoi automatique d'e-mail n'est pas encore intégré : le jeton retourné lors de la création doit être transmis par un canal sûr.
