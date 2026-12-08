#!/usr/bin/env bash
# Empaqueta mus para Samsung Tizen como .wgt (ZIP con config.xml en la raíz).
#
# Uso:
#   ./build-wgt.sh <host-https> [perfil-firma]
#     <host-https>  URL pública HTTPS donde sirves index.html de mus
#                   (p. ej. https://mus.tudominio.com). Sin barra final.
#     [perfil]      perfil de firma de Tizen Studio (opcional).
#                   Sin perfil se genera el paquete sin firmar (válido para
#                   probar el ZIP; la TV exige firma para instalar).
#
# Instalar en la TV (modo desarrollador):
#   1. En la TV: Apps -> pulsa 1 2 3 4 5 -> Developer Mode ON + IP de tu PC.
#   2. sdb connect <IP-TV>
#   3. tizen install -n mus.wgt -t <device>
set -euo pipefail
cd "$(dirname "$0")"

HOST="${1:?Uso: ./build-wgt.sh <host-https> [perfil]}"
HOST="${HOST%/}"
PROFILE="${2:-}"

OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
mkdir -p "$OUT/pkg"
cp config.xml icon.png "$OUT/pkg/"
sed "s|https://MUS_HOST/index.html|${HOST}/index.html|" index.html > "$OUT/pkg/index.html"

if [ -n "$PROFILE" ]; then
  tizen package -t wgt -s "$PROFILE" -- "$OUT/pkg"
  mv *.wgt ../mus-tizen.wgt 2>/dev/null || mv "$OUT"/*.wgt ../mus-tizen.wgt
else
  (cd "$OUT/pkg" && zip -qr "$OLDPWD/../mus-tizen.wgt" .)
  echo "OJO: paquete SIN firmar (la TV requiere firma para instalar)."
fi
echo "OK: $(cd .. && pwd)/mus-tizen.wgt"
