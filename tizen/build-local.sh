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

PROFILE="${1:-}"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
mkdir -p "$OUT/pkg"
cp config.xml icon.png "$OUT/pkg/"
cp ../index.html "$OUT/pkg/index.html"

if [ -n "$PROFILE" ]; then
  tizen package -t wgt -s "$PROFILE" -- "$OUT/pkg"
  mv *.wgt ../mus-local.wgt 2>/dev/null || true
else
  (cd "$OUT/pkg" && zip -qr "$OLDPWD/../mus-local.wgt" .)
  echo "OJO: paquete SIN firmar (la TV requiere firma para instalar)."
fi
echo "OK: $(cd .. && pwd)/mus-local.wgt"
