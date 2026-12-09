#!/usr/bin/env bash
# Verificación rápida del proyecto mus (sin instalar nada en dispositivos).
# Uso: ./scripts/verify.sh [android|tizen|ios-web|all]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="${1:-all}"
case "$MODE" in
  all|android|tizen|ios-web) ;;
  *) echo "Uso: $0 [android|tizen|ios-web|all]" >&2; exit 2 ;;
esac
cd "$ROOT"

TMPD="$(mktemp -d)"
_had_wgt=0
restore_wgt(){ if [ "$_had_wgt" = 1 ]; then cp "$TMPD/backup.wgt" mus-local.wgt 2>/dev/null || true; fi; }
trap restore_wgt EXIT
trap 'restore_wgt; exit 130' INT TERM

fail() { echo "FALLA: $*" >&2; exit 1; }

echo "== Sintaxis JS (script principal) =="
python3 - "$TMPD" <<'PY'
import re, pathlib, sys
src = pathlib.Path('index.html').read_text(errors='ignore')
scripts = re.findall(r'<script>(.*?)</script>', src, re.S)
if not scripts:
    raise SystemExit('sin <script> en index.html')
for i, sc in enumerate(scripts):
    pathlib.Path(sys.argv[1], f'mus-script-{i}.js').write_text(sc)
print(f'scripts: {len(scripts)}')
PY
for f in "$TMPD"/mus-script-*.js; do node --check "$f"; done
echo "JS OK"

echo "== Sintaxis JS (SDK local) y shell =="
for f in android/app/src/main/assets/sdk/*.js; do node --check "$f"; done
for f in scripts/*.sh tizen/*.sh; do bash -n "$f"; done
echo "SDK/shell OK"

echo "== Servidor de sesion LAN =="
python3 -m py_compile scripts/mus-token-server.py
echo "mus-token-server.py OK"

echo "== Copias web (solo chequeo, no sobrescribe) =="
./scripts/sync-web.sh --check

if [ "$MODE" = "android" ] || [ "$MODE" = "all" ]; then
  echo "== Android: assembleDebug =="
  cd "$ROOT/android"
  JAVA_HOME="${JAVA_HOME:-$HOME/development/jdk-21.0.12+8}" ./gradlew :app:assembleDebug --console=plain
  cd "$ROOT"
  test -f android/app/build/outputs/apk/debug/app-debug.apk || fail "no se generó app-debug.apk"
  echo "Android OK: android/app/build/outputs/apk/debug/app-debug.apk"
fi

if [ "$MODE" = "tizen" ] || [ "$MODE" = "all" ]; then
  echo "== Tizen: paquete local (sin firmar, solo verificación) =="
  # No pisar un mus-local.wgt firmado que viva en la raiz: respaldar en TMPD
  # y restaurar SIEMPRE (trap EXIT/INT/TERM), tambien si el build falla.
  if [ -f mus-local.wgt ]; then cp mus-local.wgt "$TMPD/backup.wgt"; _had_wgt=1; fi
  ./tizen/build-local.sh >"$TMPD/tizen-build.log" 2>&1 || { cat "$TMPD/tizen-build.log"; fail "falló build-local.sh"; }
  python3 - <<'PY'
import zipfile, xml.etree.ElementTree as ET
z = zipfile.ZipFile('mus-local.wgt')
names = z.namelist()
for required in ('config.xml', 'index.html', 'icon.png'):
    assert required in names, f'falta {required} en .wgt'
assert names[0] == 'config.xml', f'orden ZIP inesperado: {names}'
ET.fromstring(z.read('config.xml').decode())
ix = z.read('index.html').decode(errors='replace')
assert 'spLoginLan' in ix, 'falta botón LAN en el paquete Tizen'
assert '192.168.3.193:18766' in ix, 'falta endpoint LAN en el paquete Tizen'
print('Tizen OK:', names)
PY
fi

if [ "$MODE" = "ios-web" ] || [ "$MODE" = "all" ]; then
  echo "== iOS web: sincronía + chequeos de proyecto (el IPA se compila en GitHub Actions) =="
  test -f ios/web/index.html || fail "falta ios/web/index.html"
  grep -q 'sdk.scdn.co/spotify-player.js' ios/web/index.html || fail "falta la carga del SDK en ios/web/index.html"
  grep -A2 'UIBackgroundModes' ios/project.yml | grep -q 'audio' || fail "UIBackgroundModes sin audio en project.yml"
  grep -q '"17.0"' ios/project.yml || fail "deploymentTarget 17.0 no encontrado en project.yml"
  grep -q 'callbackURLScheme: "mus"' ios/Shell/WebShell.swift || fail "scheme mus no encontrado en WebShell.swift"
  grep -q "mus://callback" index.html || fail "redirect mus://callback no encontrado en index.html"
  echo "iOS web OK"
fi

echo "verify OK ($MODE)"
