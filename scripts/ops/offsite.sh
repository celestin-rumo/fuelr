#!/usr/bin/env bash
# La copie hors du serveur : les sauvegardes d'un environnement, chiffrées, vers un stockage WebDAV (kDrive
# d'Infomaniak). Sans elle, une panne du disque emporte les données et leurs sauvegardes d'un coup.
#
# Usage : scripts/ops/offsite.sh push <production|staging>          copie ce qui manque là-bas
#         scripts/ops/offsite.sh pull <production|staging> <nom>    rapatrie une sauvegarde sur le serveur
#         scripts/ops/offsite.sh list <production|staging>          liste ce qui est là-bas
#
# Configuration, par l'environnement (secrets GitHub dans le workflow Ops) :
#   OFFSITE_WEBDAV_URL     l'adresse WebDAV (kDrive : https://<id>.connect.kdrive.infomaniak.com/<dossier>)
#   OFFSITE_WEBDAV_USER    l'identifiant
#   OFFSITE_WEBDAV_PASS    un mot de passe d'application, pas celui du compte
#   OFFSITE_CRYPT_PASSWORD la phrase de chiffrement — sans elle, rien ne part : les sauvegardes contiennent des
#                          données personnelles
#   OFFSITE_CRYPT_SALT     un second secret de chiffrement (facultatif, recommandé)
#   OFFSITE_RETENTION_DAYS au-delà, les copies distantes sont effacées (défaut : 90)
#
# Le chiffrement est celui de rclone (crypt) : kDrive ne voit que des noms et des contenus illisibles. Perdre la phrase
# de chiffrement, c'est perdre les copies — elle se garde hors du serveur, dans un gestionnaire de mots de passe.
# Là-bas, chaque projet a son dossier (PROJECT d'env.sh), puis un dossier par environnement.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
OP="${1:-}"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${2:-}"

if [ -z "${OFFSITE_WEBDAV_URL:-}" ]; then
  echo "Copie hors serveur non configurée (OFFSITE_WEBDAV_URL absent) : les sauvegardes restent sur le serveur seul."
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::warning::Copie hors serveur non configurée — docs/sauvegardes.md"
  exit 0
fi
: "${OFFSITE_WEBDAV_USER:?OFFSITE_WEBDAV_USER manquant}" "${OFFSITE_WEBDAV_PASS:?OFFSITE_WEBDAV_PASS manquant}"
: "${OFFSITE_CRYPT_PASSWORD:?OFFSITE_CRYPT_PASSWORD manquant : rien ne part en clair}"
RETENTION="${OFFSITE_RETENTION_DAYS:-90}"

# rclone dans son image, configuré par l'environnement : aucun fichier de configuration ni secret sur le disque.
# Les mots de passe sont « obscurcis » à la volée, comme rclone l'exige dans ses variables.
rc() {
  docker run --rm -i --user "$(id -u):$(id -g)" \
    -e OFFSITE_WEBDAV_URL -e OFFSITE_WEBDAV_USER -e OFFSITE_WEBDAV_PASS -e OFFSITE_CRYPT_PASSWORD -e OFFSITE_CRYPT_SALT \
    -e OFFSITE_FOLDER="$PROJECT" \
    -v "$BACKUP_DIR_ENV":/backups \
    --entrypoint sh rclone/rclone:1.68 -c '
      export RCLONE_CONFIG=/dev/null RCLONE_CONFIG_REMOTE_TYPE=webdav RCLONE_CONFIG_REMOTE_VENDOR=other
      export RCLONE_CONFIG_REMOTE_URL="$OFFSITE_WEBDAV_URL" RCLONE_CONFIG_REMOTE_USER="$OFFSITE_WEBDAV_USER"
      export RCLONE_CONFIG_REMOTE_PASS="$(rclone obscure "$OFFSITE_WEBDAV_PASS")"
      export RCLONE_CONFIG_SECRET_TYPE=crypt RCLONE_CONFIG_SECRET_REMOTE="remote:$OFFSITE_FOLDER"
      export RCLONE_CONFIG_SECRET_PASSWORD="$(rclone obscure "$OFFSITE_CRYPT_PASSWORD")"
      if [ -n "${OFFSITE_CRYPT_SALT:-}" ]; then export RCLONE_CONFIG_SECRET_PASSWORD2="$(rclone obscure "$OFFSITE_CRYPT_SALT")"; fi
      rclone "$@"' rclone "$@"
}

case "$OP" in
  push)
    [ -d "$BACKUP_DIR_ENV" ] || { echo "Pas de sauvegarde locale à copier."; exit 0; }
    # copy, pas sync : effacer une sauvegarde sur le serveur ne l'efface pas là-bas. La rétention distante est la sienne.
    # Une sauvegarde inachevée (.partial) ne part pas : elle n'en est pas une.
    rc copy /backups "secret:$ENVIRONMENT" --transfers 2 --checksum --exclude "*$PARTIAL_SUFFIX/**"
    rc delete "secret:$ENVIRONMENT" --min-age "${RETENTION}d" || true
    rc rmdirs "secret:$ENVIRONMENT" --leave-root || true
    echo "OFFSITE=$ENVIRONMENT copié (rétention distante : $RETENTION jours)"
    ;;
  pull)
    NAME="${3:?Quelle sauvegarde ? (offsite.sh list pour les voir)}"
    finished_name "$NAME" || exit 1
    if [ -d "$BACKUP_DIR_ENV/$NAME" ]; then
      echo "$NAME est déjà sur le serveur : rien à rapatrier."
    else
      # Comme une sauvegarde : dans <nom>.partial, et le nom seulement une fois la copie entière et contrôlée.
      PARTIAL="$BACKUP_DIR_ENV/$NAME$PARTIAL_SUFFIX"
      trap 'rm -rf -- "$PARTIAL"' EXIT
      mkdir -p "$PARTIAL"
      rc copy "secret:$ENVIRONMENT/$NAME" "/backups/$NAME$PARTIAL_SUFFIX" --checksum
      [ -f "$PARTIAL/SHA256SUMS" ] || { echo "Aucune copie $NAME là-bas (offsite.sh list pour les voir)" >&2; exit 1; }
      ( cd "$PARTIAL" && sha256sum -c --quiet SHA256SUMS ) || { echo "Copie rapatriée abîmée" >&2; exit 1; }
      chmod -R go-rwx "$PARTIAL"
      mv -- "$PARTIAL" "$BACKUP_DIR_ENV/$NAME"
    fi
    echo "PULLED=$NAME → $BACKUP_DIR_ENV/$NAME (vérifier avec verify.sh, puis restaurer)"
    ;;
  list)
    rc lsf "secret:$ENVIRONMENT" --dirs-only
    ;;
  *) echo "Usage : offsite.sh <push|pull|list> <production|staging> [nom]" >&2; exit 2 ;;
esac
