#!/bin/sh
# Gera static/media/diagramas/<nome>.svg a partir de diagramas/<nome>.mmd.
# Roda dentro da imagem minlag/mermaid-cli (ver compose.yaml e .github/workflows/pages.yml).
set -e
MMDC="${MMDC:-/home/mermaidcli/node_modules/.bin/mmdc}"
PUPPETEER_CONFIG="${PUPPETEER_CONFIG:-/puppeteer-config.json}"

mkdir -p static/media/diagramas
for f in diagramas/*.mmd; do
  name=$(basename "$f" .mmd)
  "$MMDC" -p "$PUPPETEER_CONFIG" -c diagramas/config.json -b white \
    -i "$f" -o "static/media/diagramas/$name.svg" -q
  echo "diagrama gerado: $name.svg"
done
