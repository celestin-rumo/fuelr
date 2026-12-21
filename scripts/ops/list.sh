#!/usr/bin/env bash
# Liste les sauvegardes d'un environnement, de la plus récente à la plus ancienne : nom, taille, dernière migration,
# version du backend (tag de version, sinon commit — c'est la « version » à donner à restore).
# Une sauvegarde inachevée (.partial) n'y figure pas.
# Usage : scripts/ops/list.sh <production|staging>
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${1:-}"
[ -d "$BACKUP_DIR_ENV" ] || { echo "Pas encore de sauvegarde dans $BACKUP_DIR_ENV"; exit 0; }
for d in $(backups | sort -r); do
  m="$BACKUP_DIR_ENV/$d/manifest.txt"
  field() { grep "^$1=" "$m" 2>/dev/null | cut -d= -f2- || true; }
  version="$(field backend_version)"
  case "$version" in v*) ;; *) version="$(field backend_revision)" ;; esac
  # Une sauvegarde d'avant les labels n'a que le tag de son image.
  [ -n "$version" ] || version="$(field backend_image | sed 's#.*/##')"
  printf '%-44s %-8s %-34s %s\n' "$d" "$(du -sh "$BACKUP_DIR_ENV/$d" | cut -f1)" "$(field last_migration)" "$version"
done
