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
TIZEN_DIR="$(pwd)"

HOST="${1:?Uso: ./build-wgt.sh <host-https> [perfil]}"
HOST="${HOST%/}"
case "$HOST" in
  https://*) ;;
  *) echo "FALLA: el host debe empezar por https:// (sin barra final)" >&2; exit 1 ;;
esac
case "$HOST" in
  *" "*|*"|"*|*"&"*|*"\\"*) echo "FALLA: host con caracteres no permitidos" >&2; exit 1 ;;
esac
PROFILE="${2:-}"

OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
mkdir -p "$OUT/pkg"
cp config.xml icon.png "$OUT/pkg/"
sed "s|https://MUS_HOST/index.html|${HOST}/index.html|" index.html > "$OUT/pkg/index.html"
if grep -q "MUS_HOST" "$OUT/pkg/index.html"; then
  echo "FALLA: el placeholder MUS_HOST no se reemplazo en tizen/index.html" >&2; exit 1
fi

if [ -n "$PROFILE" ]; then
  tizen package -t wgt -s "$PROFILE" -- "$OUT/pkg"
  set -- ./*.wgt
  [ -f "$1" ] || { echo "FALLA: tizen package no genero ningun .wgt" >&2; exit 1; }
  [ "$#" -eq 1 ] || { echo "FALLA: hay varios .wgt en tizen/ ($*); limpia y reintenta" >&2; exit 1; }
  mv -v "$1" ../mus-tizen.wgt
else
  (cd "$OUT/pkg" && zip -qr "$OUT/out.wgt" config.xml index.html icon.png)
  mv -v "$OUT/out.wgt" "$TIZEN_DIR/../mus-tizen.wgt"
  echo "OJO: paquete SIN firmar (la TV requiere firma para instalar)."
fi
echo "OK: $(cd .. && pwd)/mus-tizen.wgt"
