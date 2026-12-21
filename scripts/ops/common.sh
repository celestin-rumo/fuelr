# shellcheck shell=bash disable=SC2034  # variables lues par les scripts qui incluent ce fichier
# Commun à tous les dépôts du serveur : inclus par env.sh, qui porte tout ce qui est propre au projet.
# Ne rien écrire ici qui nomme un projet : ce fichier se copie tel quel d'un dépôt à l'autre.

# Sur le serveur : <racine>/<projet>/<environnement>/<date>-<étiquette>/
BACKUP_ROOT="${BACKUP_ROOT:-/home/infra-edge/backups/$PROJECT}"
BACKUP_DIR_ENV="$BACKUP_ROOT/$ENVIRONMENT"

# Une sauvegarde s'écrit dans <nom>.partial et ne prend son nom qu'une fois complète, sommes de contrôle comprises.
# Tout ce qui liste, vérifie, restaure, copie ou fait le ménage passe par ici : un dossier .partial n'existe pas.
PARTIAL_SUFFIX=".partial"
# Les sauvegardes terminées de l'environnement, de la plus ancienne à la plus récente.
backups() {
  [ -d "$BACKUP_DIR_ENV" ] || return 0
  find "$BACKUP_DIR_ENV" -mindepth 1 -maxdepth 1 -type d ! -name "*$PARTIAL_SUFFIX" -printf '%f\n' | sort
}
# Refuse un nom qui désigne une sauvegarde inachevée, ou qui sort du dossier des sauvegardes.
finished_name() {
  case "$1" in
    *"$PARTIAL_SUFFIX") echo "« $1 » est une sauvegarde inachevée : elle ne se vérifie ni ne se restaure" >&2; return 1 ;;
    */* | . | ..) echo "« $1 » n'est pas un nom de sauvegarde" >&2; return 1 ;;
  esac
}

# Le volume des fichiers envoyés. On le lit sur le conteneur en marche ; à défaut — backend arrêté, version plus
# ancienne — par son nom compose. Le volume survit à toutes les versions : il doit se retrouver quelle que soit celle
# qui tourne.
uploads_volume() {
  local v
  [ -n "${UPLOADS_MOUNT:-}" ] || return 0
  v="$(docker inspect "$BACKEND_CONTAINER" --format "{{range .Mounts}}{{if eq .Destination \"$UPLOADS_MOUNT\"}}{{.Name}}{{end}}{{end}}" 2>/dev/null || true)"
  if [ -z "$v" ] && docker volume inspect "${UPLOADS_VOLUME_NAME:-}" > /dev/null 2>&1; then v="$UPLOADS_VOLUME_NAME"; fi
  echo "$v"
}
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]; }

# Une requête SQL dans la base de l'environnement, avec les identifiants du conteneur lui-même. Une requête vide ou
# qui échoue (table absente d'une version plus ancienne) ne renvoie rien.
q() {
  [ -n "$1" ] || return 0
  docker exec "$DB_CONTAINER" sh -c "psql -U \"\$POSTGRES_USER\" -d \"\$POSTGRES_DB\" -tAc \"$1\"" 2>/dev/null | tr -d '\r' || true
}
