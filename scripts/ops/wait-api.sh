#!/usr/bin/env bash
# Attend que l'API d'un environnement réponde (api_healthy d'env.sh), cinq minutes au plus.
# En cas d'échec, affiche les derniers journaux du backend : une migration qui échoue laisse l'API arrêtée.
# Usage : scripts/ops/wait-api.sh <production|staging>
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=env.sh
source "$HERE/env.sh" "${1:-}"
for i in $(seq 1 60); do
  if api_healthy; then
    echo "L'API répond après $((i * 5)) s"
    echo "Dernière migration : $(q "$LAST_MIGRATION_SQL")"
    exit 0
  fi
  sleep 5
done
echo "L'API n'a pas répondu en cinq minutes" >&2
docker logs --tail 100 "$BACKEND_CONTAINER" >&2 || true
exit 1
