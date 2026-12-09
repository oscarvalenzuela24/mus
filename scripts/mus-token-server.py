#!/usr/bin/env python3
"""Entrega one-shot de la sesion de Spotify de la PC a mus en la TV (LAN).

Por que existe: mus en Tizen no puede completar el login de Spotify en su
WebView. En su lugar, la PC completa el loopback PKCE (127.0.0.1:8766) y
guarda los tokens en un JSON; este servidor entrega ese par UNA sola vez
a la TV y, por defecto, se apaga.

Seguridad:
  - No sirve nada hasta que pulsas Enter en la PC ("armar"). Sin armar,
    cualquier GET recibe 403 sin token.
  - Ventana corta: tras armar, solo acepta la entrega durante --window
    segundos; despues devuelve 410 y se apaga.
  - One-shot: tras la primera entrega valida no vuelve a entregar.
  - La entrega exige IP privada (LAN) y Host esperado (bind:puerto);
    binds publicos solo con --allow-public-bind explicito.
  - Valida que el JSON tenga access_token Y refresh_token antes de servir.
  - No imprime tokens ni el contenido del archivo. Solo metadatos.

Keepalive (rotacion de refresh): Spotify rota el refresh_token en cada
refresco. Si la TV refresca con la copia de la PC y nadie persiste el par
nuevo, la copia de la PC muere (invalid_grant) y re-tomar la sesion
reimporta un refresh muerto. Con --keepalive-seconds N, tras entregar el
servidor se queda N segundos aceptando SOLO actualizaciones del par ya
entregado (GET /mus-update.json?access_token=...&refresh_token=...
&update_secret=...), desde IPs privadas, con el secreto aleatorio que
solo recibio la TV en la entrega y exigiendo que el refresh entrante sea
el ultimo conocido; persiste el archivo (0600, atomico con fsync). mus
en Tizen empuja el par rotado automaticamente si la sesion vino de LAN
(sp_lan + sp_lan_secret en su localStorage). Sin --keepalive-seconds el
comportamiento es el one-shot clasico.

Uso tipico:
  1. En la PC: login loopback de Spotify -> guarda tokens en el JSON.
  2. En la TV: mus -> "Tomar sesion de la PC" (reintenta ~30 s).
  3. En la PC: python3 scripts/mus-token-server.py --keepalive-seconds 1800
     y Enter al armar.

El cliente de mus apunta a http://192.168.3.193:18766/mus-token.json
(index.html, takeLanSession). Cambia --ip/--port solo si cambias el cliente.
"""
import argparse
import hmac
import ipaddress
import json
import os
import secrets
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

STATE = {
    "armed_until": 0.0,
    "served": False,
    "served_at": 0.0,
}
STATE_LOCK = threading.Lock()


def _expires_int(v) -> int:
    try:
        return max(60, min(86400, int(v)))
    except Exception:
        return 3600


def minimal(data: dict) -> bytes:
    out = {
        "access_token": data["access_token"],
        "refresh_token": data["refresh_token"],
        "expires_in": _expires_int(data.get("expires_in", 3600)),
    }
    if data.get("scope"):
        out["scope"] = data["scope"]
    return json.dumps(out).encode()


def load_tokens(path: Path) -> bytes:
    if path.is_symlink():
        raise SystemExit(f"FALLA: {path} es un symlink; usa el fichero real de tokens.")
    try:
        mode = path.stat().st_mode & 0o777
        if mode & 0o077:
            try:
                path.chmod(0o600)
            except OSError:
                raise SystemExit(f"FALLA: {path} tiene permisos {oct(mode)} y no se pudo corregir a 0600; chmod 600 \"{path}\" y reintenta.")
            if path.stat().st_mode & 0o077:
                raise SystemExit(f"FALLA: {path} sigue legible por grupo/otros tras chmod 600; no se sirve nada.")
            print(f"Permisos de {path} corregidos a 0600.", file=sys.stderr)
    except SystemExit:
        raise
    except OSError:
        pass
    data = json.loads(path.read_text())
    if not isinstance(data, dict) or not data.get("access_token") or not data.get("refresh_token"):
        raise SystemExit(f"FALLA: {path} no tiene access_token+refresh_token; no se sirve nada.")
    return minimal(data)


def persist(path: Path, access: str, refresh: str, expires, scope: str = "") -> None:
    out = {
        "access_token": access,
        "refresh_token": refresh,
        "expires_in": _expires_int(expires),
        "token_type": "Bearer",
    }
    if scope:
        out["scope"] = scope
    fd, tmp_name = tempfile.mkstemp(dir=str(path.parent), prefix=".mus-tokens-", suffix=".tmp")
    tmp = Path(tmp_name)
    try:
        with os.fdopen(fd, "w") as fh:
            fh.write(json.dumps(out))
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
        try:
            dir_fd = os.open(str(path.parent), os.O_RDONLY)
            try:
                os.fsync(dir_fd)
            finally:
                os.close(dir_fd)
        except OSError:
            pass
    except BaseException:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


class Handler(BaseHTTPRequestHandler):
    timeout = 5
    tokens: bytes = b""
    file_path: Path = Path("/tmp/opencode/spotify-tokens.json")
    keepalive_seconds: int = 0
    update_secret: str = ""
    bind_ip: str = ""
    bind_port: int = 18766
    server_ref = None

    def _send(self, code: int, body: bytes = b"", ctype: str = "text/plain", extra=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _shutdown_soon(self):
        threading.Thread(target=self.server_ref.shutdown, daemon=True).start()

    def _client_is_private(self) -> bool:
        try:
            ip = ipaddress.ip_address(self.client_address[0])
            return bool(ip.is_private or ip.is_loopback)
        except Exception:
            return False

    def _host_ok(self) -> bool:
        host = (self.headers.get("Host") or "").strip()
        allowed = {
            f"{self.bind_ip}:{self.bind_port}",
            self.bind_ip,
            f"127.0.0.1:{self.bind_port}",
            "127.0.0.1",
            f"localhost:{self.bind_port}",
            "localhost",
        }
        return host in allowed

    def _current_refresh(self) -> str:
        try:
            return str(json.loads(self.tokens).get("refresh_token", ""))
        except Exception:
            return ""

    def _update(self, qs: dict):
        # Solo tras entregar, solo en ventana keepalive, solo LAN privada,
        # con secreto de la entrega y refresco encadenado al ultimo conocido.
        with STATE_LOCK:
            served = STATE["served"]
            served_at = STATE["served_at"]
        if not served or self.keepalive_seconds <= 0:
            self._send(410 if served else 403, b"gone" if served else b"not armed")
            return
        if time.time() > served_at + self.keepalive_seconds:
            self._send(410, b"gone")
            self._shutdown_soon()
            return
        if not self._client_is_private() or not self._host_ok():
            self._send(403, b"forbidden")
            return
        access = (qs.get("access_token") or [""])[0]
        refresh = (qs.get("refresh_token") or [""])[0]
        presented = (qs.get("presented_refresh") or [""])[0]
        secret = (qs.get("update_secret") or [""])[0]
        expires = (qs.get("expires_in") or ["3600"])[0]
        if not access or not refresh or not presented or len(access) > 8192 or len(refresh) > 8192 or len(secret) > 8192 or len(presented) > 8192:
            self._send(400, b"missing token params")
            return
        if not hmac.compare_digest(secret, self.update_secret):
            self._send(403, b"forbidden")
            return
        # El refresh presentado a Spotify debe ser el ultimo conocido: eso
        # encadena la rotacion (el nuevo par solo se acepta si viene de
        # canjear el par vigente, no de un par inventado).
        # Atomico bajo STATE_LOCK: validar contra el par vigente y persistir
        # sin que otro update concurrente se cuele entre ambas operaciones.
        with STATE_LOCK:
            if not hmac.compare_digest(presented, self._current_refresh()):
                self._send(403, b"forbidden")
                return
            persist(self.file_path, access, refresh, expires, (qs.get("scope") or [""])[0])
            self.tokens = minimal({"access_token": access, "refresh_token": refresh, "expires_in": expires})
        self._send(200, b'{"ok":true}', "application/json", {"Access-Control-Allow-Origin": "*"})
        print("Par rotado persistido desde la TV.", flush=True)

    def do_GET(self):
        parsed = urlparse(self.path)
        if parsed.path == "/mus-update.json":
            self._update(parse_qs(parsed.query, max_num_fields=8))
            return
        if parsed.path != "/mus-token.json":
            self._send(404)
            return
        if not self._client_is_private() or not self._host_ok():
            self._send(403, b"forbidden")
            return
        with STATE_LOCK:
            if STATE["served"]:
                code = 410
            elif time.time() > STATE["armed_until"]:
                code = 410 if STATE["armed_until"] else 403
            else:
                STATE["served"] = True
                STATE["served_at"] = time.time()
                code = 200
        if code == 410:
            self._send(410, b"gone")
            if not STATE["served"]:
                pass
            return
        if code == 403:
            self._send(403, b"not armed")
            return
        payload = json.loads(self.tokens)
        payload["mus_update_secret"] = self.update_secret
        body = json.dumps(payload).encode()
        self._send(200, body, "application/json", {"Access-Control-Allow-Origin": "*"})
        if self.keepalive_seconds > 0:
            print(f"Sesion entregada una vez. Keepalive {self.keepalive_seconds}s para pares rotados.", flush=True)
        else:
            print("Sesion entregada una vez. Apagando servidor.", flush=True)
            self._shutdown_soon()

    def log_message(self, *args):  # nunca registrar paths con tokens ni el contenido
        pass


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--file", default="/tmp/opencode/spotify-tokens.json",
                    help="JSON con access_token/refresh_token (default: %(default)s)")
    ap.add_argument("--ip", default="192.168.3.193", help="IP LAN de esta PC (default: %(default)s)")
    ap.add_argument("--port", type=int, default=18766)
    ap.add_argument("--window", type=int, default=120,
                    help="Segundos que acepta la entrega tras armar (default: %(default)s)")
    ap.add_argument("--keepalive-seconds", type=int, default=0,
                    help="Tras entregar, segundos aceptando /mus-update.json del par rotado (default: 0 = apagado one-shot)")
    ap.add_argument("--arm-immediately", action="store_true",
                    help="Armar sin esperar Enter (solo pruebas locales en tu red de confianza)")
    ap.add_argument("--allow-public-bind", action="store_true",
                    help="Permitir bind no privado (inseguro: cualquiera con la ventana abierta se lleva la sesion)")
    args = ap.parse_args()

    try:
        bind_ip = ipaddress.ip_address(args.ip)
    except ValueError:
        print(f"FALLA: --ip {args.ip!r} no es una IP valida.", file=sys.stderr)
        return 2
    if bind_ip.is_unspecified and not args.allow_public_bind:
        print("FALLA: --ip 0.0.0.0 ataria a todas las interfaces; usa tu IP LAN o --allow-public-bind.", file=sys.stderr)
        return 2
    if not (bind_ip.is_private or bind_ip.is_loopback) and not args.allow_public_bind:
        print("FALLA: --ip no es privada; usa tu IP LAN o --allow-public-bind explicito.", file=sys.stderr)
        return 2

    Handler.file_path = Path(args.file)
    Handler.tokens = load_tokens(Handler.file_path)
    Handler.keepalive_seconds = max(0, args.keepalive_seconds)
    Handler.update_secret = secrets.token_urlsafe(24)
    Handler.bind_ip = args.ip
    Handler.bind_port = args.port
    server = ThreadingHTTPServer((args.ip, args.port), Handler)
    Handler.server_ref = server
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    print(f"mus-token-server escuchando en http://{args.ip}:{args.port}/mus-token.json")
    print("Sin armar no entrega nada (403).", flush=True)

    try:
        if not args.arm_immediately:
            print("En la TV abre mus > Tomar sesion de la PC. Cuando este esperando, pulsa Enter aqui para armar (Ctrl+C cancela).", flush=True)
            line = sys.stdin.readline()
            if not line:
                server.shutdown()
                print("Sin terminal interactiva: usa --arm-immediately solo en pruebas.", file=sys.stderr)
                return 2

        STATE["armed_until"] = time.time() + args.window
        print(f"ARMADO por {args.window}s: esperando UN solo GET de la TV...", flush=True)

        while not STATE["served"]:
            if time.time() > STATE["armed_until"]:
                print("Ventana expirada sin entrega. Apagando.", flush=True)
                server.shutdown()
                return 1
            if not thread.is_alive():
                break
            time.sleep(0.25)

        if STATE["served"] and Handler.keepalive_seconds > 0:
            end = STATE["served_at"] + Handler.keepalive_seconds
            print(f"Keepalive activo hasta agotar {Handler.keepalive_seconds}s desde la entrega (Ctrl+C apaga).", flush=True)
            while time.time() < end and thread.is_alive():
                time.sleep(0.25)
            server.shutdown()
        thread.join()
        return 0 if STATE["served"] else 1
    except KeyboardInterrupt:
        server.shutdown()
        print("Cancelado. Nada mas se entrega.")
        return 130


if __name__ == "__main__":
    raise SystemExit(main())
