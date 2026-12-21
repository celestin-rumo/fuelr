#!/usr/bin/env bash
# Vérifie une sauvegarde sans toucher à l'environnement : la restaure dans une base jetable, de la même image que
# celle de l'environnement, puis recompte les tables et compare avec le manifeste. Contrôle aussi l'archive des
# fichiers envoyés. Une sauvegarde qu'on n'a jamais restaurée est une hypothèse, pas une sauvegarde.
# Usage : scripts/ops/verify.sh <production|staging> [nom de sauvegarde|latest]
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${1:-}"
WHICH="${2:-latest}"
# La dernière sauvegarde terminée : une sauvegarde inachevée (.partial) ne se vérifie pas.
if [ "$WHICH" = "latest" ]; then WHICH="$(backups | tail -1)"; fi
[ -n "$WHICH" ] || { echo "Aucune sauvegarde à vérifier dans $BACKUP_DIR_ENV" >&2; exit 1; }
finished_name "$WHICH" || exit 1
DIR="$BACKUP_DIR_ENV/$WHICH"
[ -f "$DIR/db.dump" ] && [ -f "$DIR/SHA256SUMS" ] || { echo "Aucune sauvegarde à vérifier dans $DIR" >&2; exit 1; }
echo "Vérification de $ENVIRONMENT/$WHICH"

( cd "$DIR" && sha256sum -c --quiet SHA256SUMS ) || { echo "ÉCHEC : sommes de contrôle" >&2; exit 1; }
if [ -f "$DIR/uploads.tar.gz" ]; then
  tar tzf "$DIR/uploads.tar.gz" > /dev/null || { echo "ÉCHEC : archive des fichiers envoyés illisible" >&2; exit 1; }
  echo "  fichiers envoyés : $(tar tzf "$DIR/uploads.tar.gz" | grep -vc '/$') fichier(s)"
fi

# Une base jetable, sans réseau, de la même image que celle qui a produit le dump (extensions comprises).
IMAGE="$(grep '^database_image=' "$DIR/manifest.txt" | cut -d= -f2 || true)"
# L'image exacte, si elle est encore sur le serveur : son tag a pu passer depuis à une version plus récente.
IMAGE_ID="$(grep '^database_image_id=' "$DIR/manifest.txt" | cut -d= -f2 || true)"
if [ -n "$IMAGE_ID" ] && docker image inspect "$IMAGE_ID" > /dev/null 2>&1; then IMAGE="$IMAGE_ID"; fi
if [ -z "$IMAGE" ] || [ "$IMAGE" = "inconnue" ]; then IMAGE="$(docker inspect -f '{{.Config.Image}}' "$DB_CONTAINER")"; fi
TMP="$PROJECT-verify-$$"
trap 'docker rm -f "$TMP" > /dev/null 2>&1 || true' EXIT
# Plafonnée comme la base de l'environnement : la vérification de la nuit ne doit pas peser sur le serveur partagé.
docker run -d --rm --name "$TMP" --network none --memory "${VERIFY_MEMORY:-320m}" -e POSTGRES_DB=verify -e POSTGRES_USER=verify -e POSTGRES_PASSWORD=verify "$IMAGE" > /dev/null
for i in $(seq 1 60); do
  docker exec "$TMP" psql -U verify -d verify -c 'select 1' > /dev/null 2>&1 && break
  sleep 2
  [ "$i" = 60 ] && { echo "ÉCHEC : la base jetable ne démarre pas" >&2; exit 1; }
done
if [ -n "${ROLES_SQL:-}" ]; then docker exec "$TMP" psql -U verify -d verify -v ON_ERROR_STOP=1 -qc "$ROLES_SQL"; fi
docker exec -i "$TMP" pg_restore -U verify -d verify --no-owner --role=verify --exit-on-error < "$DIR/db.dump"

vq() { [ -n "$1" ] || return 0; docker exec "$TMP" psql -U verify -d verify -tAc "$1" 2>/dev/null | tr -d '\r' || true; }
FAIL=0
expected="$(grep '^last_migration=' "$DIR/manifest.txt" | cut -d= -f2)"
got="$(vq "$LAST_MIGRATION_SQL")"
if [ "$expected" = "$got" ]; then echo "  dernière migration : $got"; else echo "  ÉCART dernière migration : manifeste $expected, restauré $got"; FAIL=1; fi
for t in $COUNTED_TABLES; do
  expected="$(grep "^count_$t=" "$DIR/manifest.txt" | cut -d= -f2)"
  [ -n "$expected" ] || continue
  got="$(vq "SELECT count(*) FROM $t")"
  got="${got:-0}"
  if [ "$expected" = "$got" ]; then printf '  %-22s %s\n' "$t" "$got"; else echo "  ÉCART $t : manifeste $expected, restauré $got"; FAIL=1; fi
done
[ "$FAIL" = 0 ] || { echo "ÉCHEC : la sauvegarde ne se restaure pas à l'identique" >&2; exit 1; }
date -u +%FT%TZ > "$DIR/verified_utc"
echo "VERIFIED=$WHICH"
