# shellcheck shell=bash disable=SC2034  # variables lues par les scripts qui incluent ce fichier
# Le SEUL fichier d'exploitation propre au projet : où vit chaque environnement sur le serveur, ce qu'une sauvegarde
# compte, comment on sait que l'application répond. Tout le reste de scripts/ops/ est commun à tous les dépôts du
# serveur et se copie tel quel.
# Usage : source env.sh <production|staging>
# Chaque valeur se surcharge par l'environnement (DB_CONTAINER=… scripts/ops/backup.sh …) : c'est ce qui permet
# d'éprouver les scripts sur une base jetable, loin du serveur (voir docs/sauvegardes.md, « Tester les scripts »).

# Le nom du projet sur le serveur : dossier de déploiement, dossier des sauvegardes, dossier de la copie hors serveur.
PROJECT="${PROJECT:-fuelr}"

# Le projet compose porte le nom du dossier de déploiement : c'est lui qui préfixe le volume des photos et le réseau
# interne (fuelr_recipe_media, fuelr-staging_app-internal).
case "${1:-}" in
  production)
    DEPLOY_PATH="${DEPLOY_PATH:-/home/infra-edge/$PROJECT}"
    COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.prod.yml}"
    DB_CONTAINER="${DB_CONTAINER:-$PROJECT-database}"
    BACKEND_CONTAINER="${BACKEND_CONTAINER:-$PROJECT-backend}"
    FRONTEND_CONTAINER="${FRONTEND_CONTAINER:-$PROJECT-frontend}"
    UPLOADS_VOLUME_NAME="${UPLOADS_VOLUME_NAME:-${PROJECT}_recipe_media}"
    SMOKE_NETWORK="${SMOKE_NETWORK:-${PROJECT}_app-internal}"
    SITE_HOST="${SITE_HOST:-fuelr.celestinrumo.ch}"
    ;;
  staging)
    DEPLOY_PATH="${DEPLOY_PATH:-/home/infra-edge/$PROJECT-staging}"
    COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.staging.yml}"
    DB_CONTAINER="${DB_CONTAINER:-$PROJECT-staging-database}"
    BACKEND_CONTAINER="${BACKEND_CONTAINER:-$PROJECT-staging-backend}"
    FRONTEND_CONTAINER="${FRONTEND_CONTAINER:-$PROJECT-staging-frontend}"
    UPLOADS_VOLUME_NAME="${UPLOADS_VOLUME_NAME:-$PROJECT-staging_recipe_media}"
    SMOKE_NETWORK="${SMOKE_NETWORK:-$PROJECT-staging_app-internal}"
    SITE_HOST="${SITE_HOST:-staging.fuelr.celestinrumo.ch}"
    ;;
  *) echo "L'environnement doit être production ou staging (reçu « ${1:-} »)" >&2; exit 2 ;;
esac
ENVIRONMENT="$1"

# Les fichiers envoyés — les photos des recettes, téléversées, importées ou dessinées par un modèle — vivent dans le
# volume monté à cet endroit du backend ; la base n'en garde que le chemin. Vide : le projet n'a pas de volume de
# fichiers, la sauvegarde ne contient que la base.
UPLOADS_MOUNT="${UPLOADS_MOUNT-/var/lib/fuelr/media}"

# Les rôles ne sont pas dans un pg_dump : ceux auxquels la base accorde des droits doivent exister avant pg_restore.
# Aucune migration de Fuelr n'accorde de droit à un autre rôle que le propriétaire. Vide : aucun rôle à créer.
ROLES_SQL=""

# ── Les requêtes du manifeste ────────────────────────────────────────────────────────────────────────────────────
# Sans guillemets doubles : elles passent par `psql -c "…"`. Vides : la ligne du manifeste reste vide.
# Flyway : une ligne par migration appliquée.
LAST_MIGRATION_SQL="SELECT version FROM flyway_schema_history WHERE success ORDER BY installed_rank DESC LIMIT 1"
MIGRATION_COUNT_SQL="SELECT count(*) FROM flyway_schema_history WHERE success"
# Ce qu'une sauvegarde compte, et que la vérification recompte : si ces nombres ne se retrouvent pas après une
# restauration à blanc, la sauvegarde ne vaut rien. Une table absente (version plus ancienne) compte vide.
# La première est celle que restore.sh annonce à la fin.
COUNTED_TABLES="users profiles households household_members recipes recipe_ingredients recipe_steps planned_meals meal_log weight_entries shopping_lists shopping_items pantry_items subscriptions subscription_orders ai_usage foods"

# ── L'application répond-elle ? ──────────────────────────────────────────────────────────────────────────────────
# De l'intérieur du conteneur, sans rien exposer : c'est ce qu'attend wait-api.sh après une restauration ou un retour.
api_healthy() {
  docker exec "$BACKEND_CONTAINER" curl -sf -o /dev/null --max-time 5 http://127.0.0.1:8080/api/health > /dev/null 2>&1
}

# Ce que smoke.sh demande après chaque déploiement, une vérification par ligne : « adresse  code attendu  [hôte] ».
# Par le réseau docker et le nom des conteneurs : la recette est derrière une authentification, une vérification
# publique n'y verrait qu'un 401. Par le réseau interne du projet compose (SMOKE_NETWORK, plus haut) et non par
# traefik-proxy : le backend n'est pas sur ce dernier. /fr/tarifs traverse le rendu serveur et son appel à l'API
# (les prix viennent du backend) ; /fr/app sans session doit renvoyer vers la connexion (proxy.ts).
SMOKE_CHECKS="${SMOKE_CHECKS-
http://$BACKEND_CONTAINER:8080/api/health 200
http://$FRONTEND_CONTAINER:3000/fr 200
http://$FRONTEND_CONTAINER:3000/fr/tarifs 200
http://$FRONTEND_CONTAINER:3000/fr/connexion 200
http://$FRONTEND_CONTAINER:3000/fr/app 307
}"
# Les redirections vérifiées de l'extérieur, par l'adresse publique : « adresse  code attendu  destination ».
# La racine renvoie vers la langue par défaut, l'application sans session vers la connexion (next-intl et proxy.ts,
# en 307). En production seulement : la recette répond 401 à qui vient de l'extérieur.
if [ "$ENVIRONMENT" = production ]; then
  SMOKE_REDIRECTS="${SMOKE_REDIRECTS-
https://$SITE_HOST/ 307 https://$SITE_HOST/fr
https://$SITE_HOST/fr/app 307 https://$SITE_HOST/fr/connexion?next=%2Ffr%2Fapp
}"
else
  SMOKE_REDIRECTS="${SMOKE_REDIRECTS-}"
fi

# Ce que restore.sh rappelle à la fin : ce qu'une restauration de la base ne remet pas en ordre. Vide : rien à rappeler.
RESTORE_NOTE="À faire après la restauration : prévenir les personnes dont le compte, les recettes ou le journal datent d'après la
sauvegarde — tout cela est perdu. Les appels aux modèles (Anthropic, Hugging Face) faits entre-temps restent facturés
chez le fournisseur mais ne sont plus dans ai_usage : le budget du mois repart du niveau de la sauvegarde
(docs/sauvegardes.md, « Après une restauration »)."

# Le reste est commun à tous les dépôts.
# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"
