#!/usr/bin/env bash
# Restaure un environnement depuis une sauvegarde de backup.sh : la base (supprimée, recréée, puis pg_restore) et le
# volume des fichiers envoyés. Fait d'abord une sauvegarde « pre-restore » : une restauration se défait elle aussi.
# Laisse le backend ARRÊTÉ : l'appelant lance ensuite la version qui va avec la sauvegarde (workflow Ops), dont les
# migrations s'appliquent au démarrage.
# Usage : CONFIRM=<environnement> scripts/ops/restore.sh <production|staging> <nom de sauvegarde|latest>
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${1:-}"
WHICH="${2:-}"
[ "${CONFIRM:-}" = "$ENVIRONMENT" ] || { echo "Refusé : CONFIRM=$ENVIRONMENT est exigé pour restaurer $ENVIRONMENT" >&2; exit 2; }
[ -n "$WHICH" ] || { echo "Quelle sauvegarde ? (un nom de la liste, ou latest)" >&2; exit 2; }
# La dernière sauvegarde terminée : jamais une sauvegarde inachevée, ni celle qu'une restauration a prise d'elle-même.
if [ "$WHICH" = "latest" ]; then WHICH="$(backups | grep -v -- '-pre-restore' | tail -1 || true)"; fi
[ -n "$WHICH" ] || { echo "Aucune sauvegarde dans $BACKUP_DIR_ENV" >&2; exit 1; }
finished_name "$WHICH" || exit 1
DIR="$BACKUP_DIR_ENV/$WHICH"
[ -f "$DIR/db.dump" ] && [ -f "$DIR/SHA256SUMS" ] || { echo "Aucune sauvegarde $DIR" >&2; exit 1; }
( cd "$DIR" && sha256sum -c --quiet SHA256SUMS ) || { echo "Les sommes de contrôle ne correspondent pas — sauvegarde abîmée, restauration refusée" >&2; exit 1; }
echo "Restauration de $ENVIRONMENT depuis $WHICH"
cat "$DIR/manifest.txt"

# 0. Un chemin de retour.
# Sur un serveur neuf, la base est vide : il n'y a rien à protéger, et ce n'est pas une raison de refuser.
ALLOW_EMPTY=1 "$HERE/backup.sh" "$ENVIRONMENT" "pre-restore"

# 1. Plus personne n'écrit pendant la restauration — ni les écrans, ni les tâches planifiées du backend.
docker stop "$BACKEND_CONTAINER" > /dev/null 2>&1 || true

# 2. La base : une base propre, puis le dump.
docker exec "$DB_CONTAINER" sh -c '
  psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '"'"'$POSTGRES_DB'"'"' AND pid <> pg_backend_pid();" > /dev/null
  dropdb -U "$POSTGRES_USER" --if-exists "$POSTGRES_DB" && createdb -U "$POSTGRES_USER" -O "$POSTGRES_USER" "$POSTGRES_DB"'
if [ -n "${ROLES_SQL:-}" ]; then
  docker exec -e ROLES_SQL="$ROLES_SQL" "$DB_CONTAINER" sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -qc "$ROLES_SQL"'
fi
docker exec -i "$DB_CONTAINER" sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --role="$POSTGRES_USER" --exit-on-error' < "$DIR/db.dump"
MAIN_TABLE="${COUNTED_TABLES%% *}"
echo "Base restaurée : $(q "SELECT count(*) FROM $MAIN_TABLE") ligne(s) dans $MAIN_TABLE, dernière migration $(q "$LAST_MIGRATION_SQL")"

# 3. Les fichiers envoyés : le volume vidé, puis l'archive.
VOLUME="$(uploads_volume)"
if [ -f "$DIR/uploads.tar.gz" ] && [ -n "$VOLUME" ]; then
  docker run --rm -v "$VOLUME":/data -v "$DIR":/in:ro alpine:3.20 sh -c 'find /data -mindepth 1 -delete && tar xzf /in/uploads.tar.gz -C /data'
  echo "Fichiers envoyés restaurés dans $VOLUME"
fi

# 4. Ce qu'une restauration ne remet pas en ordre (RESTORE_NOTE d'env.sh).
if [ -n "${RESTORE_NOTE:-}" ]; then echo "$RESTORE_NOTE"; fi
echo "RESTORED=$WHICH (backend arrêté : déployer la version qui va avec pour le démarrer)"
