# mus para Samsung Tizen (TV) — qué es esto y cómo va

`mus-tizen.wgt` es el paquete para instalar en la Samsung UN75AU8200F.
La carcasa (`index.html` de esta carpeta) carga la UI real de mus en un
iframe a pantalla completa, servida por **HTTPS** desde un host compatible.

## Por qué así (no todo empaquetado)

Como app `.wgt`, el código corre en `file://` **sin contexto seguro**:
`crypto.subtle` y el Web Playback SDK no funcionan ahí (el SDK ni se
registra). Samsung sí soporta Widevine Modular L1 desde Tizen 6.5
(2022) y EME, así que sirviendo la misma web por HTTPS mus suena dentro
de la TV igual que en la Fire TV. Limitaciones de esta vía:

- El login PKCE vuelve a la **URL HTTPS del host**: hay que registrarla
  como redirect URI en el dashboard de Spotify (abajo).
- Sin puente nativo: **descargas de audio no disponibles** (no hay dónde
  guardar ficheros ni resolver Innertube en el TV). Todo lo demás es la
  misma web: Home, playlists, letras, Connect, rescates por la web.
- El host debe ser HTTPS válido (sin certificado autofirmado).

## Host compatible (elige una vía)

La web es un único fichero estático (`../index.html`). Sirve esa carpeta:

- **Cloudflare Pages / Netlify / Vercel / GitHub Pages**: sube `index.html`
  y obtienes una URL `https://…`. Esa URL es el host.
- **Tu PC en la red local (temporal)**: un servidor HTTPS local en la PC
  (p. ej. `npx serve` con certificado, o Caddy). La TV debe poder
  resolverlo; para probar rápido sirve, pero el login exige que la URL
  exacta esté registrada en Spotify.

## Registrar el redirect en Spotify

1. developer.spotify.com/dashboard → tu app → Settings.
2. Añade a **Redirect URIs** (exacto, sin barra final):
   `https://TU_HOST/index.html`
3. Guarda. (Deja los redirects de Android/iOS; se acumulan sin problema.)

## Empaquetar e instalar

```bash
cd tizen
./build-wgt.sh https://TU_HOST            # genera ../mus-tizen.wgt sin firmar
./build-wgt.sh https://TU_HOST MiPerfil   # con firma de Tizen Studio
```

1. En la TV: Apps → teclea **1 2 3 4 5** → Developer Mode ON + IP de tu PC;
   reinicia.
2. En la PC (con Tizen Studio CLI): `sdb connect <IP-TV>` y
   `tizen install -n mus-tizen.wgt -t <device>`.

Sin perfil de firma, la TV rechaza el paquete: hace falta un perfil
(autor + distribuidor) creado en Tizen Studio → Certificate Manager
(cuenta Samsung gratis; el distribuidor por defecto solo vale para
emulador/relojes, en TV real suele pedirse el de Samsung). Si
`sdb connect` no ve la TV, revisa que estén en la misma red y que el
modo desarrollador quedó ON tras el reinicio.

## Qué probar primero

1. mus abre a pantalla completa en la TV.
2. Login con Spotify (confirma el redirect registrado).
3. En *Escuchar en* → diagnóstico: `Widevine (audio)` y `Reproductor local`.
   Si dice `listo`, suena el audio **dentro de la Samsung**.
