#!/usr/bin/env bash
# Única fuente web: ../index.html (raíz del proyecto).
# Sin argumentos: copia a los shells y verifica que las tres copias coincidan.
# Con --check: solo verifica hashes, NO sobrescribe nada.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/index.html"
ANDROID_ASSET="$ROOT/android/app/src/main/assets/index.html"
IOS_WEB="$ROOT/ios/web/index.html"

[ -f "$SRC" ] || { echo "Falta $SRC" >&2; exit 1; }

if command -v sha256sum >/dev/null 2>&1; then
  sum() { sha256sum "$1" | awk '{print $1}'; }
else
  sum() { shasum -a 256 "$1" | awk '{print $1}'; }
fi

if [ "$#" -gt 0 ] && [ "${1:-}" != "--check" ]; then
  echo "Uso: $0 [--check] (sin argumentos: sincroniza)" >&2
  exit 2
fi

if [ "${1:-}" = "--check" ]; then
  a="$(sum "$SRC")"; b="$(sum "$ANDROID_ASSET")"; c="$(sum "$IOS_WEB")"
  if [ "$a" != "$b" ] || [ "$a" != "$c" ]; then
    echo "ERROR: las copias web no coinciden (root=$a android=$b ios=$c)" >&2
    echo "Ejecuta ./scripts/sync-web.sh para sincronizar." >&2
    exit 1
  fi
  echo "copias web OK (check) ($a)"
  exit 0
fi

mkdir -p "$(dirname "$ANDROID_ASSET")" "$(dirname "$IOS_WEB")"
cp "$SRC" "$ANDROID_ASSET"
cp "$SRC" "$IOS_WEB"

a="$(sum "$SRC")"; b="$(sum "$ANDROID_ASSET")"; c="$(sum "$IOS_WEB")"
if [ "$a" != "$b" ] || [ "$a" != "$c" ]; then
  echo "ERROR: las copias web no coinciden" >&2
  exit 1
fi
echo "web sincronizada OK ($a)"
