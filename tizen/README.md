# mus para Samsung Tizen — local (sin web) y alojado (HTTPS)

Hay dos paquetes en `tizen/`:

| Paquete | Cómo corre | Audio en la TV | Login |
|---|---|---|---|
| `mus-local.wgt` (`build-local.sh`) | Todo dentro del `.wgt` (`file://`) | Solo si el SDK se registra desde `file://` en tu modelo (ver abajo) | Esquema `mus://callback` vía Application Control (frágil en apps nuevas de Spotify) o Connect sin audio local |
| `mus-tizen.wgt` (`build-wgt.sh <host>`) | Carcasa + iframe HTTPS | Sí: mismo contexto seguro que Fire TV | Redirect HTTPS del host (registrarlo en Spotify) |

## Por qué el local puede no sonar

- `file://` **sí** es contexto seguro en la especificación (potencialmente
  trustworthy): `isSecureContext === true` y `crypto.subtle` debería existir.
- Pero hay dos riesgos reales en un `.wgt`:
  1. La **CSP por defecto** de Tizen (`default-src *; script-src 'self'`) bloquea
     el `sdk.scdn.co` externo. El `config.xml` local ya la relaja con
     `tizen:content-security-policy` permisiva.
  2. El **iframe del SDK** crea un documento cross-origin: fuera de contexto
     seguro si el padre no lo es. Con `file://` el padre sí es seguro según spec,
     pero el motor de Samsung puede comportarse distinto (hay reportes de que
     el SDK no conecta como app empaquetada y sí servido por HTTPS).

Conclusión honesta: **la interfaz local funciona siempre; el audio local en la
Samsung depende del motor**. Si no registra, mus sigue mandando por Connect a
la app oficial de Spotify de la TV/Alexa/Fire TV.

## Paquete local (sin subir ninguna web)

```bash
cd tizen
./build-local.sh              # sin firmar (verifica el ZIP)
./build-local.sh MiPerfil     # firmado con Tizen Studio
```

1. En la TV: Apps → teclea **1 2 3 4 5** → Developer Mode ON + IP de tu PC; reinicia.
2. `sdb connect <IP-TV>` y `tizen install -n mus-local.wgt -t <device>`.

Sin perfil de certificado la TV rechaza la instalación. Crea el perfil en
Tizen Studio → Certificate Manager (cuenta Samsung gratis).

## Login en modo local

Ruta real en la TV (file://): al pulsar **Conectar** en Tizen se abre el
panel QR (`spotifyLoginCode`): el teléfono completa el login de Spotify con
redirect `http://127.0.0.1:8766/callback` (registrado en el dashboard) y el
`code=` de la dirección de error se pega en la TV. Alternativa en la misma
red: botón **Tomar sesión de la PC** (one-shot LAN en la PC). El overlay con
iframe de Spotify no sirve como camino feliz: el clic de "Agree" no puede
sintetizarse dentro de un documento cross-origin y enfocar el iframe deja
sordo al control remoto del padre; el fallback a pantalla completa cae en
el loopback de la propia TV. Esas rutas quedan solo como código residual.

La versión local usa `mus://callback` como redirect (registrarlo en el
dashboard de Spotify). Spotify todavía acepta esquemas personalizados en
proyectos anteriores a abril 2025, pero reportes recientes muestran
`Insecure redirect URI` en apps nuevas. Alternativas si falla:

- **Connect sin login en la TV**: inicia sesión una vez en mus (Android/iOS/web)
  con la misma cuenta; el refresh token no se comparte entre equipos, así que
  en la TV hay que entrar sí o sí con redirect propio.
- **Host HTTPS local** (tu PC): `mus-tizen.wgt` con tu PC sirviendo HTTPS
  válido en la red de casa. Sin subir nada a internet, pero con certificado
  confiable por la TV.

### Sesión LAN desde la PC (one-shot, con el servidor del repo)

`scripts/mus-token-server.py` entrega la sesión guardada en la PC
(en `/tmp/opencode/spotify-tokens.json` por defecto) **una sola vez**:
no sirve nada hasta pulsar Enter en la PC, expira a los 120 s y se apaga
tras la entrega. Sirve solo `access_token`/`refresh_token`/`expires_in`.

```bash
python3 scripts/mus-token-server.py --keepalive-seconds 1800   # escucha y espera el Enter
# En la TV: mus > Conectar > Tomar sesion de la PC, y en la PC pulsa Enter.
```

Con `--keepalive-seconds`, tras entregar el servidor acepta solo
actualizaciones del par ya entregado (`/mus-update.json`, IPs privadas) y
persiste el archivo: como Spotify rota el `refresh_token` en cada
refresco, mus en la TV empuja el par nuevo y el archivo de la PC nunca
queda con un refresh muerto. Sin esa bandera, el servidor se apaga tras
la entrega (one-shot clasico) y la copia de la PC puede morir si la TV
refresca primero.

El cliente (`takeLanSession` en `index.html`) apunta a
`http://192.168.3.193:18766/mus-token.json`, con timeout de 4 s por intento
y exige `refresh_token`. No usar el prototipo viejo de `/tmp` (servia
siempre y con flag persistente).

> El `mus-tizen.wgt` viejo de la raiz se elimino: traia el paquete invalido
> `mus.phonebox` (12 caracteres). Regeneralo con `tizen/build-wgt.sh <host>`.

## Qué probar primero (en este orden)

1. mus abre a pantalla completa y navega con el mando (Return 101, Back 10009).
2. Pulsas conectar: ¿abre Spotify o da error de redirect?
3. *Escuchar en* → diagnóstico: `Contexto seguro`, `Widevine (audio)`,
   `Reproductor local: listo/no listo`, `Último error SDK`.
4. Conecta o suena algo: si el SDK registra (`listo`), hay audio en la TV.
