#!/usr/bin/env bash
# Après un déploiement : un conteneur qui démarre n'est pas un site qui marche. On demande donc de vraies pages aux
# conteneurs, par leur nom, depuis le réseau docker — ça traverse le rendu serveur et son appel à l'API — puis les
# redirections publiques. Les adresses sont dans env.sh (SMOKE_CHECKS, SMOKE_REDIRECTS) ; chacune est redemandée
# pendant deux minutes avant d'être déclarée en échec, et le premier échec arrête tout.
# Usage : scripts/ops/smoke.sh <production|staging>
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${1:-}"
TRIES="${SMOKE_TRIES:-30}"
PAUSE="${SMOKE_PAUSE:-4}"

# attendre <adresse> <réponse attendue> <commande qui affiche la réponse…>
attendre() {
  local url="$1" attendu="$2" recu=""
  shift 2
  for _ in $(seq 1 "$TRIES"); do
    recu="$("$@" 2>/dev/null || true)"
    [ "$recu" = "$attendu" ] && { echo "  ok      $url -> $recu"; return 0; }
    sleep "$PAUSE"
  done
  echo "  ÉCHEC   $url -> ${recu:-aucune réponse} (attendu $attendu)"
  return 1
}
# Depuis le réseau docker, en annonçant l'hôte quand il y en a un.
interne() {
  docker run --rm --network "$SMOKE_NETWORK" curlimages/curl:latest \
    -s -o /dev/null -w '%{http_code}' --max-time 10 ${2:+-H "Host: $2"} "$1"
}
# De l'extérieur, par l'adresse publique : le code et la destination de la redirection.
externe() { curl -s -o /dev/null -w '%{http_code} %{redirect_url}' --max-time 10 "$1"; }

while read -r url code host; do
  [ -n "$url" ] || continue
  attendre "$url${host:+ [$host]}" "$code" interne "$url" "$host"
done <<< "${SMOKE_CHECKS:-}"

while read -r url code target; do
  [ -n "$url" ] || continue
  attendre "$url" "$code $target" externe "$url"
done <<< "${SMOKE_REDIRECTS:-}"
echo "SMOKE=$ENVIRONMENT ok"
