#!/usr/bin/env bash
# bajar-analisis.sh <tag> [carpeta-destino]
# Espera que termine el workflow "calidad" del tag y baja sus reportes del Release.
# Destino por defecto: $CALIDAD_DEST/<tag>, o reportes-calidad/<tag> si no está definida.
# Funciona desde cualquier repo de GitHub que tenga el workflow. Requiere gh autenticado.
set -euo pipefail

TAG="${1:?uso: bajar-analisis.sh <tag> [carpeta-destino]}"
DEST="${2:-${CALIDAD_DEST:-reportes-calidad}/$TAG}"
WORKFLOW="${CALIDAD_WORKFLOW:-calidad.yml}"

if ! gh auth status > /dev/null 2>&1; then
  echo "gh no está autenticado. Corré: gh auth login" >&2
  exit 1
fi

# Busca la corrida por la API REST (no depende de la versión de gh).
buscar_run() {
  gh api "repos/{owner}/{repo}/actions/workflows/$WORKFLOW/runs?event=push&per_page=30" \
    --jq "[.workflow_runs[] | select(.head_branch == \"$TAG\")][0].id // empty"
}

RUN_ID=""
for i in $(seq 1 12); do       # el workflow puede tardar unos segundos en aparecer
  RUN_ID=$(buscar_run) || { echo "Error consultando la API de GitHub (ver mensaje arriba)" >&2; exit 1; }
  [ -n "$RUN_ID" ] && break
  sleep 5
done

ESTADO=0
if [ -z "$RUN_ID" ]; then
  echo "No encontré una corrida de $WORKFLOW para $TAG. Intento bajar el Release igual."
else
  echo "Corrida $RUN_ID: https://github.com/$(gh repo view --json nameWithOwner -q .nameWithOwner)/actions/runs/$RUN_ID"
  gh run watch "$RUN_ID" --exit-status > /dev/null || ESTADO=$?
  [ $ESTADO -eq 0 ] || echo "El workflow terminó con error. Igual bajo lo que haya."
fi

mkdir -p "$DEST"
if ! gh release download "$TAG" --dir "$DEST" --clobber; then
  echo "No hay reportes publicados para $TAG" >&2
  exit 1
fi

echo
cat "$DEST/$TAG-resumen.txt" 2>/dev/null || true
echo
echo "Reportes en $DEST:"
ls -1 "$DEST"
exit $ESTADO
