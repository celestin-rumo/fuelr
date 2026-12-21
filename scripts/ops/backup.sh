#!/usr/bin/env bash
# Sauvegarde un environnement : la base PostgreSQL (pg_dump, format custom) et le volume des fichiers envoyés,
# avec un manifeste (version, migrations, comptes, sommes de contrôle). Vérifie que le dump se relit.
# Usage : scripts/ops/backup.sh <production|staging> [étiquette]
#         étiquette : nightly, manual, release-v0.19.0, pre-deploy, pre-restore, pre-rollback…
#         ALLOW_EMPTY=1 : une base vide n'est pas une erreur (restauration sur un serveur neuf).
# Affiche le nom de la sauvegarde ; garde les 30 dernières d'un environnement, et les 10 dernières « release-* » en plus,
# jamais au-delà de 90 jours : c'est ce que promet la politique de confidentialité.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${1:-}"
LABEL="$(echo "${2:-manual}" | tr -c 'A-Za-z0-9._-' '-' | sed 's/-*$//')"

if ! running "$DB_CONTAINER"; then echo "Aucune base en marche ($DB_CONTAINER) : rien à sauvegarder (premier déploiement ?)."; exit 0; fi

NAME="$(date -u +%Y%m%d-%H%M%S)-$LABEL"
FINAL="$BACKUP_DIR_ENV/$NAME"
# Tout s'écrit dans <nom>.partial ; le dossier ne prend son nom qu'à la toute fin. Une sauvegarde qui échoue en
# chemin s'efface d'elle-même ; une sauvegarde tuée net (panne, délai du workflow) laisse un .partial que rien ne
# prend pour une sauvegarde, et que le ménage d'une prochaine nuit retire.
DIR="$FINAL$PARTIAL_SUFFIX"
trap 'rm -rf -- "$DIR"' EXIT
mkdir -p "$DIR"
chmod 700 "$BACKUP_ROOT" "$BACKUP_DIR_ENV" 2>/dev/null || true
echo "Sauvegarde de $ENVIRONMENT → $FINAL"

# 1. La base — avec les identifiants du conteneur (POSTGRES_USER / POSTGRES_DB).
docker exec "$DB_CONTAINER" sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc --no-owner' > "$DIR/db.dump"
# Un dump qui ne se relit pas n'est pas une sauvegarde.
docker exec -i "$DB_CONTAINER" pg_restore --list < "$DIR/db.dump" > "$DIR/db.list"
TABLES=$(grep -c ' TABLE DATA ' "$DIR/db.list" || true)
if [ "$TABLES" -eq 0 ]; then
  # Une base vide n'a rien à protéger : c'est le cas d'une restauration sur un serveur neuf, après une panne, où la
  # sauvegarde « pre-restore » ne doit pas bloquer. Partout ailleurs, un dump vide est une anomalie.
  if [ "${ALLOW_EMPTY:-}" = "1" ]; then echo "Base vide : rien à sauvegarder."; exit 0; fi
  echo "Le dump ne contient aucune donnée de table — sauvegarde refusée" >&2
  exit 1
fi

# 2. Les fichiers envoyés.
VOLUME="$(uploads_volume)"
if [ -n "$VOLUME" ]; then
  # Lu par root dans le conteneur : le backend écrit ses fichiers en 0600, illisibles pour tout autre utilisateur.
  # Écrit par la redirection, donc par l'utilisateur du serveur : la sauvegarde se lit, se copie et s'efface sans sudo.
  docker run --rm -v "$VOLUME":/data:ro alpine:3.20 tar czf - -C /data . > "$DIR/uploads.tar.gz"
  tar tzf "$DIR/uploads.tar.gz" > /dev/null
else
  echo "Aucun volume de fichiers envoyés sur $BACKEND_CONTAINER — la base seule."
fi

# 3. Le manifeste : de quoi choisir la bonne sauvegarde au moment de restaurer, et de la vérifier.
image_of() { local i; i="$(docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null | head -1 || true)"; echo "${i:-inconnue}"; }
# Le tag d'image (staging, latest) bouge à chaque déploiement : la version qui a produit la sauvegarde se lit dans
# les labels OCI que pose la construction : le commit, et le tag de version quand l'image vient d'un tag.
label_of() { docker inspect -f "{{index .Config.Labels \"$2\"}}" "$1" 2>/dev/null | head -1 || true; }
IMAGE="$(image_of "$BACKEND_CONTAINER")"
DB_IMAGE="$(image_of "$DB_CONTAINER")"
DB_IMAGE_ID="$(docker inspect -f '{{.Image}}' "$DB_CONTAINER" 2>/dev/null || true)"
{
  echo "environment=$ENVIRONMENT"
  echo "name=$NAME"
  echo "label=$LABEL"
  echo "created_utc=$(date -u +%FT%TZ)"
  echo "backend_image=$IMAGE"
  echo "backend_revision=$(label_of "$BACKEND_CONTAINER" org.opencontainers.image.revision)"
  echo "backend_version=$(label_of "$BACKEND_CONTAINER" org.opencontainers.image.version)"
  echo "database_image=$DB_IMAGE"
  echo "database_image_id=$DB_IMAGE_ID"
  echo "last_migration=$(q "$LAST_MIGRATION_SQL")"
  echo "migrations=$(q "$MIGRATION_COUNT_SQL")"
  for t in $COUNTED_TABLES; do
    n="$(q "SELECT count(*) FROM $t")"
    echo "count_$t=${n:-0}"
  done
  echo "tables_with_data=$TABLES"
  echo "uploads_volume=${VOLUME:-none}"
} > "$DIR/manifest.txt"
FILES=(db.dump); [ -f "$DIR/uploads.tar.gz" ] && FILES+=(uploads.tar.gz)
( cd "$DIR" && sha256sum "${FILES[@]}" > SHA256SUMS )
chmod -R go-rwx "$DIR"
# Complète, sommes de contrôle comprises : elle prend son nom.
mv -- "$DIR" "$FINAL"
du -sh "$FINAL" | awk '{print "Taille : "$1}'
cat "$FINAL/manifest.txt"

# 4. Rétention : les 30 dernières de l'environnement, plus les 10 dernières sauvegardes de version — et aucune au-delà
# de RETENTION_DAYS (90) : une donnée effacée ou anonymisée doit disparaître des sauvegardes dans ce délai, comme le dit
# la politique de confidentialité. (`|| true` : une liste vide n'est pas une erreur — grep ne trouve rien au début.)
RETENTION_DAYS="${RETENTION_DAYS:-90}"
cd "$BACKUP_DIR_ENV"
{ backups | sort -r | grep -v -- '-release-' | tail -n +31 | xargs -r rm -rf -- ; } || true
{ backups | sort -r | grep -- '-release-' | tail -n +11 | xargs -r rm -rf -- ; } || true
find "$BACKUP_DIR_ENV" -mindepth 1 -maxdepth 1 -type d ! -name "*$PARTIAL_SUFFIX" -mtime +"$RETENTION_DAYS" -exec rm -rf -- {} + || true
# Les sauvegardes inachevées : une sauvegarde dure quelques minutes, un .partial de plus de PARTIAL_MAX_MINUTES (120)
# est le reste d'une sauvegarde tuée net, pas une sauvegarde en cours.
find "$BACKUP_DIR_ENV" -mindepth 1 -maxdepth 1 -type d -name "*$PARTIAL_SUFFIX" -mmin +"${PARTIAL_MAX_MINUTES:-120}" -exec rm -rf -- {} + || true

echo "BACKUP=$NAME"
if [ -n "${GITHUB_OUTPUT:-}" ]; then echo "name=$NAME" >> "$GITHUB_OUTPUT"; fi
exit 0
