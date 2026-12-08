#!/usr/bin/env bash
# Paquete Tizen 100% LOCAL: mete index.html de mus directamente en el .wgt.
# Sin servidor, sin iframe, sin subir nada.
#
# Uso:
#   ./build-local.sh [perfil-firma]
#     [perfil]  perfil de firma de Tizen Studio (opcional).
#               Sin perfil se genera el paquete sin firmar (la TV lo rechaza
#               al instalar; sirve para verificar el ZIP).
#
# Instalar en la TV (modo desarrollador):
#   1. En la TV: Apps -> pulsa 1 2 3 4 5 -> Developer Mode ON + IP de tu PC.
#   2. Reinicia la TV.
#   3. sdb connect <IP-TV>
#   4. tizen install -n mus-local.wgt -t <device>
set -euo pipefail
cd "$(dirname "$0")"
TIZEN_DIR="$(pwd)"

PROFILE="${1:-}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
mkdir -p "$OUT/pkg"
cp config.xml icon.png "$OUT/pkg/"
cp ../index.html "$OUT/pkg/index.html"

if [ -n "$PROFILE" ]; then
  tizen package -t wgt -s "$PROFILE" -- "$OUT/pkg"
  # Sin || true silencioso: si hay 0 o >1 .wgt debe fallar, no dejar el viejo.
  set -- ./*.wgt
  [ -f "$1" ] || { echo "FALLA: tizen package no genero ningun .wgt" >&2; exit 1; }
  [ "$#" -eq 1 ] || { echo "FALLA: hay varios .wgt en tizen/ ($*); limpia y reintenta" >&2; exit 1; }
  mv -v "$1" ../mus-local.wgt
else
  # Orden fijo y determinista: config.xml primero. Se escribe en $OUT y se
  # mueve al final (atomico): zip sobre un archivo existente ACTUALIZA y
  # conserva el orden viejo, y una interrupcion dejaria un .wgt corrupto.
  (cd "$OUT/pkg" && zip -qr "$OUT/out.wgt" config.xml index.html icon.png)
  mv -v "$OUT/out.wgt" "$TIZEN_DIR/../mus-local.wgt"
  echo "OJO: paquete SIN firmar (la TV requiere firma para instalar)."
fi
echo "OK: $(cd .. && pwd)/mus-local.wgt"
