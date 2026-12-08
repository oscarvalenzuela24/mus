# mus — Resumen del proyecto, estado actual y limitaciones

> Documento de estado al 7 de diciembre de 2026. La APK de referencia es
> `mus-debug.apk` (este directorio). Requiere cuenta **Spotify Premium** (la
> dueña de la app registrada en el Spotify Developer Dashboard, Development Mode).

---

## 1. Qué es mus

Reproductor de música con estética tipo Apple Music (cristal, colores de la
carátula, letras sincronizadas) que funciona en **Fire TV y Android 8+**
(tablet/teléfono), con tres fuentes de reproducción que conviven:

1. **Spotify online (Connect)** — streaming oficial: suena en este equipo, en
   la app de Spotify de la TV, en Alexa, en el móvil o en el PC.
2. **Spotify local en este equipo** — el Web Playback SDK registra este
   dispositivo como «mus» y el audio sale de aquí *(posible desde que la APK
   concede `RESOURCE_PROTECTED_MEDIA_ID` al WebView; sin ese permiso el SDK
   nunca se registraba)*.
3. **Archivos descargados** — copias de audio de YouTube guardadas en
   `Música/mus/`, reproducidas con el reproductor nativo de Android
   (`MediaPlayer`), con su letra y carátula cacheadas. Funcionan offline.

Si Spotify rechaza una pista en este equipo (restricción de plataforma),
**mus la rescata sola desde YouTube** sin que tengas que hacer nada.

## 2. Cómo funciona hoy (arquitectura)

```
┌──────────────────────── APK (Android 8+/Fire OS) ────────────────────────┐
│  MainActivity (WebView a pantalla completa, origen appassets)            │
│   ├─ Puente JS <-> nativo: login, foco D-pad externo, teclado,           │
│   │   pantalla completa, wake-locks, descargas, reproductor local         │
│   ├─ MediaNotifier: notificación multimedia (carátula + controles,       │
│   │   visible en pantalla de bloqueo)                                     │
│   └─ MusService: al barrer la app de recientes cierra TODO               │
│        (notificación fuera + proceso muerto)                              │
└──────────────────────────────────────────────────────────────────────────┘
                              │  (todo el estado vive en el HTML)
┌──────────────────────── index.html (single-file) ────────────────────────┐
│  Login PKCE → tokens en localStorage (refresh automático)                 │
│  Polling a /me/player (3 s sonando / 12 s pausa, respeta Retry-After)     │
│  SDK local + fallback YouTube + descargas Innertube (puente nativo)       │
│  Letras LRCLIB sincronizadas + paleta dinámica de la carátula             │
│  Inicio (se ve todo) · Playlists · Cola · Escuchar en · Descargado        │
│  Calidad gráfica: Automático / Bajo / Medio / Alto / Máximo               │
└──────────────────────────────────────────────────────────────────────────┘
```

### Flujos principales

- **Login**: Authorization Code Flow con PKCE (sin Client Secret en el
  código). Redirects registradas: `phoneboxhub://callback` (APK) y la URL
  `https://…pages.dev/` (web, opcional). Scopes: playback, biblioteca,
  playlists (privadas/colaborativas) y recientes. El refresh token se guarda
  **en cada equipo**; en Development Mode solo caben 5 usuarios (el dueño
  Premium siempre está autorizado).
- **Reproducir online**: eliges en listas/buscador → Spotify suena en el
  dispositivo activo (Connect) o en este equipo (SDK). La UI muestra
  carátula, paleta de color, letra sincronizada y controles por mando.
- **Rescate automático (YouTube)**: si la pista viene marcada no-reproducible
  (`is_playable:false`), si el SDK devuelve `playback_error`, o si un
  dispositivo Connect la **salta** (detectado por sondeo: suena otra a los
  <2,5 s, o no arranca en 12 s, sin que hayas pulsado siguiente), mus la
  busca en YouTube, la descarga y la reproduce **en este equipo**. La pista
  queda *aprendida*: la próxima vez va directo a la copia local, sin probar
  Spotify. Contador «rescates YT» visible en el diagnóstico.
- **Descargar todo**: en una playlist o en Me gusta, un botón baja por tema
  audio (YouTube) + letra (LRCLIB) + carátula guardada como archivo local.
  La vista **«Descargado en este equipo»** los lista con portada, duración,
  badge de letra y borrado individual. Esos archivos suenan **offline**.
- **Notificación del sistema**: sesión multimedia con carátula grande,
  título/artista, seekbar y anterior/play-pause/siguiente; visible en
  bloqueo. Al barrer la app de recientes, `MusService.onTaskRemoved` cancela
  la notificación y mata el proceso (cierre completo). Salir con Home no
  cierra nada: la música sigue, como en cualquier reproductor.
- **Calidad gráfica**: *Automático* detecta por GPU (WebGL), núcleos y
  memoria. *Bajo* = ligero sin efectos · *Medio* = blur solo en superficies
  grandes · *Alto* = cristal completo + animaciones · *Máximo* = extras
  (rebote en paneles, carátula que respira) — en TVs, Alto/Máximo **nunca**
  activan el blur a pantalla completa ni el mesh animado.
- **Arranque**: splash nativo (logo `mus`) → WebView con fondo oscuro (sin
  destello blanco) → marca con pulso → fundido a la app. Si no suena nada al
  abrir, entra directo al **Inicio** a elegir.

## 3. Lo que no podemos hacer (limitaciones honestas)

| Limitación | Por qué |
|---|---|
| **Descargar canciones de Spotify como archivos** | La Web API no ofrece ningún endpoint de descarga. El offline oficial vive cifrado dentro de las apps de Spotify. Lo único descargable es la copia equivalente de YouTube (otra fuente, otra calidad). |
| **Evitar que Spotify rechace una pista en este equipo** | Hay restricciones por plataforma/etiqueta que la API no expone antes de reproducir (`is_playable` es por usuario/mercado, no por plataforma). Solo se detectan al fallar — por eso el rescate es reactivo y la primera vez puede oírse un instante de la pista antes del salto a la copia local. Después queda aprendida. |
| **Mandar el rescate a Alexa u otro dispositivo** | Un archivo local solo puede sonar en el equipo que lo tiene. Si el destino era Alexa y Spotify salta la pista ahí, el rescate suena en la TV/tablet donde está mus. |
| **Dynamic Island / Live Activities de iOS en Android** | No existen en Android. Lo equivalente (y lo implementado) es la notificación multimedia con carátula, que en Android 8+ se ve también en la pantalla de bloqueo. (Las «Live Updates» de Android 16 son otra API, no disponible en Android 8/Fire TV.) |
| **Reproducción en segundo plano garantizada desde el WebView** | Con la pantalla bloqueada o la app en segundo plano, Android puede pausar el WebView. Mitigado con wake/wifi-locks y pantalla siempre encendida en primer plano, pero mus está pensado para estar delante (es una app visual). Lo descargado con MediaPlayer nativo sufre menos este problema, no desaparece del todo si el sistema mata el proceso por batería. |
| **YouTube como fuente es frágil por diseño** | YouTube endurece el bot-wall (PO tokens, `LOGIN_REQUIRED`) sin avisar; las rutas públicas de extracción se rompen periódicamente. El cliente Innertube rota VISIONOS → ANDROID_VR → TVHTML5, pero un cambio nuevo puede tumbarlo hasta actualizar. Además, descargar de YouTube va contra sus Términos (uso personal bajo tu responsabilidad). |
| **Más de 5 usuarios / sin Premium** | Development Mode: máximo 5 cuentas en la lista blanca y la cuenta dueña debe mantener Premium activo; si caduca, la API deja de responder para todos. |
| **iOS** | El SDK local no funciona en Safari iOS (FairPlay) — mus en iOS sería solo la versión web como mando Connect, no probado. |
| **Samsung Tizen (hipotético)** | Según especificaciones de Samsung, Tizen 6.0 trae Chromium 76 con EME y Widevine Modular L1 — este mismo HTML empaquetado como app web Tizen (`.wgt`, privilegios `drmplay`/`tv.audio`, sideload en modo desarrollador) debería registrar el dispositivo local. No probado en hardware real. |

## 4. Problemas conocidos / pendientes

- **Primer salto con blip**: la primera vez que una pista restringida suena, se oye <1 s de Spotify antes del rescate. Queda aprendida (memoria por equipo) y no vuelve a pasar con esa pista.
- **Innertube puede romperse** si YouTube cambia alguna cosa; el error se ve en pantalla (toast/nota con el motivo) en vez de fallar en silencio.
- **Registro fantasma tras renombrar**: el nombre viejo de mus puede seguir en la lista de dispositivos unos minutos hasta que caduca su registro en Spotify.
- **Cierre por barrido**: implementado vía `MusService.onTaskRemoved` (patrón estándar); en Fire OS no se pudo verificar por ADB (sin comando `remove-task`), pendiente de confirmación visual en la tablet barriendo de recientes.
- **Crash transitorio del renderer** visto una vez tras reinstalar (pantalla negra que se resuelve reabriendo la app). Sin causa reproducida.
- **Emparejado YouTube**: una búsqueda puede traer un vídeo distinto (versión/en directo); el emparejado usa título + artista + duración, pero no es perfecto.

## 5. Instalación y compilación

```bash
# APK (requiere JDK 17+; en esta máquina: ~/development/jdk-21.0.12+8)
cd phonebox-spotify-app/android
JAVA_HOME=$HOME/development/jdk-21.0.12+8 ./gradlew :app:assembleDebug
# APK resultante: app/build/outputs/apk/debug/app-debug.apk (copia en ../mus-debug.apk)

# Instalar en Fire TV por red (mismo WiFi, depuración ADB activada en la TV)
adb connect <IP-DE-LA-TV>:5555
adb install -r mus-debug.apk

# Instalar en tablet Android 8: copiar mus-debug.apk y abrirla
# (permitir "instalar aplicaciones desconocidas" para el explorador/archivos)
# minSdk 25 = Android 7.1.1 (Fire OS 6) en adelante; targetSdk 34.
```

Registros previos (cuentas tuyas, una sola vez): app en
<https://developer.spotify.com/dashboard> con Premium — nombre `mus`,
redirects `phoneboxhub://callback` y la URL de Cloudflare Pages si publicas
la web (`https://<subdominio>.pages.dev/`), APIs Web API + Web Playback SDK;
el **Client ID** ya va integrado en el código (es público; el Secret no se usa).

## 6. Mapa del código

| Archivo | Qué contiene |
|---|---|
| `index.html` | Toda la app: estilos (tokens de tiempo, tiers), Inicio/paneles, login PKCE, polling, SDK, fallback, descargas JS, buscador, cola, volumen, notificación (pushMedia) |
| `android/.../MainActivity.java` | WebView + puente JS↔nativo (login, teclado, wake-locks, fullscreen, descargas, reproductor local nativo, foco de audio) |
| `android/.../MediaNotifier.java` | MediaSession + notificación multimedia (canal, metadatos, carátula, acciones) |
| `android/.../Innertube.java` | Cliente Innertube mínimo: visitorData, rotación de clientes, resolución y descarga por rangos |
| `android/.../MusService.java` | Centinela de cierre: `onTaskRemoved` → cancela notificación y mata el proceso |
| `android/build.gradle`, `app/build.gradle`, `settings.gradle` | Gradle (AGP 9.5.3 / Gradle 9.6, sin dependencias de terceros) |
| `android/app/src/main/AndroidManifest.xml` | Permisos (internet, wake/wifi), service, activity TV+móvil, deep-link OAuth |
| `android/app/src/main/res/...` | Icono, banner Fire TV (320×180) y pantallas de arranque |

### Puente `window.NativeBridge` (JS → nativo)
`isTv()` · `deviceModel()` · `openAuth(url)` · `openExternal(url)` ·
`consumeCode()` · `clearHistory()` · `setPanelOpen(b)` · `setFullscreen(b)` ·
`showKeyboard()/hideKeyboard()` · `setKeepAwake(b)` · `playLocalFileNative(f)` ·
`pauseLocalNative()/resumeLocalNative()/seekLocalNative(ms)/stopLocalNative()` ·
`localState()` · `ytDownload(videoId, base)` → `downloadStatus(id)` ·
`listDownloads()` · `deleteDownload(name)` · `saveFile(name, base64)` ·
`setMediaInfo(...)` · `clearMedia()`

### Nativo → JS (callbacks)
`window.__spotifyCode(code)` (login) · `window.__mediaCommand(cmd)`
(notificación) · `window.__localNativeReady/Ended/Error(msg)` (reproductor local)

---

## Anexo: código fuente completo

> Las fuentes woff2 incrustadas en el HTML se representan como
> `<WOFF2 EMBEDIDO>` para que este documento siga siendo legible; el archivo
> real (`index.html`) las trae en base64.


### `index.html`

```html
<!DOCTYPE html>
<html lang="es">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="theme-color" content="#000000">
<title>mus</title>
<style>
/* SF Pro del lock, subseteada a latín+símbolos y embebida */
@font-face{font-family:'SF Pro Display';font-style:normal;font-weight:700;font-display:swap;src:url(data:font/woff2;base64,<WOFF2 EMBEDIDO>) format('woff2')}
@font-face{font-family:'SF Pro Text';font-style:normal;font-weight:400;font-display:swap;src:url(data:font/woff2;base64,<WOFF2 EMBEDIDO>) format('woff2')}
@font-face{font-family:'SF Pro Text';font-style:normal;font-weight:500;font-display:swap;src:url(data:font/woff2;base64,<WOFF2 EMBEDIDO>) format('woff2')}
@font-face{font-family:'SF Pro Text';font-style:normal;font-weight:700;font-display:swap;src:url(data:font/woff2;base64,<WOFF2 EMBEDIDO>) format('woff2')}
:root {
  --bg-base: #050608;
  --card-bg: linear-gradient(145deg, rgba(26, 28, 36, 0.85), rgba(12, 14, 19, 0.95));
  --card-border: rgba(255, 255, 255, 0.08);
  --text-primary: #ffffff;
  --text-secondary: rgba(255, 255, 255, 0.62);
  --text-tertiary: rgba(255, 255, 255, 0.38);
  --dim: rgba(255,255,255,.55);

  --color-cpu: #ff375f;
  --color-ram: #30d158;
  --color-gpu: #bf5af2;
  --color-net: #0a84ff;
  --color-vram: #5e5ce6;
  --color-ping: #ffd60a;

  --p1: #1b2a4a; --p2: #3a2440; --p3: #402030; --p4: #102838; --p5: #24304a;
  --edge: #7c8cff; --edge-glow: rgba(124,140,255,.5); --veil-a: .27;
  --u: 1; --art: 300px; --lyrw: 600px; --colgap: 100px;

  --font: "SF Pro Text", "SF Pro Display", -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Noto Sans", sans-serif;
  --font-big: "SF Pro Display", "SF Pro Text", -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, "Noto Sans", sans-serif;
  --spring: cubic-bezier(0.22, 1, 0.36, 1);
  --d1: .16s; --d2: .28s; --d3: .45s; --d-amb: .9s;
}

* { box-sizing: border-box; margin: 0; -webkit-tap-highlight-color: transparent; }
html, body { height: 100%; overflow: hidden; background: transparent; color: var(--text-primary); font-family: var(--font); -webkit-font-smoothing: antialiased; }

/* Fondo: mesh de color estático generado por canción (sin carátula: el iframe no puede leer sus píxeles). */
#bgs { position: fixed; inset: 0; overflow: hidden; z-index: 0; contain: strict; transition: opacity var(--d-amb) var(--spring);
  background:
    radial-gradient(60% 60% at 15% 20%, var(--p1), transparent 70%),
    radial-gradient(62% 62% at 86% 24%, var(--p2), transparent 72%),
    radial-gradient(60% 60% at 78% 86%, var(--p3), transparent 70%),
    radial-gradient(58% 58% at 16% 82%, var(--p4), transparent 70%),
    radial-gradient(50% 50% at 55% 55%, var(--p5), transparent 75%),
    #050608; }
.mesh { position: absolute; inset: 0; opacity: 0; transition: opacity var(--d-amb) ease; }
.mesh.on { opacity: 1; }
html.lite .mesh { transition-duration: var(--d3); }
#veil { position: fixed; inset: 0; z-index: 1; pointer-events: none; transition: opacity .8s;
  background: rgba(0,0,0,var(--veil-a, .27)); }
html.hub #bgs, html.hub #veil { opacity: 0; }

html.booting #hub, html.booting #info, html.booting #lyr, html.booting #clock { visibility: hidden; }
html.booting #app { background: #000; }
#app { position: relative; z-index: 2; height: 100%; display: grid; grid-template-columns: 1fr; grid-template-rows: auto minmax(0,1fr); padding: 3.5vmin; gap: 2vmin; }

/* ================= HUB (modo sin música): mismo cristal que la cápsula ================= */
:root { --glass: linear-gradient(180deg, rgba(255,255,255,.15), rgba(255,255,255,.045)), radial-gradient(120% 60% at 50% 0%, rgba(255,255,255,.10), rgba(255,255,255,0) 60%); }
.hg { position: relative; background: var(--glass); border: 1px solid rgba(255,255,255,.14); border-radius: calc(26px * var(--u));
  box-shadow: inset 0 1px 0 rgba(255,255,255,.30), 0 calc(12px * var(--u)) calc(26px * var(--u)) rgba(0,0,0,.35); }
html.ready .hg { animation: hubIn var(--d3) var(--spring) both; }
.hg::before { content: ""; position: absolute; left: calc(26px * var(--u)); right: calc(26px * var(--u)); top: 1px; height: 1px; pointer-events: none; background: linear-gradient(90deg, transparent, rgba(255,255,255,.5), transparent); }
html.rich .hg { -webkit-backdrop-filter: blur(12px) saturate(140%); backdrop-filter: blur(12px) saturate(140%); }
html:not(.lite):not(.rich) .sheet, html:not(.lite):not(.rich) .nowcard { -webkit-backdrop-filter: blur(8px) saturate(140%); backdrop-filter: blur(8px) saturate(140%); }
html.lite .hg { background: linear-gradient(180deg, rgba(255,255,255,.13), rgba(255,255,255,.04)), rgba(14,16,24,.55); box-shadow: inset 0 1px 0 rgba(255,255,255,.2); animation: none; }
@keyframes hubIn { from { opacity: 0; transform: translateY(calc(8px * var(--u))); } to { opacity: 1; transform: none; } }
@keyframes livePulse { 50% { opacity: .35; transform: scale(.8); } }

#hub { display: none; min-width: 0; min-height: 0; height: 100%; }
#app.hub { grid-template-rows: minmax(0, 1fr); padding: calc(36px * var(--u)) calc(44px * var(--u)); background: linear-gradient(180deg, rgba(0,0,0,.22), rgba(0,0,0,.46)); }
#app.hub #info, #app.hub #lyr, #app.hub #clock { display: none; }
#app.hub #hub { display: grid; grid-template-columns: minmax(0, .85fr) minmax(0, 1.5fr); gap: calc(44px * var(--u)); width: 100%; max-width: 1700px; margin: 0 auto; }
#hclock { align-self: center; display: flex; flex-direction: column; align-items: flex-start; min-width: 0; }
#hgreet { font-size: calc(20px * var(--u)); font-weight: 500; color: rgba(255,255,255,.68); }
#htime { font-size: calc(150px * var(--u)); font-weight: 700; line-height: .92; letter-spacing: -.045em; font-variant-numeric: tabular-nums;
  background: linear-gradient(180deg, #fff 25%, rgba(255,255,255,.6)); -webkit-background-clip: text; background-clip: text; color: transparent; -webkit-text-fill-color: transparent; }
html.lite #htime { background: none; color: #fff; -webkit-text-fill-color: #fff; }
#hdate { margin: calc(4px * var(--u)) 0 calc(24px * var(--u)); font-size: calc(24px * var(--u)); font-weight: 550; color: rgba(255,255,255,.72); }
#hdate::first-letter { text-transform: uppercase; }
.hub-status { display: flex; align-items: center; gap: calc(14px * var(--u)); max-width: 100%; padding: calc(13px * var(--u)) calc(20px * var(--u)); }
.hub-status .dot { flex: 0 0 auto; width: calc(10px * var(--u)); height: calc(10px * var(--u)); border-radius: 50%; background: rgba(255,255,255,.4); }
.hub-status.live .dot { background: #30d158; box-shadow: 0 0 calc(10px * var(--u)) #30d158; animation: livePulse 2.4s ease-in-out infinite; }
html.lite .hub-status.live .dot { animation: none; box-shadow: none; }
.hs-copy { min-width: 0; }
#hubStatusTitle { font-size: calc(18px * var(--u)); font-weight: 600; letter-spacing: -.02em; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
#hubStatusText { font-size: calc(13px * var(--u)); color: rgba(255,255,255,.55); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
#hubMeta { flex: 0 0 auto; margin-left: auto; min-width: 6.2em; text-align: center; padding: calc(5px * var(--u)) calc(11px * var(--u)); border-radius: 99px; background: rgba(255,255,255,.1); font-size: calc(12px * var(--u)); font-weight: 600; color: rgba(255,255,255,.7); white-space: nowrap; }
.hub-hint { display: flex; align-items: center; gap: calc(9px * var(--u)); margin-top: calc(16px * var(--u)); font-size: calc(14px * var(--u)); color: rgba(255,255,255,.5); }
.hub-hint svg { width: calc(16px * var(--u)); height: calc(16px * var(--u)); fill: none; stroke: currentColor; stroke-width: 2; stroke-linecap: round; stroke-linejoin: round; }
.sp-btn { display: none; margin-top: calc(14px * var(--u)); align-items: center; justify-content: center; padding: calc(11px * var(--u)) calc(22px * var(--u)); border-radius: 99px; background: #1ed760; color: #04150a; font-family: var(--font); font-size: calc(15px * var(--u)); font-weight: 700; cursor: pointer; width: max-content; max-width: 100%; }
.sp-btn.show { display: flex; }
.sp-btn.ghost { background: rgba(255,255,255,.12); color: #fff; border: 1px solid rgba(255,255,255,.28); }
html.lite .sp-btn { box-shadow: none; }
html.keynav .sp-btn.focused { outline: 3px solid rgba(255,255,255,.92); outline-offset: 3px; }
html.keynav .sp-btn.focused { background: #1ed760; color: #04150a; }
html.keynav .sp-btn.ghost.focused { background: rgba(255,255,255,.22); color: #fff; }
/* Modo Spotify standalone: fondo opaco (sin wallpaper de PhoneBox detrás) y sin telemetría de PC */
html.spotify body { background: #050608; }
html.spotify.hub #bgs { opacity: 1; }
html.spotify.hub #veil { opacity: 1; }
html.spotify #hpc { display: none; }
html.spotify #app.hub #hub { grid-template-columns: minmax(0, 900px); justify-content: center; }

/* Panel/Biblioteca (playlists + dispositivos), navegable con D-pad */
#panel { position: fixed; inset: 0; z-index: 20; display: none; align-items: center; justify-content: center; background: rgba(3,4,8,.74); }
#panel.open { display: flex; }
.sheet { width: min(920px, 94vw); height: min(88vh, calc(760px * var(--u))); display: flex; flex-direction: column; padding: calc(18px * var(--u)) calc(20px * var(--u)); }
.sheet-head { display: flex; align-items: center; gap: calc(10px * var(--u)); margin-bottom: calc(10px * var(--u)); }
.sheet-tabs { display: flex; gap: calc(8px * var(--u)); }
.tab { all: unset; cursor: pointer; height: auto; padding: calc(8px * var(--u)) calc(18px * var(--u)); border-radius: 99px; background: rgba(255,255,255,.10); color: var(--text-secondary); font-family: var(--font); font-size: calc(15px * var(--u)); font-weight: 700; }
.tab.on { background: #1ed760; color: #04150a; }
#panelClose { margin-left: auto; background: rgba(255,255,255,.10); }
#panelClose svg { width: calc(15px * var(--u)); fill: none; stroke: #fff; stroke-width: 2.2; stroke-linecap: round; }
.sheet-title { font-family: var(--font-big); font-size: calc(24px * var(--u)); font-weight: 700; line-height: 1.7; padding-top: calc(4px * var(--u)); margin-bottom: calc(10px * var(--u)); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.sheet-body { overflow-y: auto; min-height: calc(180px * var(--u)); padding-right: calc(4px * var(--u)); scrollbar-width: none; }
.sheet-body::-webkit-scrollbar { display: none; }
.sheet-note { margin-top: calc(10px * var(--u)); font-size: calc(13px * var(--u)); color: var(--text-tertiary); }
.row { display: flex !important; box-sizing: border-box; height: auto; align-items: center; gap: calc(14px * var(--u)); width: 100%; text-align: left; padding: calc(9px * var(--u)) calc(20px * var(--u)) calc(9px * var(--u)) calc(12px * var(--u)); border-radius: calc(14px * var(--u)); background: rgba(255,255,255,.06); margin-bottom: calc(8px * var(--u)); cursor: pointer; font-family: var(--font); color: var(--text-primary); }
.row img { width: calc(44px * var(--u)); height: calc(44px * var(--u)); border-radius: calc(8px * var(--u)); object-fit: cover; background: rgba(255,255,255,.12); flex: 0 0 auto; }
.row .rname { font-size: calc(16px * var(--u)); font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.row .rsub { font-size: calc(13px * var(--u)); color: var(--text-secondary); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.row .rdur { margin-left: auto; flex: 0 0 auto; font-size: calc(13px * var(--u)); color: var(--text-tertiary); font-variant-numeric: tabular-nums; }
.row .badge { margin-left: auto; flex: 0 0 auto; padding: calc(3px * var(--u)) calc(10px * var(--u)); border-radius: 99px; background: #1ed760; color: #04150a; font-size: calc(11px * var(--u)); font-weight: 800; letter-spacing: .04em; }
.row .rnum { flex: 0 0 auto; width: calc(28px * var(--u)); text-align: center; color: var(--text-tertiary); font-size: calc(14px * var(--u)); font-weight: 700; }
html.lite .sheet { background: linear-gradient(180deg, rgba(255,255,255,.13), rgba(255,255,255,.04)), rgba(14,16,24,.96); }

/* ===== Inicio: se ve todo (lo que suena + secciones para elegir) ===== */
#panel { z-index: 30; }
#home { position: fixed; inset: 0; z-index: 25; display: none; flex-direction: column; padding: calc(20px * var(--u)) calc(28px * var(--u)); background: linear-gradient(180deg, rgba(5,6,10,.995), rgba(4,5,9,1)); }
.home-search { display: flex; gap: calc(10px * var(--u)); margin-bottom: calc(4px * var(--u)); }
#homeSearchInput { flex: 1; min-width: 0; background: rgba(255,255,255,.08); border: 1px solid rgba(255,255,255,.16); border-radius: 99px; padding: calc(10px * var(--u)) calc(18px * var(--u)); color: #fff; font-family: var(--font); font-size: calc(15px * var(--u)); outline: none; }
#homeSearchInput::placeholder { color: var(--text-tertiary); }
#homeSearchInput:focus { border-color: #1ed760; }
.diag { display: flex; flex-direction: column; gap: calc(6px * var(--u)); padding: calc(12px * var(--u)) calc(16px * var(--u)); border-radius: calc(14px * var(--u)); background: rgba(255,255,255,.04); margin: calc(4px * var(--u)) 0 calc(8px * var(--u)); }
.diag div { display: flex; justify-content: space-between; gap: calc(14px * var(--u)); font-size: calc(13px * var(--u)); }
.diag span { color: var(--text-secondary); flex: 0 0 auto; }
.diag b { font-weight: 700; text-align: right; min-width: 0; word-break: break-word; }
.dlwrap { display: flex; gap: calc(8px * var(--u)); align-items: stretch; margin-bottom: calc(8px * var(--u)); }
.dlwrap .row { margin-bottom: 0; }
.rowdel { flex: 0 0 auto; width: calc(44px * var(--u)); height: auto; border-radius: calc(14px * var(--u)); background: rgba(255,90,90,.14); color: #ff8f8f; font-size: calc(15px * var(--u)); cursor: pointer; border: 0; font-family: var(--font); }
.volrow { display: flex !important; box-sizing: border-box; height: auto; align-items: center; gap: calc(14px * var(--u)); width: 100%; padding: calc(12px * var(--u)) calc(16px * var(--u)); border-radius: calc(14px * var(--u)); background: rgba(255,255,255,.06); margin-top: calc(4px * var(--u)); cursor: pointer; }
.vol-lb { font-size: calc(14px * var(--u)); font-weight: 700; flex: 0 0 auto; }
.volbar { flex: 1; height: calc(6px * var(--u)); border-radius: 99px; background: rgba(255,255,255,.18); overflow: hidden; }
#volFill { height: 100%; background: #1ed760; transform-origin: left; transform: scaleX(0); }
.vol-pct { flex: 0 0 auto; min-width: calc(44px * var(--u)); text-align: right; font-size: calc(13px * var(--u)); color: var(--text-secondary); font-variant-numeric: tabular-nums; }
html.keynav .volrow.focused { background: rgba(255,255,255,.18); }
.nowctl button.on { background: rgba(30,215,96,.35); }
.nowctl button.on svg { stroke: #1ed760; opacity: 1; }
#home.open { display: flex; }
html.rich #home { background: rgba(5,6,10,.55); -webkit-backdrop-filter: blur(16px) saturate(150%); backdrop-filter: blur(16px) saturate(150%); }
.home-head { display: flex; align-items: flex-start; gap: calc(16px * var(--u)); margin-bottom: calc(14px * var(--u)); }
#homeGreet { font-family: var(--font-big); font-size: calc(30px * var(--u)); font-weight: 700; line-height: 1.15; letter-spacing: -.02em; }
#homeDate { font-size: calc(14px * var(--u)); color: var(--text-secondary); margin-top: calc(2px * var(--u)); }
.home-head .sheet-tabs { margin-left: auto; padding-top: calc(4px * var(--u)); }
#homeClose, #homeFs { background: rgba(255,255,255,.10); }
#homeClose svg, #homeFs svg { width: calc(15px * var(--u)); fill: none; stroke: #fff; stroke-width: 2.2; stroke-linecap: round; }
.home-main { flex: 1; min-height: 0; display: grid; grid-template-columns: minmax(0, 1fr) calc(360px * var(--u)); gap: calc(22px * var(--u)); }
.home-scroll { overflow-y: auto; min-height: 0; padding-right: calc(6px * var(--u)); scrollbar-width: none; }
.home-scroll::-webkit-scrollbar { display: none; }
.home-sec { font-family: var(--font-big); font-size: calc(21px * var(--u)); font-weight: 700; margin: calc(20px * var(--u)) 0 calc(12px * var(--u)); }
.home-sec:first-child { margin-top: calc(2px * var(--u)); }
.shelf { display: grid; grid-template-columns: repeat(auto-fill, minmax(calc(148px * var(--u)), 1fr)); gap: calc(14px * var(--u)); }
.card { display: flex !important; flex-direction: column; box-sizing: border-box; height: auto; min-width: 0; align-items: stretch; width: 100%; text-align: left; padding: calc(10px * var(--u)); border-radius: calc(18px * var(--u)); background: rgba(255,255,255,.07); border: 1px solid rgba(255,255,255,.10); cursor: pointer; font-family: var(--font); color: var(--text-primary); }
.card img, .card .cimg { width: 100%; aspect-ratio: 1; border-radius: calc(12px * var(--u)); object-fit: cover; background: rgba(255,255,255,.10); display: block; }
.card .cimg-liked { display: grid; place-items: center; font-size: calc(44px * var(--u)); color: #fff; background: linear-gradient(145deg, #3d2f8f, #1ed760); }
.card .cname { margin-top: calc(9px * var(--u)); font-size: calc(14px * var(--u)); font-weight: 700; min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.card .csub { font-size: calc(12px * var(--u)); color: var(--text-secondary); min-width: 0; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.card.skel .cimg { border: 0; background: linear-gradient(90deg, rgba(255,255,255,.06), rgba(255,255,255,.15), rgba(255,255,255,.06)); background-size: 200% 100%; animation: shim 1.4s linear infinite; }
.card.skel .cline { height: calc(12px * var(--u)); border-radius: 6px; margin-top: calc(10px * var(--u)); background: rgba(255,255,255,.09); }
@keyframes shim { to { background-position: -200% 0; } }
html.lite .card.skel .cimg { animation: none; }
.home-scroll .card { content-visibility: auto; contain-intrinsic-size: auto calc(230px * var(--u)); }
.home-side { display: flex; flex-direction: column; gap: calc(12px * var(--u)); min-height: 0; }
.nowcard { padding: calc(16px * var(--u)); display: flex; flex-direction: column; align-items: center; text-align: center; }
.nowcard img { width: 100%; max-height: calc(300px * var(--u)); aspect-ratio: 1; object-fit: cover; border-radius: calc(16px * var(--u)); box-shadow: 0 calc(14px * var(--u)) calc(30px * var(--u)) rgba(0,0,0,.45); }
.nowph { width: 100%; aspect-ratio: 1; max-height: calc(300px * var(--u)); border-radius: calc(16px * var(--u)); display: grid; place-items: center; font-size: calc(64px * var(--u)); color: var(--text-tertiary); background: rgba(255,255,255,.06); }
#homeTitle { font-family: var(--font-big); font-size: calc(21px * var(--u)); font-weight: 700; margin-top: calc(12px * var(--u)); max-width: 100%; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
#homeArtist { font-size: calc(14px * var(--u)); color: var(--text-secondary); max-width: 100%; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
.nowtimes { display: flex; align-items: center; gap: calc(10px * var(--u)); width: 100%; margin-top: calc(12px * var(--u)); font-size: calc(12px * var(--u)); color: var(--text-secondary); font-variant-numeric: tabular-nums; }
.nowbar { flex: 1; height: calc(4px * var(--u)); border-radius: 99px; background: rgba(255,255,255,.18); overflow: hidden; }
#homeFill { height: 100%; background: #fff; transform-origin: left; transform: scaleX(0); }
.nowctl { display: flex; align-items: center; justify-content: center; gap: calc(8px * var(--u)); margin-top: calc(12px * var(--u)); }
.nowctl button { background: rgba(255,255,255,.10); }
.nowctl #homePlay { width: calc(48px * var(--u)); height: calc(48px * var(--u)); background: #fff; }
.nowctl #homePlay svg { fill: #111; width: calc(20px * var(--u)); }
.nowctl .sm svg { width: calc(15px * var(--u)); }
.devchip { display: flex; align-items: center; gap: calc(10px * var(--u)); padding: calc(12px * var(--u)) calc(16px * var(--u)); cursor: pointer; font-family: var(--font); color: var(--text-primary); width: 100%; height: auto; box-sizing: border-box; text-align: left; }
.devchip .dc-dot { flex: 0 0 auto; width: calc(9px * var(--u)); height: calc(9px * var(--u)); border-radius: 50%; background: #30d158; }
.devchip .dc-name { font-size: calc(14px * var(--u)); font-weight: 600; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; flex: 1; min-width: 0; }
.devchip .dc-go { flex: 0 0 auto; font-size: calc(12px * var(--u)); color: var(--text-secondary); font-weight: 700; }
html.portrait .home-main { grid-template-columns: minmax(0, 1fr); grid-template-rows: auto minmax(0, 1fr); }
html.portrait .home-side { order: -1; }
html.portrait .nowcard { flex-direction: row; text-align: left; align-items: center; gap: calc(12px * var(--u)); }
html.portrait .nowcard img, html.portrait .nowph { width: calc(84px * var(--u)); height: calc(84px * var(--u)); max-height: none; flex: 0 0 auto; }
html.portrait .nowmain { flex: 1; min-width: 0; }
/* Dispositivos potentes: más brillo y movimiento (en TV/LITE se queda quieto y rápido) */
html.rich .mesh { animation: meshDrift 26s ease-in-out infinite alternate; }
/* En TVs, ni Alto activa los efectos de pantalla completa (GPU débil: son los que trababan la UI) */
html.tv #coverbg { display: none !important; }
html.tv .mesh { animation: none !important; }
html.tv #home { -webkit-backdrop-filter: none !important; backdrop-filter: none !important; }
@keyframes meshDrift { from { transform: scale(1) translate(0, 0); } to { transform: scale(1.12) translate(2%, -2%); } }
html.rich .row, html.rich .card { transition: transform .18s var(--spring), background .18s; }
html.rich .row:active, html.rich .card:active { transform: scale(.985); }
html.rich .sheet { box-shadow: 0 calc(24px * var(--u)) calc(70px * var(--u)) rgba(0,0,0,.55); }
html.rich #cover { box-shadow: inset 0 1px 0 rgba(255,255,255,.25), 0 calc(20px * var(--u)) calc(44px * var(--u)) rgba(0,0,0,.5), 0 0 calc(60px * var(--u)) var(--edge-glow, transparent); }
html.rich .card { animation: riseIn var(--d3) var(--spring) backwards; animation-delay: calc(var(--i, 0) * 45ms); }
html.rich .row { animation: riseIn .38s var(--spring) backwards; animation-delay: calc(var(--i, 0) * 30ms); }
@keyframes riseIn { from { opacity: 0; transform: translateY(14px) scale(.985); } to { opacity: 1; transform: none; } }
html.rich #home.open { animation: homeIn var(--d2) ease both; }
html.rich #panel.open .sheet { animation: sheetIn var(--d2) var(--spring) both; }
@keyframes homeIn { from { opacity: 0; } to { opacity: 1; } }
@keyframes sheetIn { from { opacity: 0; transform: translateY(18px) scale(.985); } to { opacity: 1; transform: none; } }
html.rich .l.on { text-shadow: 0 2px 22px var(--edge-glow), 0 2px 18px rgba(0,0,0,.5); transform: scale(1.03); }
/* Máximo: micro-interacciones con rebote suave (solo GPU capaz; en TV se capan las pesadas) */
html.max .card { animation-duration: .6s; }
html.max .card:hover { transform: translateY(-4px) scale(1.02); background: rgba(255,255,255,.13); }
html.max .row:hover { background: rgba(255,255,255,.12); }
html.max .l.on { transform: scale(1.06); }
html.max #panel.open .sheet { animation: sheetInMax var(--d3) var(--spring) both; }
@keyframes sheetInMax { 0% { opacity: 0; transform: translateY(22px) scale(.97); } 60% { opacity: 1; transform: translateY(-3px) scale(1.005); } 100% { transform: none; } }
html.max:not(.paused) #cover { animation: coverBreathe 3.2s ease-in-out infinite alternate; }
@keyframes coverBreathe { from { transform: scale(1); } to { transform: scale(1.015); } }
html.tv.max #cover { animation: none; }
html.max .mesh { animation-duration: 18s; }
#home.open, #panel.open .sheet { animation: fadeIn .18s ease both; }
html.lite #home.open, html.lite #panel.open .sheet { animation: fadeIn .18s ease both; }
@keyframes fadeIn { from { opacity: 0; } to { opacity: 1; } }
#app { opacity: 0; transition: opacity var(--d3) ease; }
html.ready #app { opacity: 1; }
#boot { position: fixed; inset: 0; z-index: 40; display: grid; place-items: center; transition: opacity var(--d3) ease; pointer-events: none; }
html:not(.booting) #boot { opacity: 0; }
.boot-mark { font-family: var(--font-big); font-size: calc(56px * var(--u)); font-weight: 700; letter-spacing: .22em; text-indent: .22em; color: #fff; animation: bootPulse 1.1s ease-in-out infinite alternate; }
@keyframes bootPulse { from { opacity: .45; transform: scale(.98); } to { opacity: 1; transform: scale(1); } }
html.lite .boot-mark { animation: none; }
#coverbg { position: fixed; inset: -6%; z-index: 0; opacity: 0; transition: opacity var(--d-amb) ease; background-size: cover; background-position: center; filter: blur(36px) saturate(1.5) brightness(.72); display: none; }
html.rich #coverbg { display: block; }
html.rich #coverbg.on { opacity: .5; }
.card.hero { grid-column: span 2; }
.card.hero img, .card.hero .cimg { aspect-ratio: 21/10; }
html.rich .card:hover { transform: translateY(-3px); background: rgba(255,255,255,.11); }
html.paused #cover:not(:active) { transform: scale(.96); }
html.rich .home-head { background: rgba(8,9,14,.35); -webkit-backdrop-filter: blur(14px) saturate(150%); backdrop-filter: blur(14px) saturate(150%); border-radius: calc(18px * var(--u)); padding: calc(10px * var(--u)) calc(14px * var(--u)); }

#hpc { display: grid; grid-template-rows: minmax(0, 1fr) auto; gap: calc(16px * var(--u)); min-width: 0; min-height: 0; align-self: stretch; }
#rings { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); grid-auto-rows: minmax(0, 1fr); gap: calc(16px * var(--u)); min-height: 0; }
#rings .t { display: grid; grid-template-rows: auto minmax(0, 1fr) auto; gap: calc(6px * var(--u)); min-width: 0; min-height: 0; overflow: hidden; padding: calc(16px * var(--u)) calc(18px * var(--u)) calc(12px * var(--u)); }
.lb { display: flex; align-items: center; gap: calc(8px * var(--u)); font-size: calc(15px * var(--u)); font-weight: 600; color: rgba(255,255,255,.72); white-space: nowrap; }
.lb svg { width: calc(18px * var(--u)); height: calc(18px * var(--u)); flex: 0 0 auto; fill: none; stroke: var(--accent); stroke-width: 2; stroke-linecap: round; stroke-linejoin: round; }
.rg { position: relative; min-height: 0; display: grid; place-items: center; container-type: size; }
.t.hi .vl { color: #ff453a; }
.rg .vl { position: relative; font-size: calc(76px * var(--u)); font-size: min(calc(80px * var(--u)), 21cqmin); font-weight: 700; letter-spacing: -.04em; font-variant-numeric: tabular-nums; }
.rg .vl small, #stats .vl small { font-size: .46em; font-weight: 600; opacity: .6; margin-left: .12em; letter-spacing: 0; }
#rings .sub { min-height: 1.2em; text-align: center; font-size: calc(13px * var(--u)); font-weight: 500; color: rgba(255,255,255,.5); white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }

#stats { display: grid; grid-template-columns: repeat(auto-fit, minmax(calc(170px * var(--u)), 1fr)); gap: calc(16px * var(--u)); }
#stats .t { display: flex; flex-direction: column; gap: calc(8px * var(--u)); min-width: 0; padding: calc(14px * var(--u)) calc(18px * var(--u)); }
#stats .vl { font-size: calc(38px * var(--u)); font-weight: 700; line-height: 1.1; letter-spacing: -.03em; font-variant-numeric: tabular-nums; white-space: nowrap; }
#stats .t.net .vl, #stats .t.raw .vl { font-size: calc(21px * var(--u)); line-height: 1.3; letter-spacing: -.01em; }
#stats .dn { color: #64d2ff; margin-right: .3em; } #stats .up { color: #30d158; margin-right: .3em; }
#stats .t.warm .vl { color: #ff9f0a; } #stats .t.hot .vl { color: #ff453a; }

.hub-empty { display: flex; align-items: center; justify-content: center; flex-direction: column; gap: calc(8px * var(--u)); min-height: calc(160px * var(--u)); padding: calc(24px * var(--u)); text-align: center; animation: none; }
.hub-empty-icon { width: calc(40px * var(--u)); height: calc(40px * var(--u)); fill: none; stroke: rgba(255,255,255,.55); stroke-width: 1.6; stroke-linecap: round; stroke-linejoin: round; }
.hub-empty strong { font-size: calc(17px * var(--u)); font-weight: 600; } .hub-empty span { font-size: calc(13px * var(--u)); color: rgba(255,255,255,.5); }

html.portrait #app.hub #hub { grid-template-columns: minmax(0, 1fr); grid-template-rows: auto minmax(0, 1fr); gap: calc(24px * var(--u)); }
html.portrait #hclock { align-items: center; text-align: center; }
html.portrait #htime { font-size: calc(110px * var(--u)); }
@media (max-height: 520px) and (min-aspect-ratio: 3/2) { #rings { grid-template-columns: repeat(4, minmax(0, 1fr)); } #rings .t { padding: 10px 12px 8px; } .rg .vl { font-size: calc(46px * var(--u)); font-size: min(calc(46px * var(--u)), 21cqmin); } }

/* ================= REPRODUCTOR ================= */
#clock { display: none; position: absolute; left: 0; right: 0; top: 0; z-index: 3; text-align: center; pointer-events: none; }
#greet { font-size: calc(15px * var(--u)); font-weight: 500; letter-spacing: .01em; color: rgba(255,255,255,.86); text-shadow: 0 1px 10px rgba(0,0,0,.4); }
#date { font-size: calc(15px * var(--u)); font-weight: 600; letter-spacing: .01em; color: rgba(255,255,255,.82); text-shadow: 0 1px 10px rgba(0,0,0,.4); }
#time { font-size: calc(98.7px * var(--u)); font-weight: 700; line-height: 1.02; letter-spacing: .005em; font-variant-numeric: tabular-nums; color: #fff; text-shadow: 0 4px 28px rgba(0,0,0,.45); }
#app.lyr #clock, #app.solo #clock { display: block; }
#app.lyr #clock { top: 3.5vh; }
#app.solo #clock { top: 14vh; }
#app.lyr #time { font-size: calc(40.8px * var(--u)); }
#app.lyr #greet, #app.lyr #date { font-size: calc(15px * var(--u)); }

#app.lyr, #app.solo {
  display: grid;
  grid-template-rows: minmax(0, 1fr);
  align-items: stretch;
  justify-content: center;
  padding: 22vh 2vw calc(48px * var(--u));
  column-gap: var(--colgap);
}
#app.lyr { grid-template-columns: var(--art) minmax(0, var(--lyrw)); }
#app.solo { grid-template-columns: minmax(0, var(--art)); }
#app.solo #lyr { display: none; }

#info { display: grid; align-content: center; justify-items: center; gap: calc(14px * var(--u)); min-width: 0; min-height: 0; height: auto; }
#cw { width: 100%; display: flex; align-items: center; justify-content: center; }
#cover { width: min(100%, var(--art)); aspect-ratio: 1; border-radius: calc(22px * var(--u)); overflow: hidden; position: relative; display: grid; place-items: center;
  background: linear-gradient(135deg, rgba(255,255,255,.15), rgba(255,255,255,.05)); border: 1px solid rgba(255,255,255,.16);
  box-shadow: inset 0 1px 0 rgba(255,255,255,.22), 0 calc(18px * var(--u)) calc(30px * var(--u)) rgba(0,0,0,.42), 0 0 calc(38px * var(--u)) var(--edge-glow, transparent);
  font-size: 10vh; color: rgba(255,255,255,.5); cursor: pointer; transition: transform var(--d3) var(--spring); }
#cover:active { transform: scale(.985); }
.cv { position: absolute; inset: 0; width: 100%; height: 100%; object-fit: cover; opacity: 0; transform: scale(1.04);
  transition: opacity var(--d3) ease, transform .6s var(--spring); }
.cv.on { opacity: 1; transform: none; }

/* Cápsula de cristal: mismas proporciones que el lock (380x96 a 1080p) */
#cardSlot { width: min(100%, var(--art)); height: calc(96px * var(--u)); display: flex; align-items: center; justify-content: center; }
#card { position: relative;
  display: grid;
  grid-template-rows: auto auto minmax(0, 1fr);
  gap: calc(1px * var(--u));
  width: min(100%, var(--art));
  height: calc(96px * var(--u));
  padding: calc(10px * var(--u)) calc(22px * var(--u)) calc(9px * var(--u));
  border-radius: calc(26px * var(--u));
  background:
    linear-gradient(180deg, rgba(255,255,255,.15), rgba(255,255,255,.045) 100%),
    radial-gradient(120% 60% at 50% 0%, rgba(255,255,255,.10), rgba(255,255,255,0) 60%);
  border: 1px solid rgba(255,255,255,.14);
  box-shadow: inset 0 1px 0 rgba(255,255,255,.30), inset 0 -1px 0 rgba(255,255,255,.05), 0 calc(12px * var(--u)) calc(26px * var(--u)) rgba(0,0,0,.35);
  transition: width .18s var(--spring), height .18s var(--spring), padding .18s var(--spring); }
#card::before { content:""; position:absolute; left:calc(26px * var(--u)); right:calc(26px * var(--u)); top:1px; height:1px; pointer-events:none;
  background: linear-gradient(90deg, transparent, rgba(255,255,255,.55), transparent); }
@supports ((-webkit-mask-composite: xor) or (mask-composite: exclude)) {
  #card::after { content:""; position:absolute; inset:0; border-radius:inherit; padding:1px; pointer-events:none;
    background: linear-gradient(148deg, rgba(255,255,255,.55), rgba(255,255,255,.06) 38%, rgba(255,255,255,.04) 62%, rgba(200,230,255,.35));
    -webkit-mask: linear-gradient(#000 0 0) content-box, linear-gradient(#000 0 0);
    -webkit-mask-composite: xor; mask-composite: exclude; }
}
#card > * { position: relative; z-index: 1; }
html:not(.lite) #card { -webkit-backdrop-filter: blur(18px) saturate(150%); backdrop-filter: blur(18px) saturate(150%); }
html.lite #card, html.tv #card {
  background:
    linear-gradient(180deg, rgba(255,255,255,.14), rgba(255,255,255,.04) 100%),
    radial-gradient(120% 60% at 50% 0%, rgba(255,255,255,.08), rgba(255,255,255,0) 60%);
  box-shadow: inset 0 1px 0 rgba(255,255,255,.22);
  -webkit-backdrop-filter: none; backdrop-filter: none; }
/* En pausa la caja se encoge; el álbum y las letras no se tocan */
html.paused #card { width: auto; height: auto; padding: calc(4px * var(--u)) calc(10px * var(--u)); grid-template-rows: auto; animation: cardIn var(--d2) var(--spring); }
@keyframes cardIn { from { transform: scale(.94); opacity: .6; } to { transform: none; opacity: 1; } }
html.paused #meta, html.paused #times { display: none; }

#meta { min-width: 0; }
#title { font-size: calc(13.5px * var(--u)); font-weight: 700; text-align: left; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; transition: opacity .25s; }
#artist { font-size: calc(12px * var(--u)); font-weight: 500; color: rgba(255,255,255,.72); text-align: left; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }

#times { display: flex; align-items: center; gap: calc(10px * var(--u)); font-size: calc(10px * var(--u)); color: rgba(255,255,255,.65); font-variant-numeric: tabular-nums; font-weight: 500; }
#bar { flex: 1; height: calc(4px * var(--u)); border-radius: calc(4px * var(--u)); background: rgba(255,255,255,.22); overflow: hidden; cursor: pointer; touch-action: none; position: relative; }
#bar::before { content: ""; position: absolute; inset: calc(-12px * var(--u)) 0; }
#fill { height: 100%; background: #fff; transform-origin: left; transform: scaleX(0); transition: transform .3s linear; }

#ctl { display: flex; align-items: center; justify-content: space-between; gap: calc(2px * var(--u)); }
button { all: unset; cursor: pointer; display: grid; place-items: center; border-radius: 50%;
  width: calc(36px * var(--u)); height: calc(36px * var(--u));
  touch-action: manipulation; transition: transform var(--d1) var(--spring), background var(--d1); }
button:active { transform: scale(.9); }
button.pressed { background: rgba(255,255,255,.26); transform: scale(.87); }
button svg { width: calc(17px * var(--u)); height: auto; fill: #fff; pointer-events: none; transition: fill .3s, opacity .3s; }
#play svg { width: calc(21px * var(--u)); }
button.sm svg { width: calc(13px * var(--u)); fill: none; stroke: #fff; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; opacity: .78; }
#fav.on svg { fill: #fff; opacity: 1; }
#mode.on { background: rgba(255,255,255,.20); }
#mode.on svg { opacity: 1; }

/* Foco D-pad / teclado */
[data-nav] { outline: none; }
html.keynav [data-nav].focused { outline: 3px solid rgba(255,255,255,.92); outline-offset: 3px; }
html.keynav button.focused, html.keynav #cover.focused { animation: focusIn var(--d1) var(--spring); }
@keyframes focusIn { from { transform: scale(.94); } to { transform: none; } }
@keyframes iconIn { from { opacity: 0; transform: scale(.65) rotate(-12deg); } to { opacity: 1; transform: none; } }
#play.iconSwap svg { animation: iconIn var(--d2) var(--spring); }
html.keynav button.focused { background: rgba(255,255,255,.16); }
html.keynav #bar.focused { outline-offset: 6px; }
html.keynav #cover.focused { outline-offset: 5px; }
html.keynav #lyr.focused { outline: 2px solid rgba(255,255,255,.22); outline-offset: 10px; border-radius: 16px; }

#app.lyr #info, #app.solo #info, #app.lyr #lyr, #app.lyr #clock, #app.solo #clock { animation: softIn .22s ease both; }
/* Letras: mismas proporciones que el lock (42u, activa al 36%) */
#lyr { position: relative; overflow: hidden; min-height: 0; height: 100%; align-self: stretch; padding-right: 1vw; }
html:not(.lite) #lyr { -webkit-mask-image: linear-gradient(transparent, #000 4%, #000 96%, transparent); mask-image: linear-gradient(transparent, #000 4%, #000 96%, transparent); }
html.lite #lyr { -webkit-mask-image: linear-gradient(transparent, #000 5%, #000 95%, transparent); mask-image: linear-gradient(transparent, #000 5%, #000 95%, transparent); }
#lines { position: absolute; left: 0; right: 0; top: 0; will-change: transform; transition: transform .55s var(--spring); }
html.tv #lines { transition-duration: .35s; }
.l { font-size: calc(42px * var(--u)); font-weight: 700; line-height: 1.22; letter-spacing: -.02em; padding: calc(2px * var(--u)) 0; opacity: .14; transform: scale(.9); transform-origin: left center;
  transition: opacity .5s, transform .5s, filter .5s; cursor: pointer; text-wrap: balance;
  text-shadow: 0 2px 18px rgba(0,0,0,.5); }
.l.on { transform: none; opacity: 1; }
.l.sel { background: rgba(255,255,255,.10); border-radius: 10px; }
.l.d { height: 1.6em; display: flex; align-items: center; }
.l.d i { width: .36em; height: .36em; border-radius: 50%; background: #fff; margin-right: .32em; opacity: .5; }
html:not(.lite) .l.d.on i { animation: p 1.5s ease-in-out infinite; }
.l.d i:nth-child(2) { animation-delay: .25s; } .l.d i:nth-child(3) { animation-delay: .5s; }
@keyframes p { 50% { opacity: 1; transform: scale(1.25); } }
html.lite .l { transition: opacity .3s, transform .3s; text-shadow: none; }
html.lite .l.on { text-shadow: 0 1px 10px rgba(0,0,0,.35); }
html.tv .l { transition: opacity .28s linear, transform .28s linear; }
@keyframes softIn { from { opacity: 0; } to { opacity: 1; } }
#lines.fade { animation: softIn var(--d2) ease both; }
#meta.fade { animation: softIn var(--d2) ease both; }
#note { position: absolute; inset: 0; display: grid; place-items: center; text-align: center; color: var(--dim); font-size: calc(22px * var(--u)); padding: 0 4vw; font-weight: 500; }

/* UI */
#night { position: fixed; inset: 0; background: radial-gradient(ellipse at 50% 40%, rgba(4,6,18,.4) 0%, rgba(2,3,12,.9) 100%); opacity: 0; transition: opacity 2s; pointer-events: none; z-index: 8; }
#night.on { opacity: 1; }
#toast { position: fixed; left: 50%; bottom: 3vh; transform: translateX(-50%); opacity: 0; background: rgba(20,22,28,.96); padding: 10px 20px; border-radius: 99px; font-size: 13px; font-weight: 500; transition: opacity var(--d2); pointer-events: none; max-width: 90%; text-align: center; z-index: 9; border: 1px solid rgba(255,255,255,0.1); }
#toast.on { opacity: 1; }
#toast.warn { background: rgba(92,18,26,.97); border-color: rgba(255,100,100,.45); }
html.tv #toast { bottom: 7vh; font-size: 15px; padding: 12px 22px; max-width: 80%; }
#dbg { position: fixed; left: 8px; top: 8px; font: 11px/1.4 monospace; white-space: pre-wrap; max-width: 65%; max-height: 90%; overflow: auto; background: rgba(0,0,0,.94); padding: 10px; border-radius: 8px; display: none; z-index: 10; border: 1px solid rgba(255,255,255,0.1); }

@keyframes fadeIn { from { opacity: 0; transform: translateY(15px); } to { opacity: 1; transform: none; } }
@keyframes hubEnter { from { opacity: 0; transform: scale(.98) translateY(10px); } to { opacity: 1; transform: none; } }

/* Vertical: una columna */
html.portrait #app.lyr, html.portrait #app.solo {
  grid-template-columns: minmax(0, 1fr);
  grid-template-rows: auto minmax(0, 1fr);
  row-gap: 2vh;
  padding: 5vh 12px 14px;
  align-items: start;
}
html.portrait #app.solo { grid-template-rows: minmax(0, 1fr); padding-top: 20vh; align-items: center; }
html.portrait #app.solo #clock { top: 2vh; }
html.portrait #app.lyr #clock { display: none; }
html.portrait #info { gap: 8px; }
html.portrait #lyr { height: 100%; padding-right: 0; }

/* La misma división que el lock: Display para lo grande, Text para lo pequeño */
#htime, #time, #rings .vl, #stats .vl, .l, #note { font-family: var(--font-big); }

/* Lite / TV: sin sombras grandes ni efectos caros */
html.lite #cover, html.lite .w { box-shadow: inset 0 1px 0 rgba(255,255,255,.16); }
html.lite #bgs { transition: none; }
html.lite #toast { background: #14161c; }
html.lite .l.d.on i { animation: none; }
html.lite #play.iconSwap svg, html.lite.keynav button.focused, html.lite.keynav #cover.focused { animation-duration: .14s; }
html.tv #app.hub { padding: clamp(20px, 3.5vh, 48px) clamp(24px, 3.5vw, 64px); }

@media (prefers-reduced-motion: reduce) {
  *, *::before, *::after { animation-duration: .01ms !important; animation-iteration-count: 1 !important; transition-duration: .01ms !important; }
}
</style>
<link rel="preconnect" href="https://lrclib.net">
<link rel="preconnect" href="https://i.scdn.co">
</head>
<body>
<div id="boot"><div class="boot-mark">mus</div></div>

<div id="bgs"><div class="mesh" id="meshA"></div><div class="mesh" id="meshB"></div></div>
<div id="coverbg"></div>
<div id="veil"></div>

<div id="app" class="hub">
  <!-- DASHBOARD -->
  <section id="hub">
    <div id="hclock">
      <div id="hgreet"></div><div id="htime"></div><div id="hdate"></div>
      <div class="hub-status hg" id="hubStatus" data-s="">
        <i class="dot"></i>
        <div class="hs-copy"><div id="hubStatusTitle">Esperando conexión</div><div id="hubStatusText">Los datos del equipo aparecerán aquí</div></div>
        <div id="hubMeta">sin señal</div>
      </div>
      <div class="hub-hint"><svg viewBox="0 0 24 24"><path d="M9 18V5l12-2v13"/><circle cx="6" cy="18" r="3"/><circle cx="18" cy="16" r="3"/></svg><span>Reproduce algo para ver carátula y letras</span></div>
      <button id="spLogin" class="sp-btn" data-nav="splogin" aria-label="Conectar Spotify">Conectar Spotify</button>
      <button id="spLocal" class="sp-btn ghost" data-nav="splocal" aria-label="Reproducir en esta pantalla">Reproducir en esta pantalla</button>
      <button id="spLibrary" class="sp-btn ghost" data-nav="splibrary" aria-label="Explorar música">Explorar música</button>
      <button id="spDevices" class="sp-btn ghost" data-nav="spdevices" aria-label="Escuchar en otro dispositivo">Escuchar en…</button>
      <button id="spFs" class="sp-btn ghost show" data-nav="spfs" aria-label="Pantalla completa">Quitar pantalla completa</button>
      <button id="spQuality" class="sp-btn ghost show" data-nav="spquality" aria-label="Calidad gráfica">Gráficos: Automático</button>
      <button id="spLogout" class="sp-btn ghost" data-nav="splogout" aria-label="Desconectar Spotify">Desconectar Spotify</button>
    </div>
    <div id="hpc">
      <div id="rings"></div>
      <div id="stats"></div>
      <div class="hub-empty hg" id="hubEmpty">
        <svg class="hub-empty-icon" viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="4" width="18" height="13" rx="2"/><path d="M8 21h8M12 17v4"/><path d="M6.5 11h2l1.5-3 2 6 1.5-3h2"/></svg>
        <strong>Esperando telemetría</strong><span>Las métricas aparecerán aquí automáticamente</span>
      </div>
    </div>
  </section>
  

  <!-- RELOJ (solo / letras) -->
  <section id="clock"><div id="greet"></div><div id="date"></div><div id="time"></div></section>

  <!-- REPRODUCTOR -->
  <section id="info">
    <div id="cw"><div id="cover" tabindex="0" data-nav="cover" role="button" aria-label="Cambiar entre letras y reloj">♪<img class="cv" id="cvA" alt="" decoding="async"><img class="cv" id="cvB" alt="" decoding="async"></div></div>
    <div id="cardSlot">
    <div id="card">
      <div id="meta"><div id="title">Sin canción</div><div id="artist">Reproduce algo en tu PC</div></div>
      <div id="times"><span id="cur">0:00</span><div id="bar" tabindex="0" data-nav="bar" role="slider" aria-label="Progreso de la canción" aria-valuemin="0" aria-valuemax="100" aria-valuenow="0"><div id="fill"></div></div><span id="dur">0:00</span></div>
      <div id="ctl">
        <button id="fav" class="sm" data-nav="fav" aria-label="Favorito"><svg viewBox="0 0 24 24"><path d="M12 20.5s-7.8-4.7-9.4-9.6C1.5 7.600 3.400 4.500 6.600 4.500c2.100 0 3.700 1.200 5.400 3.200 1.700-2 3.300-3.200 5.400-3.200 3.200 0 5.100 3.100 4 6.400-1.600 4.900-9.400 9.600-9.400 9.600z"/></svg></button>
        <button id="prev" data-nav="prev" aria-label="Anterior"><svg viewBox="0 0 32 24"><path d="M15 12 28 3.2v17.6zM2 12 15 3.2v17.6zM0 3h3v18H0z"/></svg></button>
        <button id="play" data-nav="play" aria-label="Reproducir o pausar"></button>
        <button id="next" data-nav="next" aria-label="Siguiente"><svg viewBox="0 0 32 24"><path d="M17 12 4 3.2v17.6zM30 12 17 3.2v17.6zM29 3h3v18h-3z"/></svg></button>
        <button id="lib" class="sm" data-nav="lib" aria-label="Biblioteca: playlist y dispositivos"><svg viewBox="0 0 24 24"><path d="M4 6h13M4 12h13M4 18h7"/></svg></button>
        <button id="mode" class="sm on" data-nav="mode" aria-label="Letras"><svg viewBox="0 0 24 24"><path d="M5 4h14a2 2 0 0 1 2 2v9a2 2 0 0 1-2 2h-8l-5 4v-4H5a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2z"/><path d="M7.500 8.500h9M7.500 12h5"/></svg></button>
      </div>
    </div>
    </div>
  </section>
  <section id="lyr" tabindex="0" data-nav="lyr" aria-label="Letras"><div id="lines"></div><div id="note">Esperando canción…</div></section>
</div>
<section id="home" aria-hidden="true">
  <div class="home-head">
    <div><div id="homeGreet"></div><div id="homeDate"></div></div>
    <div class="sheet-tabs">
      <button class="tab on" data-nav="hometab" id="homeTabInicio">Inicio</button>
      <button class="tab" data-nav="hometabdev" id="homeTabDev">Escuchar en</button>
      <button class="tab" data-nav="homequality" id="homeQuality">Gráficos: Auto</button>
    </div>
    <button id="homeFs" class="sm" data-nav="homefs" aria-label="Pantalla completa"><svg viewBox="0 0 24 24"><path d="M8 3H5a2 2 0 0 0-2 2v3M16 3h3a2 2 0 0 1 2 2v3M16 21h3a2 2 0 0 1-2 2h-3M8 21H5a2 2 0 0 1-2-2v-3"/></svg></button>
    <button id="homeClose" class="sm" data-nav="homeclose" aria-label="Cerrar inicio"><svg viewBox="0 0 24 24"><path d="M5 5l14 14M19 5L5 19"/></svg></button>
  </div>
  <div class="home-main">
    <div class="home-scroll" id="homeScroll">
      <div class="home-search">
        <input id="homeSearchInput" type="search" data-nav="search" placeholder="Buscar canciones o playlists…" aria-label="Buscar canciones o playlists">
        <button id="homeSearchBtn" class="tab on" data-nav="homesearchbtn">Buscar</button>
      </div>
      <div class="home-sec">Seguir escuchando</div>
      <div id="homeRecent" class="shelf"></div>
      <div class="home-sec" id="homeDlSec" style="display:none">Tu música descargada</div>
      <div id="homeDownloads" class="shelf"></div>
      <div class="home-sec">Tus playlists</div>
      <div id="homePlaylists" class="shelf"></div>
      <div id="homeNote" class="sheet-note"></div>
    </div>
    <div class="home-side">
      <div class="nowcard hg">
        <img id="homeCoverImg" alt="" decoding="async" style="display:none">
        <div class="nowph" id="homeCoverPh">♪</div>
        <div class="nowmain">
          <div id="homeTitle">Nada sonando</div>
          <div id="homeArtist">Elige algo y dale a play</div>
          <div class="nowtimes"><span id="homeCur">0:00</span><div class="nowbar"><div id="homeFill"></div></div><span id="homeDur">–:––</span></div>
          <div class="nowctl">
            <button id="homeShuffle" class="sm" data-nav="homeshuffle" aria-label="Aleatorio"><svg viewBox="0 0 24 24"><path d="M16 3h5v5M4 20 21 3M21 16v5h-5M15 15l6 6M4 4l5 5"/></svg></button>
            <button id="homeFav" class="sm" data-nav="homefav" aria-label="Me gusta"><svg viewBox="0 0 24 24"><path d="M12 20.5s-7.8-4.7-9.4-9.6C1.5 7.600 3.400 4.500 6.600 4.500c2.100 0 3.700 1.200 5.400 3.200 1.700-2 3.300-3.200 5.400-3.200 3.200 0 5.100 3.100 4 8.600 4.900-9.400 9.600-9.400 9.600z"/></svg></button>
            <button id="homePrev" data-nav="homeprev" aria-label="Anterior"><svg viewBox="0 0 32 24"><path d="M15 12 28 3.2v17.6zM2 12 15 3.2v17.6zM0 3h3v18H0z"/></svg></button>
            <button id="homePlay" data-nav="homeplay" aria-label="Reproducir o pausar"></button>
            <button id="homeNext" data-nav="homenext" aria-label="Siguiente"><svg viewBox="0 0 32 24"><path d="M17 12 4 3.2v17.6zM30 12 17 3.2v17.6zM29 3h3v18h-3z"/></svg></button>
            <button id="homeRepeat" class="sm" data-nav="homerepeat" aria-label="Repetir"><svg viewBox="0 0 24 24"><path d="m17 2 4 4-4 4"/><path d="M3 11v-1a4 4 0 0 1 4-4h14M7 22l-4-4 4-4"/><path d="M21 13v1a4 4 0 0 1-4 4H3"/></svg></button>
          </div>
        </div>
      </div>
      <button id="homeDevChip" class="devchip hg" data-nav="homedev">
        <span class="dc-dot"></span><span class="dc-name">Sonando en: <span id="homeDevName">—</span></span><span class="dc-go">Cambiar</span>
      </button>
    </div>
  </div>
</section>
<div id="panel" aria-hidden="true">
  <div class="sheet hg">
    <div class="sheet-head">
      <div class="sheet-tabs">
        <button id="tabLib" class="tab on" data-nav="tablib">Playlists</button>
        <button id="tabQueue" class="tab" data-nav="tabqueue">Cola</button>
        <button id="tabDev" class="tab" data-nav="tabdev">Escuchar en</button>
      </div>
      <button id="panelClose" class="sm" data-nav="panelclose" aria-label="Cerrar"><svg viewBox="0 0 24 24"><path d="M5 5l14 14M19 5L5 19"/></svg></button>
    </div>
    <div id="panelTitle" class="sheet-title"></div>
    <div id="panelBody" class="sheet-body"></div>
    <div id="panelNote" class="sheet-note"></div>
  </div>
</div>
<div id="toast"></div><div id="night"></div><div id="dbg"></div>

<script>
const SC = { prev:'pb-prev', toggle:'pb-toggle', next:'pb-next', seek:'pb-seek' };
const SPOTIFY_MODE = true; /* sin PhoneBox: Spotify Web API + Web Playback SDK (audio en este equipo) */
const ORIGIN = 'https://appassets.androidplatform.net';
const UA = navigator.userAgent || '';
const TV_NATIVE = !!(window.NativeBridge && NativeBridge.isTv && NativeBridge.isTv());
const TV = TV_NATIVE || /TV|AFT|Fire|BRAVIA|Android TV|Google TV/i.test(UA);
const GPU = (function(){ try { var c = document.createElement('canvas'); var gl = c.getContext('webgl2') || c.getContext('webgl'); if (!gl) return ''; var ext = gl.getExtension('WEBGL_debug_renderer_info'); return ext ? String(gl.getParameter(ext.UNMASKED_RENDERER_WEBGL)) : ''; } catch (e) { return ''; } })();
const WEAK_GPU = /Mali-T|Mali-G31|Mali-G52|PowerVR|Adreno [34]\d\d/i.test(GPU);
const LITE = TV || WEAK_GPU || (navigator.hardwareConcurrency || 8) <= 2 || (navigator.deviceMemory && navigator.deviceMemory <= 2);
if (LITE) document.documentElement.classList.add('lite');
if (TV) document.documentElement.classList.add('tv');
if (SPOTIFY_MODE) document.documentElement.classList.add('spotify');
if (!LITE) document.documentElement.classList.add('rich');
document.documentElement.classList.add('hub');
document.documentElement.classList.add('booting');
const bootOff = () => { document.documentElement.classList.remove('booting'); requestAnimationFrame(function(){ document.documentElement.classList.add('ready'); }); };
setTimeout(bootOff, 1100);
if (TV) document.documentElement.classList.add('keynav');
addEventListener('keydown', () => document.documentElement.classList.add('keynav'), true);
addEventListener('pointerdown', () => { if (!TV) document.documentElement.classList.remove('keynav'); }, true);

const $ = id => document.getElementById(id), E = { title:$('title'), artist:$('artist'), cur:$('cur'), dur:$('dur'), fill:$('fill'), cv:$('cv'), cover:$('cover'), lines:$('lines'), lyr:$('lyr'), note:$('note'), bar:$('bar') };
const PLAY = '<svg viewBox="0 0 24 24"><path d="M6 3.5 21 12 6 20.5z"/></svg>', PAUSE = '<svg viewBox="0 0 24 24"><path d="M5 3h5v18H5zM14 3h5v18h-5z"/></svg>';
let M = null, raw = null, base = 0, at = 0, key = '', L = [], els = [], tops = [], hs = [], idx = -1, plain = false, dbgOn = false, lastState = null, toastT, lastSec = -1, artLog = [], found = {}, nState = 0, lastFill = -1;
let focusEl = null, sel = -1, selPrev = null, pending = null, posDirty = true;
const T = {};
const mem = {}, pick = (o, ...k) => { for (const x of k) if (o && o[x] != null && o[x] !== '') return o[x]; };
const fmt = ms => { ms = Math.max(0, ms/1000|0); return (ms/60|0) + ':' + String(ms%60).padStart(2,'0'); };
const now = () => M ? Math.min(M.dur || 1e12, base + (M.playing ? performance.now() - at : 0)) : 0;
const toast = (t, ms, warn) => { const e = $('toast'); e.textContent = t; e.className = 'on' + (warn ? ' warn' : ''); clearTimeout(toastT); toastT = setTimeout(() => e.className = '', ms || 3000); };
const setTxt = (e, t) => { if (e && e.textContent !== t) e.textContent = t; };

/* ===== Escala y layout (base 1080p, como el lock) ===== */
let U = 1;
function layout(){
  const w = innerWidth, h = innerHeight;
  U = Math.max(.6, Math.min(2.2, h / 1080));
  const portrait = h > w;
  const rs = document.documentElement.style;
  document.documentElement.classList.toggle('portrait', portrait);
  rs.setProperty('--u', U.toFixed(3));
  let art, lyrw, gap;
  if (portrait) { art = Math.min(320*U, w*.62, h*.30); lyrw = Math.max(0, w - 24); gap = 0; }
  else { art = Math.min(380*U, w*.24); lyrw = Math.min(w*.36, 700*U); gap = w*.07; }
  rs.setProperty('--art', art.toFixed(1) + 'px');
  rs.setProperty('--lyrw', lyrw.toFixed(1) + 'px');
  rs.setProperty('--colgap', gap.toFixed(1) + 'px');
}

window.addEventListener('resize', layout);

/* ===== Fondo de color =====
   El iframe del widget tiene origen opaco: no puede leer la carátula.
   Si un script del PC empuja la paleta real a /api/push/palette, se usa esa;
   si no, se genera un mesh estable por canción desde el texto. */
const ANCH = [[.18,.22],[.82,.20],[.78,.80],[.22,.78],[.52,.52]];
function setVars(cols, edge, lum){
  const rs = document.documentElement.style;
  cols.forEach((c, i) => rs.setProperty('--p' + (i + 1), c));
  for (let i = cols.length; i < 5; i++) rs.setProperty('--p' + (i + 1), cols[i % cols.length]);
  rs.setProperty('--edge', edge || cols[1] || cols[0]);
  const m = String(edge || '').match(/[0-9a-f]{2}/gi) || [];
  rs.setProperty('--edge-glow', m.length === 3 ? 'rgba(' + m.map(x => parseInt(x,16)).join(',') + ',.5)' : 'rgba(255,255,255,.18)');
  rs.setProperty('--veil-a', lum != null ? Math.max(.34, Math.min(.62, .34 + (lum - .45) * .5)).toFixed(2) : '.34');
}
let mOn = 0, realPal = false, meshTok = 0; const MESH = [$('meshA'), $('meshB')];
function setMesh(bg){
  if (!bg) return;
  if (MESH[mOn].style.background === bg) return;
  const myTok = ++meshTok;
  const n = MESH[mOn ^= 1], o = MESH[mOn ^ 1];
  n.style.background = bg; n.classList.add('on');
  /* Solapar el fundido: el mesh anterior se apaga al final (sin bajón oscuro entre canciones) */
  setTimeout(function(){ if (myTok === meshTok) o.classList.remove('on'); }, 1300);
}
function vivid(hx){
  const m = String(hx).match(/[0-9a-f]{2}/gi); if (!m || m.length < 3) return hx;
  const c = m.slice(0,3).map(x => parseInt(x,16)/255), mx = Math.max(...c), mn = Math.min(...c), d = mx - mn;
  let h = 0; if (d) { if (mx === c[0]) h = ((c[1]-c[2])/d) % 6; else if (mx === c[1]) h = (c[2]-c[0])/d + 2; else h = (c[0]-c[1])/d + 4; h /= 6; if (h < 0) h += 1; }
  const sat = mx ? Math.min(1, (d/mx) * 1.18) : 0, v = Math.max(mx, .58);
  const i = Math.floor(h*6)%6, f = h*6-Math.floor(h*6), pp = v*(1-sat), q = v*(1-f*sat), t = v*(1-(1-f)*sat);
  return '#' + [[v,q,pp,pp,t,v][i], [t,v,v,q,pp,pp][i], [pp,pp,t,v,v,q][i]].map(x => Math.round(x*255).toString(16).padStart(2,'0')).join('');
}
function hashPal(s){
  let h = 7; for (const ch of s) h = (h*31 + ch.charCodeAt(0)) >>> 0; h %= 360;
  const cols = [h, h+34, h+180, h+212, h+300].map((x, i) => 'hsl(' + (x % 360) + ' ' + (84 + i*2) + '% ' + [48,62,54,66,42][i] + '%)');
  setVars(cols, cols[1], null);
  const spots = ANCH.map((a, i) => 'radial-gradient(' + (82 + i*7) + '% ' + (82 + i*7) + '% at ' + (a[0]*100) + '% ' + (a[1]*100) + '%, ' + cols[i] + ', transparent 70%)');
  setMesh(spots.join(',') + ', linear-gradient(135deg, ' + cols[4] + ', ' + cols[0] + ' 40%, ' + cols[2] + ' 72%, ' + cols[3] + '), #050608');
}
function realMesh(nodes, cols){
  cols = cols.map(vivid);
  const spots = nodes.map((n, i) => {
    const c = cols[i % cols.length], size = 72 + (n.w || 1) * 34;
    return 'radial-gradient(' + size.toFixed(0) + '% ' + size.toFixed(0) + '% at ' + (n.x*100).toFixed(1) + '% ' + (n.y*100).toFixed(1) + '%, ' + c + ', transparent 74%)';
  });
  return spots.join(',') + ', linear-gradient(135deg, ' + cols.join(',') + '), #050608';
}
function applyRealPalette(pal){
  if (!pal || !pal.colors || !pal.colors.length) return;
  realPal = true;
  const cols = pal.colors.slice(0, 5);
  setVars(cols, pal.edge, pal.lum);
  if (pal.chroma >= .14 && pal.nodes && pal.nodes.length) setMesh(realMesh(pal.nodes, cols));
  else setMesh('radial-gradient(60% 60% at 50% 40%, ' + vivid(cols[0]) + ', transparent 75%), #000');
}
let pushedLyr = null;
const kEq = (a, b) => !!a && !!b && a.trim().toLowerCase() === b.trim().toLowerCase();
function usePushedLyrics(k){
  const d = pushedLyr; if (!d || d.key !== k) return;
  mem['lrc:' + k] = { s: d.text, plain: !d.synced, push: 1 };
  if (d.synced) showLyrics(parseLRC(d.text), false);
  else showLyrics(d.text.split('\n').map(x => ({ t:0, s:x })), true);
}
function onPush(p){
  const it = p && p.palette;
  const pal = it && (it.data || it);
  if (pal && pal.colors) applyRealPalette(pal);
  const lt = p && p.lyrics, ld = lt && (lt.data || lt);
  if (ld && ld.key && ld.text) { pushedLyr = ld; if (kEq(ld.key, key)) usePushedLyrics(key); }
}

function norm(s){
  const m = s && (s.media || s.nowPlaying || s.now_playing || s.mpris); if (!m || typeof m !== 'object') return null; raw = m;
  let pos = Number(pick(m,'posMs','positionMs')), dur = Number(pick(m,'durMs','durationMs'));
  if (!isFinite(pos)) { const p = pick(m,'position_seconds','position'); pos = p != null ? p*1000 : 0; }
  if (!isFinite(dur)) { const d = pick(m,'duration_seconds','duration'); dur = d != null ? d*1000 : 0; }
  const st = pick(m,'playing','isPlaying','is_playing','status','state');
  const ar = pick(m,'artist','artists');
  return { title: String(pick(m,'title','name')||''), artist: Array.isArray(ar) ? ar.join(', ') : String(ar||''), album: String(pick(m,'album')||''), pos: pos + (Number(m.ageMs)||0), dur, playing: typeof st === 'boolean' ? st : /play/i.test(String(st||'')),
    id: String(pick(m,'id','trackId')||''), coverUrl: String(pick(m,'coverUrl','artUrl','art','cover')||'') };
}

const artMem = {}, CV = [$('cvA'), $('cvB')];
let cvOn = 0;
function setCover(url){
  const im = CV[cvOn ^= 1], old = CV[cvOn ^ 1];
  const show = () => { im.classList.add('on'); old.classList.remove('on'); E.cover.firstChild.nodeValue = ''; if (typeof extractPalette === 'function') extractPalette(url);
    var cb = document.getElementById('coverbg'); if (cb && document.documentElement.classList.contains('rich')) { cb.style.backgroundImage = 'url("' + String(url).replace(/"/g, '') + '")'; cb.classList.add('on'); } };
  if (im.getAttribute('src') === url && im.complete && im.naturalWidth) return show();
  im.onload = show; im.onerror = () => {}; im.src = url;
}
function clearCover(){ CV[0].classList.remove('on'); CV[1].classList.remove('on'); E.cover.firstChild.nodeValue = '♪'; var cb = document.getElementById('coverbg'); if (cb) cb.classList.remove('on'); }

function artCands(m){
  const s = [], n = [];
  if (m && m.coverUrl) s.push(m.coverUrl);
  for (const k in m) { const v = m[k];
    if (!/^(art(?!ist)|cover|thumb|image)/i.test(k) || v === true || v === false) continue;
    if (typeof v === 'number' || (typeof v === 'string' && /^\d+$/.test(v))) n.push(ORIGIN + '/agent/api/art?id=' + v, '/agent/api/art?id=' + v, '/api/art?id=' + v);
    else if (typeof v === 'string') { if (/^(https?:|data:|blob:)/.test(v)) s.push(v); else if (v[0] === '/') s.push(ORIGIN + (v.indexOf('/agent/') === 0 ? v : '/agent' + v), v); else if (v.length > 100) s.push('data:image/jpeg;base64,' + v); }
  }
  return s.concat(n);
}
let winPre = '';
function loadArt(list, k, i){
  if (i == null) { i = 0; if (winPre) list.sort((a, b) => (b.indexOf(winPre) === 0) - (a.indexOf(winPre) === 0)); } if (k !== key) return;
  if (i >= list.length) { artLog.push('sin carátula'); clearCover(); return; }
  const im = new Image(); im.decoding = 'async';
  im.onload = () => { if (k !== key) return; winPre = list[i].split('=')[0]; artLog.push('OK ' + list[i].slice(0, 70)); artMem[k] = list[i]; T.art = Math.round(performance.now() - (T.state || 0)); setCover(list[i]); };
  im.onerror = () => { artLog.push('falló ' + list[i].slice(0, 70)); loadArt(list, k, i + 1); };
  im.src = list[i];
}

function parseLRC(t){
  const out = [];
  t.split('\n').forEach(row => { const m = row.match(/^((?:\[\d+:\d+(?:\.\d+)?\])+)(.*)$/); if (!m) return;
    m[1].match(/\[(\d+):(\d+(?:\.\d+)?)\]/g).forEach(ts => { const p = ts.slice(1,-1).split(':'); out.push({ t: (+p[0]*60 + +p[1])*1000, s: m[2].trim() }); }); });
  out.sort((a,b) => a.t-b.t);
  const r = []; if (out.length && out[0].t > 6000) r.push({ t:0, s:'' });
  out.forEach((l, i) => { r.push(l); const nx = out[i+1]; if (l.s && nx && nx.s && nx.t - l.t > 9000) r.push({ t: l.t + 5500, s:'' }); });
  return r;
}

function measure(){
  tops = els.map(e => e.offsetTop); hs = els.map(e => e.offsetHeight); place();
}
function place(){
  const i = (focusEl && focusEl.id === 'lyr' && sel >= 0) ? sel : (idx >= 0 ? idx : 0);
  if (els[i]) E.lines.style.transform = 'translate3d(0,' + (E.lyr.clientHeight*.36 - tops[i] - hs[i]/2) + 'px,0)';
}
/* LRCLIB a veces trae líneas bilingües "original^traducción": nos quedamos con la primera parte */
function cleanLyrText(s){ const i = String(s).indexOf('^'); return i >= 0 ? String(s).slice(0, i).replace(/\s+$/, '') : String(s); }
function showLyrics(list, isPlain){
  L = list; idx = -1; sel = -1; selPrev = null; plain = isPlain; E.note.style.display = list.length ? 'none' : 'grid';
  const fr = document.createDocumentFragment(); els = list.map(l => { const d = document.createElement('div'), txt = cleanLyrText(l.s || '');
    if (txt) { d.className = 'l'; d.textContent = txt; if (!isPlain) d.onclick = () => seekTo(l.t); } else { d.className = 'l d'; d.innerHTML = '<i></i><i></i><i></i>'; } fr.appendChild(d); return d; });
  E.lines.textContent = ''; E.lines.appendChild(fr); E.lines.style.transform = '';
  E.lines.classList.remove('fade'); void E.lines.offsetWidth; E.lines.classList.add('fade');
  requestAnimationFrame(() => { measure();
    if (M && L.length && !plain) { const i = indexAt(now()), tr = E.lines.style.transition;
      E.lines.style.transition = 'none'; setActive(i); void E.lines.offsetHeight; E.lines.style.transition = tr; } });
  if (isPlain) els.forEach(e => { e.style.opacity = .7; e.style.filter = 'none'; });
}
const note = t => { showLyrics([], false); E.note.textContent = t; };
const timed = (u, ms) => { const c = window.AbortController ? new AbortController() : null, t = setTimeout(() => c && c.abort(), ms);
  return fetch(u, c ? { signal: c.signal } : {}).then(r => { clearTimeout(t); return r.ok ? r.json() : null; }).catch(() => { clearTimeout(t); throw 0; }); };
const clean = s => s.replace(/ - topic$/i, '').replace(/\s*[\(\[][^\)\]]*(official|video|audio|lyrics|remaster)[^\)\]]*[\)\]]/gi, '').trim();
const nz = s => String(s || '').toLowerCase().normalize('NFD').replace(/[\u0300-\u036f]/g, '').replace(/[^a-z0-9]+/g, ' ').trim();
const artistKeys = a => {
  const raw = String(a || '').replace(/\s*(?:feat\.?|ft\.?)\s+/gi, ',').replace(/\s*&\s*/g, ',').replace(/;/g, ',');
  const parts = raw.split(',').map(x => nz(x).replace(/\bthe\b/g, ' ').replace(/\s+/g, ' ').trim()).filter(x => x.length >= 2);
  return parts.length ? parts : [nz(a)].filter(Boolean);
};
async function loadLyrics(m, k, attempt){
  attempt = attempt || 0; const ck = 'lrc:' + k;
  if (pushedLyr && kEq(pushedLyr.key, k)) return usePushedLyrics(k);
  let hit = mem[ck];
  if (hit === undefined) { try { const v = JSON.parse(localStorage.getItem(ck)); hit = v == null ? undefined : v; } catch (e) {} }
  if (hit === 0) { hit = undefined; try { localStorage.removeItem(ck); } catch (e) {} }
  if (hit) { if (hit.plain) return showLyrics(hit.s.split('\n').map(x => ({ t:0, s:x })), true); return showLyrics(parseLRC(hit.s), false); }
  if (!attempt) note('Buscando letras…');
  // con el servicio del PC vivo, dale 2 s a la letra empujada antes de ir a la red
  if (!attempt && realPal && !pushedLyr && !SPOTIFY_MODE) { await new Promise(r => setTimeout(r, 2000)); if (k !== key) return;
    if (pushedLyr && kEq(pushedLyr.key, k)) return usePushedLyrics(k); }
  const t = clean(m.title), a = clean(m.artist), d = Math.round(m.dur/1000);
  const q = new URLSearchParams({ track_name:t, artist_name:a }); if (m.album) q.set('album_name', m.album); if (d) q.set('duration', d);
  const B = 'https://lrclib.net/api/';
  const nt = nz(t), keys = artistKeys(a);
  const good = r => {
    if (!r || !r.syncedLyrics) return false;
    const rt = nz(r.trackName), ra = nz(r.artistName);
    const titleOk = !nt || (rt && (rt === nt || rt.indexOf(nt) >= 0 || nt.indexOf(rt) >= 0));
    const artistOk = !keys.length || !ra || keys.some(w => ra.indexOf(w) >= 0 || w.indexOf(ra) >= 0);
    const durOk = !d || !r.duration || Math.abs((r.duration || 0) - d) <= 5;
    return titleOk && artistOk && durOk;
  };
  const pick1 = j => { if (!j) return null; if (!Array.isArray(j)) return j.syncedLyrics ? j : null; const c = j.filter(good);
    return c.sort((x, y) => Math.abs((x.duration||0)-d) - Math.abs((y.duration||0)-d))[0] || null; };
  const jobs = [timed(B + 'get-cached?' + q, 5000), timed(B + 'get?' + q, 6500), timed(B + 'search?q=' + encodeURIComponent(t + ' ' + a), 6500)], res = [];
  let net = 0, done = 0;
  const win = await new Promise(ok => jobs.forEach((p, i) => p.then(j => { res[i] = j; const r = pick1(j); if (r && !done) { done = 1; ok(r); } if (res.filter(x => x !== undefined).length + net === 3 && !done) ok(null); }, () => { net++; if (res.filter(x => x !== undefined).length + net === 3 && !done) ok(null); })));
  if (k !== key) return;
  if (win) { const v = { s: win.syncedLyrics }; mem[ck] = v; try { localStorage.setItem(ck, JSON.stringify(v)); } catch (e) {} T.ly = Math.round(performance.now() - (T.state || 0)); return showLyrics(parseLRC(v.s), false); }
  if (net === 3) { if (attempt >= 4) return note('No se pudo contactar a LRCLIB'); return setTimeout(() => k === key && loadLyrics(m, k, attempt + 1), Math.min(30000, 1500 * Math.pow(2, attempt))); }
  const pl = res.map(j => Array.isArray(j) ? j.find(x => x.plainLyrics && (!nt || nz(x.trackName).indexOf(nt) >= 0)) : j).find(j => j && j.plainLyrics);
  if (pl) return showLyrics(pl.plainLyrics.split('\n').map(s => ({ t:0, s })), true);
  mem[ck] = 0; note('Sin letras para esta canción');
}
const W = LITE ? 6 : 8;
function indexAt(t){ let a = 0, b = L.length; while (a < b) { const m = (a+b)>>1; L[m].t <= t + TICK + 100 ? a = m+1 : b = m; } return a-1; }
function setActive(i){
  const lo = Math.max(0, Math.min(i, idx) - W), hi = Math.min(els.length - 1, Math.max(i, idx) + W); idx = i;
  const past = [.40, .26, .16], future = [.60, .40, .25];
  for (let j = lo; j <= hi; j++) {
    const dd = Math.abs(j - i), e = els[j], on = dd === 0 && i >= 0, side = j < i ? past : future;
    e.classList.toggle('on', on);
    e.style.opacity = on ? 1 : (i < 0 ? .4 : (side[dd-1] != null ? side[dd-1] : (j < i ? .09 : .14)));
    let b = 0;
    if (!on && i >= 0) b = document.documentElement.classList.contains('lite') ? 0 : Math.min(dd*.8, 3.5);
    e.style.filter = b > .1 ? 'blur(' + b.toFixed(2) + 'px)' : '';
  }
  place();
}

const RX = { prev:/prev|anterior|back/i, next:/next|siguiente|skip/i, toggle:/play|pause|toggle|pausa|reprod/i, seek:/seek|position|posici/i };
function discover(s){
  const list = [], seen = new Set();
  (function walk(o, d, ok){ if (!o || typeof o !== 'object' || d > 4 || seen.has(o)) return; seen.add(o);
    if (Array.isArray(o)) { if (ok) o.forEach(x => { if (x && typeof x.id === 'string') list.push(x); }); }
    else for (const k in o) walk(o[k], d + 1, ok || /shortcut|keys|deck|macro/i.test(k)); })({ s: s, d: window.phonebox && phonebox.data }, 0, false);
  found.list = list; const ids = list.map(x => x.id);
  ['prev','next','toggle','seek'].forEach(r => { found[r] = ids.indexOf(SC[r]) >= 0 ? SC[r] :
    (list.filter(x => RX[r].test(x.id + ' ' + (x.label||'')) && !(r === 'toggle' && (RX.prev.test(x.id) || RX.next.test(x.id))))[0] || {}).id; });
}
function run(role, v){
  /* Despacho a la Web API de Spotify (ver módulo Spotify al final). Devuelve true si se lanzó la acción. */
  return spotifyControl(role, v);
}
let busyT; const busy = () => { E.title.style.opacity = .45; clearTimeout(busyT); busyT = setTimeout(() => E.title.style.opacity = '', 4000); };
function resync(ms, playing){ base = ms; at = performance.now(); if (M && playing != null) M.playing = playing; }
function seekTo(ms){ mediaEpoch++; if (run('seek', Math.round(ms/1000)) && M) { resync(ms); posDirty = true; } }
$('prev').onclick = () => { if (run('prev')) { T.press = performance.now(); busy(); } }; $('next').onclick = () => { if (run('next')) { T.press = performance.now(); busy(); } };
$('play').onclick = () => {
  if (!run('toggle')) return;
  T.press = performance.now();
  if (M) {
    const p = !M.playing;
    resync(now(), p);
    pending = { playing: p, until: performance.now() + 6000 };
    posDirty = true; setPlay(); syncPaused();
  }
};
E.bar.onpointerdown = e => { if (!M || !M.dur) return; const r = E.bar.getBoundingClientRect(); seekTo(Math.max(0, Math.min(1, (e.clientX - r.left)/r.width)) * M.dur); };
const setPlay = () => { const h = M && M.playing ? PAUSE : PLAY; if ($('play').dataset.h !== h) { $('play').dataset.h = h; $('play').innerHTML = h;
  const b = $('play'); b.classList.remove('iconSwap'); void b.offsetWidth; b.classList.add('iconSwap'); } }; setPlay();

/* ===== Navegación por D-pad (Fire TV) ===== */
function navItems(){
  const scope = panelOpen ? '#panel [data-nav]' : (homeOpen ? '#home [data-nav]' : '[data-nav]');
  return [...document.querySelectorAll(scope)].filter(e => e.getClientRects().length);
}
function restoreSel(){
  if (!selPrev) return;
  const { el, op, f } = selPrev;
  el.style.opacity = op; el.style.filter = f;
  selPrev = null;
}
function paintSel(){
  restoreSel();
  els.forEach((e, i) => e.classList.toggle('sel', i === sel));
  const e = els[sel];
  if (e) { selPrev = { el:e, op:e.style.opacity, f:e.style.filter }; e.style.opacity = 1; e.style.filter = 'none'; }
}
function clearSel(){ sel = -1; paintSel(); }
function setFocus(el){
  if (el === focusEl) return;
  if (focusEl) focusEl.classList.remove('focused');
  focusEl = el;
  if (el) {
    el.classList.add('focused');
    if (el.tagName === 'INPUT' || el.tagName === 'TEXTAREA') el.focus();
    if (el.id === 'lyr') { sel = idx >= 0 ? idx : (L.length ? 0 : -1); paintSel(); place(); }
    else clearSel();
  } else clearSel();
}
function moveDir(dir){
  const items = navItems(); if (!items.length) return;
  if (!focusEl || !items.includes(focusEl)) { setFocus(items.includes($('play')) ? $('play') : items[0]); return; }
  const r0 = focusEl.getBoundingClientRect(), x0 = r0.left + r0.width/2, y0 = r0.top + r0.height/2;
  let best = null, bestScore = Infinity;
  for (const el of items) {
    if (el === focusEl) continue;
    const r = el.getBoundingClientRect(), dx = (r.left + r.width/2) - x0, dy = (r.top + r.height/2) - y0;
    let p = 0, sec = 0;
    if (dir === 'left')  { if (dx > -4) continue; p = -dx; sec = Math.abs(dy); }
    if (dir === 'right') { if (dx < 4) continue;  p = dx;  sec = Math.abs(dy); }
    if (dir === 'up')    { if (dy > -4) continue; p = -dy; sec = Math.abs(dx); }
    if (dir === 'down')  { if (dy < 4) continue;  p = dy;  sec = Math.abs(dx); }
    const score = p + sec * 1.7;
    if (score < bestScore) { bestScore = score; best = el; }
  }
  if (best) setFocus(best);
}
function flash(el){ if (!el) return; el.classList.add('pressed'); setTimeout(() => el.classList.remove('pressed'), 160); }
function activate(){
  if (!focusEl) return;
  if (focusEl.tagName === 'INPUT' || focusEl.tagName === 'TEXTAREA') { focusEl.focus(); showKeyboard(); return; }
  if (focusEl.id === 'lyr') { const l = L[sel]; if (l && l.t > 0) { flash(focusEl); seekTo(l.t); } return; }
  if (focusEl.id === 'bar') { flash($('play')); $('play').click(); return; }
  flash(focusEl); focusEl.click();
}
document.addEventListener('keydown', e => {
  const tag = (e.target && e.target.tagName) || '';
  if (/INPUT|TEXTAREA|SELECT/.test(tag)) {
    /* Con el buscador: teclado abierto = las teclas son del IME; cerrado, Centro lo abre
       y las flechas navegan fuera del campo (si no, el D-pad queda atrapado en el input) */
    if (ownImeOpen || (e.key && e.key.length === 1)) return;
    if ((e.key === 'Enter' || e.keyCode === 23 || e.keyCode === 13) && !panelOpen) { showKeyboard(); return; }
    if (e.key === 'Enter') return;
  }
  const dir = { ArrowLeft:'left', ArrowRight:'right', ArrowUp:'up', ArrowDown:'down', Left:'left', Right:'right', Up:'up', Down:'down' }[e.key]
    || { 19:'up', 20:'down', 21:'left', 22:'right' }[e.keyCode];
  if (dir) {
    e.preventDefault();
    if (focusEl && focusEl.id === 'volBar' && (dir === 'left' || dir === 'right')) {
      setVolume((currentVolume < 0 ? 50 : currentVolume) + (dir === 'right' ? 5 : -5));
      return;
    }
    if (focusEl && focusEl.id === 'bar' && (dir === 'left' || dir === 'right')) {
      if (M && M.dur) seekTo(Math.max(0, Math.min(M.dur, now() + (dir === 'right' ? 5000 : -5000))));
      return;
    }
    if (focusEl && focusEl.id === 'lyr' && L.length && (dir === 'up' || dir === 'down')) {
      const cur = sel >= 0 ? sel : Math.max(0, idx);
      const nxt = cur + (dir === 'down' ? 1 : -1);
      if (nxt < 0 || nxt >= L.length) { moveDir(dir); return; }
      sel = nxt; paintSel(); place();
      return;
    }
    moveDir(dir);
    return;
  }
  if (e.key === 'Enter' || e.key === ' ' || e.key === 'Select' || e.key === 'OK' || e.key === 'Accept' || e.key === 'NumpadEnter' || e.keyCode === 13 || e.keyCode === 23) {
    if (focusEl) { e.preventDefault(); activate(); }
    return;
  }
  if (e.key === 'MediaPlayPause' || e.keyCode === 85 || e.keyCode === 179) { e.preventDefault(); $('play').click(); return; }
  if (e.key === 'MediaTrackNext' || e.keyCode === 87 || e.keyCode === 176) { e.preventDefault(); $('next').click(); return; }
  if (e.key === 'MediaTrackPrevious' || e.keyCode === 88 || e.keyCode === 177) { e.preventDefault(); $('prev').click(); return; }
  if (e.key === 'MediaStop') { e.preventDefault(); run('toggle'); return; }
  if (e.key === 'Escape' || e.key === 'GoBack') { if (dbgOn) toggleDbg(false); return; }
  if (e.key === 'd' || e.key === 'D') toggleDbg();
});
document.addEventListener('focusin', e => {
  const el = e.target && e.target.closest && e.target.closest('[data-nav]');
  if (el) setFocus(el);
});

let hub = true;
const NIGHT = { from:'23:00', to:'07:00' };
const H24 = true, APP = $('app'), DAYS = ['dom','lun','mar','mié','jue','vie','sáb'], MON = ['ene','feb','mar','abr','may','jun','jul','ago','sep','oct','nov','dic'];
let mode = 'lyr'; try { mode = localStorage.getItem('pbmode') === 'solo' ? 'solo' : 'lyr'; } catch (e) {}
let clockMin = -1, dateFmt = null;
try { dateFmt = new Intl.DateTimeFormat('es', { weekday:'long', day:'numeric', month:'long' }); } catch (e) {}
function clockTick(force){
  const d = new Date(), min = d.getMinutes();
  if (!force && min === clockMin) return;
  clockMin = min;
  let h = d.getHours(); const hh = h; if (!H24) h = h % 12 || 12;
  const tm = (H24 && h < 10 ? '0' : '') + h + ':' + String(d.getMinutes()).padStart(2, '0');
  const dt = DAYS[d.getDay()] + ' ' + d.getDate() + ' ' + MON[d.getMonth()];
  let longDate = dt; try { longDate = dateFmt ? dateFmt.format(d) : dt; } catch (e) {}
  const greet = hh < 12 ? 'Buenos días' : hh < 20 ? 'Buenas tardes' : 'Buenas noches';
  if (hub) { setTxt($('htime'), tm); setTxt($('hdate'), longDate); setTxt($('hgreet'), greet); }
  else { setTxt($('time'), tm); setTxt($('date'), longDate); setTxt($('greet'), greet); }
}
function setMode(m){ mode = m; APP.className = hub ? 'hub' : m; $('mode').classList.toggle('on', m === 'lyr'); try { localStorage.setItem('pbmode', m); } catch (e) {} clockTick(true); requestAnimationFrame(measure); }
function setHub(h){ if (h === hub) return; hub = h; APP.className = h ? 'hub' : mode; document.documentElement.classList.toggle('hub', h); if (!h) { setFocus($('play')); clearTimeout(rafId); tickLoop(); } else setFocus(null); if (h && lastState) hubUpdate(lastState); clockTick(true); requestAnimationFrame(measure); }
let hubT = 0;
function evalHub(){
  if (M && M.title) {
    if (hubT) { clearTimeout(hubT); hubT = 0; }
    if (hub) setHub(false);
  } else if (!hub && !hubT) {
    hubT = setTimeout(() => { hubT = 0; if (!(M && M.title)) { setHub(true); syncPaused(); } }, 2000);
  }
  syncPaused();
}
function syncPaused(){
  const p = !!(M && M.title && !M.playing && !hub);
  document.documentElement.classList.toggle('paused', p);
  if (p && focusEl && !navItems().includes(focusEl)) setFocus($('play'));
}
function nightTick(){ let on = false; if (NIGHT) { const m = x => { const p = x.split(':'); return +p[0]*60 + +p[1]; }, d = new Date(), t = d.getHours()*60 + d.getMinutes(), a = m(NIGHT.from), b = m(NIGHT.to);
  on = a <= b ? t >= a && t < b : t >= a || t < b; } $('night').className = on && !hub ? 'on' : ''; }
setInterval(clockTick, 5000); setInterval(nightTick, 30000); nightTick(); layout(); setMode(mode);
const favs = {}, favOf = k => favs[k] !== undefined ? favs[k] : (() => { try { return localStorage.getItem('fav:' + k) === '1'; } catch (e) { return false; } })();
const paintFav = () => { $('fav').classList.toggle('on', !!(key && favOf(key))); };
$('fav').onclick = () => { if (!key) return; spotifyToggleFav(); };

/* ===== Datos del hub ===== */
const RINGS = [
  {id:'cpu', label:'CPU', c:'var(--color-cpu)', i:'<rect x="9" y="9" width="6" height="6" rx="1"/><path d="M9 3v2m6-2v2M9 19v2m6-2v2M3 9h2m-2 6h2m14-6h2m-2 6h2"/>'},
  {id:'ram', label:'RAM', c:'var(--color-ram)', i:'<rect x="3" y="8" width="18" height="8" rx="2"/><path d="M7 16v3M12 16v3M17 16v3"/>'},
  {id:'gpu', label:'GPU', c:'var(--color-gpu)', i:'<rect x="2" y="4" width="20" height="14" rx="2"/><path d="M8 22h8M12 18v4"/>'},
  {id:'vram', label:'VRAM', c:'var(--color-vram)', i:'<path d="M4 4h16v16H4z"/><path d="M9 9h6v6H9z"/>'}
];
const STATS = [
  {id:'cputemp', label:'Temp CPU', u:'°', c:'var(--color-cpu)', i:'<path d="M14 14.76V3.5a2.5 2.5 0 0 0-5 0v11.26a4.5 4.5 0 1 0 5 0z"/>'},
  {id:'gputemp', label:'Temp GPU', u:'°', c:'var(--color-gpu)', i:'<path d="M14 14.76V3.5a2.5 2.5 0 0 0-5 0v11.26a4.5 4.5 0 1 0 5 0z"/>'},
  {id:'net', label:'Red', u:'', c:'var(--color-net)', i:'<path d="M5 12.55a11 11 0 0 1 14.08 0M8.53 16.11a6 6 0 0 1 6.95 0M12 20h.01"/>'},
  {id:'ping', label:'Ping', u:' ms', c:'var(--color-ping)', i:'<circle cx="12" cy="12" r="10"/><path d="M12 6v6l4 2"/>'},
  {id:'disk', label:'Disco', u:'', c:'#64d2ff', raw:true, i:'<path d="M22 12H2M5.45 5.11 2 12v6a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2v-6l-3.45-6.89A2 2 0 0 0 16.76 4H7.24a2 2 0 0 0-1.79 1.11z"/><path d="M6 16h.01M10 16h.01"/>'},
  {id:'uptime', label:'Encendido', u:'', c:'#30d158', raw:true, i:'<path d="M12 2v10"/><path d="M18.4 6.6a9 9 0 1 1-12.77.04"/>'}
];
const hubEl = {};   // HUB-JS-BUILD
(function(){
  RINGS.forEach((a, n) => { const d = document.createElement('div'); d.className = 't hg'; d.style.display = 'none'; d.style.setProperty('--accent', a.c); d.style.animationDelay = (n * 70) + 'ms';
    d.innerHTML = `<div class="lb"><svg viewBox="0 0 24 24">${a.i}</svg>${a.label}</div><div class="rg"><div class="vl"><span class="n">–</span><small>%</small></div></div><div class="sub"></div>`;
    $('rings').appendChild(d); hubEl[a.id] = { box: d, vl: d.querySelector('.n'), sub: d.querySelector('.sub') }; });
  STATS.forEach((a, n) => { const d = document.createElement('div'); d.className = 't hg' + (a.id === 'net' ? ' net' : '') + (a.raw ? ' raw' : ''); d.style.display = 'none'; d.style.setProperty('--accent', a.c); d.style.animationDelay = (280 + n * 70) + 'ms';
    d.innerHTML = `<div class="lb"><svg viewBox="0 0 24 24">${a.i}</svg>${a.label}</div><div class="vl">–</div>`;
    $('stats').appendChild(d); hubEl[a.id] = { box: d, vl: d.querySelector('.vl'), u: a.u }; });
})();

const g = (o, ns) => { if (o) for (const n of ns) if (o[n] != null) return o[n]; };
function N(v, ks){ if (v == null) return null; const t = typeof v;
  if (t === 'number') return isFinite(v) ? v : null; if (t === 'string') return v.trim() !== '' && isFinite(+v) ? +v : null;
  if (t === 'object') { for (const k of (ks || []).concat(['load','pct','percent','usage','value','temp','ms'])) { const x = N(v[k]); if (x != null) return x; }
    if (v.total > 0 && v.used != null) return N(v.used) / v.total * 100; } return null; }
const rate = v => { v = Math.max(0, v); const u = ['B','KB','MB','GB']; let i = 0; while (v >= 1024 && i < 3) { v /= 1024; i++; } return (v >= 100 || !i ? Math.round(v) : v.toFixed(1)) + ' ' + u[i] + '/s'; };

let hubSig = '';
function hubUpdate(s){
  const pc = (s && (s.pc || s.system || s.stats)) || {};
  const gp = (pc.gpus && pc.gpus[0]) || pc.gpu || {};
  const nt = g(pc, ['net','network']);
  const pingMs = N(s && s.ping && (s.ping.ms != null ? s.ping.ms : s.ping.avgMs));
  const ramPct = (pc.ramTotalGb > 0 && pc.ramUsedGb != null) ? pc.ramUsedGb / pc.ramTotalGb * 100 : null;
  const vramPct = (gp.vramTotal > 0 && gp.vramUsed != null) ? gp.vramUsed / gp.vramTotal * 100
    : (gp.sharedTotal > 0 && gp.sharedUsed != null) ? gp.sharedUsed / gp.sharedTotal * 100 : null;
  let netD = null, netU = null;
  if (nt && typeof nt === 'object') { netD = N(g(nt, ['down','rx','in','recv'])); netU = N(g(nt, ['up','tx','out','sent'])); }
  if (netD == null) netD = N(g(pc, ['netDownBps','netDown','downBps']));
  if (netU == null) netU = N(g(pc, ['netUpBps','netUp','upBps']));
  const V = {
    cpu: N(g(pc, ['cpu','cpuLoad','cpu_load'])),
    ram: N(g(pc, ['ram','mem','memory'])),
    gpu: N(gp, ['load','usage','util']),
    vram: N(g(gp, ['vram','vramPct','vram_pct'])),
    cputemp: N(g(pc, ['cputemp','cpuTemp','cpu_temp']), ['temp']),
    gputemp: N(g(gp, ['temp','temperature'])),
    ping: pingMs != null ? pingMs : N(g(pc, ['ping']))
  };
  if (V.ram == null) V.ram = ramPct;
  if (V.vram == null) V.vram = vramPct;
  if (V.gputemp == null) V.gputemp = N(g(gp, ['gputemp','gpuTemp']));
  if (V.cputemp == null && pc.cpu && typeof pc.cpu === 'object') V.cputemp = N(pc.cpu.temp);
  const dk = pc.disks && pc.disks[0];
  if (dk && dk.totalGb) V.disk = Math.round(dk.usedGb) + ' / ' + Math.round(dk.totalGb) + ' GB';
  if (pc.uptimeSec != null) { const sec = +pc.uptimeSec, hh = Math.floor(sec/3600), dd = Math.floor(hh/24);
    V.uptime = dd ? dd + 'd ' + (hh%24) + 'h' : hh + 'h ' + Math.floor(sec%3600/60) + 'm'; }
  let nv = null;
  if (netD != null || netU != null) nv = '↓ ' + rate(netD || 0) + '\n↑ ' + rate(netU || 0);

  const subFor = id => {
    if (id === 'ram' && pc.ramUsedGb != null && pc.ramTotalGb) return (+pc.ramUsedGb).toFixed(1) + ' / ' + (+pc.ramTotalGb).toFixed(1) + ' GB';
    if (id === 'vram') { if (gp.vramUsed != null && gp.vramTotal) return gp.vramUsed + ' / ' + gp.vramTotal; if (gp.sharedUsed != null && gp.sharedTotal) return gp.sharedUsed + ' / ' + gp.sharedTotal; }
    if (id === 'gpu' && gp.name) return String(gp.name).replace(/\(R\)/gi, '').replace(/\s*Graphics\b/i, '').trim().slice(0, 20);
    return '';
  };

  const sig = [V.cpu, V.ram, V.gpu, V.vram, V.cputemp, V.gputemp, V.ping, V.disk, V.uptime, nv, subFor('ram'), subFor('gpu'), subFor('vram'), s && s.host].join('|');
  if (sig === hubSig) return;
  hubSig = sig;

  const vis = []; let ns = 0;   // HUB-JS-RENDER
  RINGS.forEach(a => { const e = hubEl[a.id], v = V[a.id]; if (v == null) { e.box.style.display = 'none'; return; }
    e.box.style.display = ''; vis.push(e.box);
    const p = Math.max(0, Math.min(100, v));
    setTxt(e.vl, String(Math.round(p))); setTxt(e.sub, subFor(a.id));
    e.box.classList.toggle('hi', p >= 90); });
  vis.forEach((b, i) => { b.style.gridColumn = (vis.length > 1 && vis.length % 2 && i === vis.length - 1) ? '1 / -1' : ''; });
  $('rings').style.display = vis.length ? '' : 'none';
  STATS.forEach(a => { const e = hubEl[a.id], v = a.id === 'net' ? nv : V[a.id]; if (v == null) { e.box.style.display = 'none'; return; }
    ns++; e.box.style.display = '';
    const h = a.raw ? String(v) : typeof v === 'string' ? v.split('\n').map((l, i) => '<span class="' + (i ? 'up' : 'dn') + '">' + l.slice(0, 1) + '</span>' + l.slice(1)).join('<br>') : Math.round(v) + '<small>' + e.u.trim() + '</small>';
    if (e.h !== h) { e.h = h; e.vl.innerHTML = h; }
    if (/temp$/.test(a.id)) { e.box.classList.toggle('hot', v >= 85); e.box.classList.toggle('warm', v >= 70 && v < 85); } });
  $('stats').style.display = ns ? '' : 'none';
  const tot = vis.length + ns, any = tot > 0, st = $('hubStatus');
  const stSig = (any ? '1|' + ((s && s.host) || '') : '0');
  if (st.dataset.s !== stSig) { st.dataset.s = stSig; st.classList.toggle('live', any);
    setTxt($('hubStatusTitle'), any ? 'Sistema en línea' : 'Esperando conexión'); setTxt($('hubStatusText'), any ? ('Telemetría activa' + (s && s.host ? ' · ' + s.host : '')) : 'Los datos del equipo aparecerán aquí');
    $('hubEmpty').style.display = any ? 'none' : 'flex'; }
  setTxt($('hubMeta'), any ? tot + ' señales' : 'sin señal');
}
let ht = 0, htT; $('htime').onclick = () => { clearTimeout(htT); htT = setTimeout(() => ht = 0, 1200); if (++ht >= 5) { ht = 0; toggleDbg(); } };

function onState(s){
  bootOff();
  lastState = s; if (!SPOTIFY_MODE && !(nState++ % 30)) discover(s);
  let m = norm(s); const prevM = M; if (hub && !SPOTIFY_MODE) hubUpdate(s);
  if (!m || !m.title) { M = m; setTxt(E.title, 'Sin canción'); setTxt(E.artist, 'Reproduce algo en tu PC'); clearCover(); key = ''; setPlay(); evalHub(); renderDbg(); return; }
  const k = m.title + '|' + m.artist, arts = artCands(raw), ak = arts.length + '|' + arts.map(u => u.length + ':' + u.slice(0, 48)).join('|');
  const same = prevM && k === key;
  posDirty = true;
  if (!same) pending = null;
  let confirmed = false;
  if (pending) {
    if (performance.now() > pending.until) pending = null;
    else if (m.playing !== pending.playing) { m.playing = pending.playing; m.pos = base; }
    else { confirmed = true; pending = null; }
  }
  const drift = Math.abs(m.pos - (same ? base + (prevM.playing ? performance.now() - at : 0) : -1e9));
  M = m;
  if (confirmed && !m.playing) at = performance.now();          // confirma pausa: no muevas la letra
  else if (!same || prevM.playing !== m.playing || drift > 1200) { base = m.pos; at = performance.now(); }
  setTxt(E.title, m.title); setTxt(E.artist, [m.artist, m.album].filter(Boolean).join(' — ')); setPlay();
  if (!same) {
    const meta = $('meta'); meta.classList.remove('fade'); void meta.offsetWidth; meta.classList.add('fade');
    E.fill.style.transition = 'none'; E.fill.style.transform = 'scaleX(0)'; void E.fill.offsetWidth; E.fill.style.transition = '';
    lastSec = -1; lastFill = -1;
    key = k; artLog = []; T.state = performance.now(); T.sw = T.press ? Math.round(T.state - T.press) : null; T.press = 0; T.ly = T.art = null; clearTimeout(busyT); E.title.style.opacity = ''; paintFav(); checkFavLibrary(); if (!realPal) hashPal(k); loadLyrics(m, k); E.cover.dataset.ak = ak;
    if (artMem[k]) setCover(artMem[k]); else loadArt(arts, k); }
  else if (ak !== E.cover.dataset.ak) { E.cover.dataset.ak = ak; loadArt(arts, k); }
  evalHub(); renderDbg();
}

const TICK = TV ? 150 : LITE ? 250 : 100;
let rafId;
function tickLoop() {
  if (!document.hidden) {
    if (M && (M.playing || posDirty)) {
      posDirty = false;
      const t = now(), sec = t/1000|0;
      if (sec !== lastSec) { lastSec = sec; setTxt(E.cur, fmt(t)); setTxt(E.dur, M.dur ? '-' + fmt(M.dur - t) : '–:––'); }
      const f = M.dur ? Math.round(t/M.dur*400)/400 : 0;
      if (f !== lastFill) { lastFill = f; E.fill.style.transform = 'scaleX(' + f + ')'; E.bar.setAttribute('aria-valuenow', Math.round(f*100)); }
      if (L.length && !plain) { const li = indexAt(t); if (li !== idx) setActive(li); }
    }
  }
  pushMedia();
  rafId = setTimeout(tickLoop, hub ? 1000 : (document.documentElement.classList.contains('lite') ? 250 : (document.documentElement.classList.contains('rich') ? TICK : 200)));
}
tickLoop();

if (window.ResizeObserver) new ResizeObserver(measure).observe(document.body); else window.addEventListener('resize', measure);
requestAnimationFrame(measure);

$('mode').onclick = () => setMode(mode === 'lyr' ? 'solo' : 'lyr');
let taps = 0, tapT, mode0;
E.cover.onclick = () => { if (!taps) mode0 = mode; clearTimeout(tapT); tapT = setTimeout(() => taps = 0, 1200);
  if (++taps >= 5) { taps = 0; setMode(mode0); toggleDbg(); } else setMode(mode === 'lyr' ? 'solo' : 'lyr'); };
function toggleDbg(v){ dbgOn = v == null ? !dbgOn : v; $('dbg').style.display = dbgOn ? 'block' : 'none'; renderDbg(); }
function renderDbg(){
  if (!dbgOn) return; const s = lastState || {};
  $('dbg').textContent = 'phonebox: ' + (window.phonebox ? 'OK' : 'NO') + ' | lite: ' + LITE + ' | tv: ' + TV + '\nstate keys: ' + Object.keys(s).join(', ') +
    '\nusando: prev=' + (found.prev||SC.prev) + ' toggle=' + (found.toggle||SC.toggle) + ' next=' + (found.next||SC.next) + ' seek=' + (found.seek||SC.seek) +
    '\nletras: ' + (plain ? 'planas' : L.length ? 'sincronizadas' : 'sin letras') + ' · idx ' + idx + ' · push ' + (pushedLyr ? (kEq(pushedLyr.key, key) ? 'sí' : 'otra') : 'no') +
    '\nlatencia: botón→título ' + (T.sw != null ? T.sw + ' ms' : '–') + ' · letras ' + (T.ly != null ? T.ly + ' ms' : '–') + ' · carátula ' + (T.art != null ? T.art + ' ms' : '–') +
    '\nmedia: ' + JSON.stringify(s.media, (k,v) => typeof v === 'string' && v.length > 80 ? v.slice(0,50) + '…(' + v.length + ')' : v, 1) + '\npc: ' + JSON.stringify(s.pc, (k, v) => typeof v === 'string' && v.length > 60 ? v.slice(0, 40) + '…' : v).slice(0, 700) + '\ncarátula:\n' + artLog.join('\n');
}
/* ===== Spotify: PKCE + Web API + Web Playback SDK (audio en ESTE equipo) =====
   CONFIG: pega tu Client ID de developer.spotify.com/dashboard (con PKCE no se usa Client Secret).
   También puede venir de localStorage 'sp_client_id' (útil para probar sin recompilar). */
const SP = {
  clientId: (function(){ try { return localStorage.getItem('sp_client_id') || ''; } catch (e) { return ''; } })() || '21bba62f09084d30a5f7a005775ea69e',
  nativeRedirect: 'phoneboxhub://callback',
  webUrl: (function(){ try { return localStorage.getItem('sp_web_url') || ''; } catch (e) { return ''; } })(),
  scopes: 'streaming user-read-playback-state user-modify-playback-state user-read-currently-playing user-library-read user-library-modify playlist-read-private playlist-read-collaborative user-read-recently-played',
  backoffUntil: 0
};
function hasNative(){ return !!(window.NativeBridge && NativeBridge.openAuth); }
function spotifyRedirect(){
  if (hasNative()) return SP.nativeRedirect;
  var o = location.origin || '';
  if (o.indexOf('http') === 0) return o + location.pathname;
  return 'https://appassets.androidplatform.net/assets/index.html';
}
function b64urlBytes(bytes){
  var bin = '';
  for (var i = 0; i < bytes.length; i += 8192) bin += String.fromCharCode.apply(null, bytes.slice(i, i + 8192));
  return btoa(bin).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
/* SHA-256 puro (respaldo si crypto.subtle no existe: contextos no seguros / WebViews viejos) */
function sha256B64Fallback(str){
  var K = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2];
  var H = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];
  var bytes = [], i;
  for (i = 0; i < str.length; i++) bytes.push(str.charCodeAt(i) & 255);
  var bitLen = bytes.length * 8;
  bytes.push(0x80);
  while ((bytes.length % 64) !== 56) bytes.push(0);
  bytes.push(0, 0, 0, 0, (bitLen >>> 24) & 255, (bitLen >>> 16) & 255, (bitLen >>> 8) & 255, bitLen & 255);
  function rotr(x, n){ return (x >>> n) | (x << (32 - n)); }
  var w = new Array(64), t, blk;
  for (blk = 0; blk < bytes.length; blk += 64) {
    for (t = 0; t < 16; t++) w[t] = (bytes[blk + t*4] << 24) | (bytes[blk + t*4 + 1] << 16) | (bytes[blk + t*4 + 2] << 8) | bytes[blk + t*4 + 3];
    for (t = 16; t < 64; t++) {
      var s0 = rotr(w[t-15], 7) ^ rotr(w[t-15], 18) ^ (w[t-15] >>> 3);
      var s1 = rotr(w[t-2], 17) ^ rotr(w[t-2], 19) ^ (w[t-2] >>> 10);
      w[t] = (w[t-16] + s0 + w[t-7] + s1) | 0;
    }
    var a=H[0], b=H[1], c=H[2], d=H[3], e=H[4], f=H[5], g=H[6], h=H[7];
    for (t = 0; t < 64; t++) {
      var S1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      var ch = (e & f) ^ (~e & g);
      var temp1 = (h + S1 + ch + K[t] + w[t]) | 0;
      var S0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      var maj = (a & b) ^ (a & c) ^ (b & c);
      var temp2 = (S0 + maj) | 0;
      h = g; g = f; f = e; e = (d + temp1) | 0; d = c; c = b; b = a; a = (temp1 + temp2) | 0;
    }
    H[0]=(H[0]+a)|0; H[1]=(H[1]+b)|0; H[2]=(H[2]+c)|0; H[3]=(H[3]+d)|0;
    H[4]=(H[4]+e)|0; H[5]=(H[5]+f)|0; H[6]=(H[6]+g)|0; H[7]=(H[7]+h)|0;
  }
  var out = [];
  for (i = 0; i < 8; i++) out.push((H[i] >>> 24) & 255, (H[i] >>> 16) & 255, (H[i] >>> 8) & 255, H[i] & 255);
  return b64urlBytes(out);
}
function sha256B64(str){
  if (window.crypto && crypto.subtle && crypto.subtle.digest && window.TextEncoder) {
    return crypto.subtle.digest('SHA-256', new TextEncoder().encode(str)).then(function(h){ return b64urlBytes(Array.prototype.slice.call(new Uint8Array(h))); });
  }
  return Promise.resolve(sha256B64Fallback(str));
}
function genVerifier(){
  var chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~', v = '', arr = new Uint8Array(64);
  if (window.crypto && crypto.getRandomValues) crypto.getRandomValues(arr); else for (var i = 0; i < 64; i++) arr[i] = (Math.random() * 256) | 0;
  for (var j = 0; j < 64; j++) v += chars[arr[j] % chars.length];
  return v;
}
function storeTokens(j){
  try {
    localStorage.setItem('sp_access', j.access_token);
    if (j.refresh_token) localStorage.setItem('sp_refresh', j.refresh_token);
    localStorage.setItem('sp_expires', String(Date.now() + ((j.expires_in || 3600) * 1000)));
  } catch (e) {}
}
function isLogged(){ try { return !!localStorage.getItem('sp_refresh'); } catch (e) { return false; } }
var refreshP = null;
function spotifyToken(force){
  var at = null, exp = 0;
  try { at = localStorage.getItem('sp_access'); exp = +localStorage.getItem('sp_expires') || 0; } catch (e) {}
  if (at && !force && exp > Date.now() + 60000) return Promise.resolve(at);
  var rt = null;
  try { rt = localStorage.getItem('sp_refresh'); } catch (e) {}
  if (!rt) return Promise.resolve(null);
  if (!refreshP) {
    var body = new URLSearchParams({ grant_type: 'refresh_token', refresh_token: rt, client_id: SP.clientId });
    refreshP = fetch('https://accounts.spotify.com/api/token', { method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: body.toString() })
      .then(function(r){ return r.json(); })
      .then(function(j){ if (j && j.access_token) { storeTokens(j); return j.access_token; } return null; })
      .catch(function(){ return null; })
      .then(function(v){ refreshP = null; return v; });
  }
  return refreshP;
}
function spotifyLogin(){
  if (!SP.clientId || SP.clientId === 'TU_CLIENT_ID_DE_SPOTIFY') { toast('Falta el Client ID de Spotify en la configuración', 5000, true); return; }
  var verifier = genVerifier();
  try { localStorage.setItem('sp_verifier', verifier); } catch (e) {}
  sha256B64(verifier).then(function(challenge){
    var q = new URLSearchParams({ client_id: SP.clientId, response_type: 'code', redirect_uri: spotifyRedirect(), scope: SP.scopes, code_challenge_method: 'S256', code_challenge: challenge, state: 'hub1' });
    var url = 'https://accounts.spotify.com/authorize?' + q.toString();
    if (hasNative()) { setHubStatus('Conectando…', 'Completa el inicio de sesión de Spotify', '…'); NativeBridge.openAuth(url); }
    else location.href = url;
  });
}
function spotifyExchange(code){
  var verifier = null;
  try { verifier = localStorage.getItem('sp_verifier'); } catch (e) {}
  if (!verifier) { toast('Sesión caducada: vuelve a conectar', 4000, true); showLogin(true); return; }
  var body = new URLSearchParams({ grant_type: 'authorization_code', code: code, redirect_uri: spotifyRedirect(), client_id: SP.clientId, code_verifier: verifier });
  fetch('https://accounts.spotify.com/api/token', { method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: body.toString() })
    .then(function(r){ return r.json().then(function(j){ return { ok: r.ok, status: r.status, j: j }; }); })
    .then(function(res){
      if (!res.ok || !res.j || !res.j.access_token) { toast('Spotify no aceptó la conexión (' + res.status + ')', 5000, true); showLogin(true); return; }
      storeTokens(res.j);
      try { localStorage.removeItem('sp_verifier'); history.replaceState(null, '', location.pathname); if (window.NativeBridge && NativeBridge.clearHistory) NativeBridge.clearHistory(); } catch (e) {}
      toast('Spotify conectado');
      afterLogin();
    })
    .catch(function(){ toast('Error de red al conectar con Spotify', 5000, true); showLogin(true); });
}
window.__spotifyCode = function(code){
  if (!code) return;
  try { if (window.NativeBridge && NativeBridge.consumeCode) NativeBridge.consumeCode(); } catch (e) {}
  spotifyExchange(code);
};
function spotifyApi(path, opts){
  opts = opts || {};
  return spotifyToken(false).then(function(token){
    if (!token) { var er = new Error('no-token'); er.status = 0; throw er; }
    function doFetch(t){
      var headers = { 'Authorization': 'Bearer ' + t };
      var body = null;
      if (opts.json) { headers['Content-Type'] = 'application/json'; body = JSON.stringify(opts.json); }
      if (opts.body) body = opts.body;
      return fetch('https://api.spotify.com/v1' + path, { method: opts.method || 'GET', headers: headers, body: body });
    }
    return doFetch(token).then(function(r){
      if (r.status === 401) return spotifyToken(true).then(function(t2){ return t2 ? doFetch(t2) : r; });
      return r;
    }).then(function(r){
      if (r.status === 429) {
        var ra = parseInt(r.headers.get('Retry-After') || '5', 10) || 5;
        SP.backoffUntil = Date.now() + ra * 1000;
        toast('Spotify pide esperar ' + ra + ' s', 3500, true);
      }
      if (r.status === 204) return { status: 204, json: null };
      return r.json().catch(function(){ return null; }).then(function(j){ return { status: r.status, json: j }; });
    });
  });
}
/* --- Paleta real desde la carátula de Spotify (i.scdn.co permite CORS) --- */
const palCache = {};
function extractPalette(url){
  if (!url || palCache[url]) return;
  palCache[url] = 1;
  try {
    var im = new Image();
    im.crossOrigin = 'anonymous';
    im.onload = function(){
      try {
        var c = document.createElement('canvas'); c.width = 24; c.height = 24;
        var x = c.getContext('2d'); x.drawImage(im, 0, 0, 24, 24);
        var d = x.getImageData(0, 0, 24, 24).data, buckets = {}, lumSum = 0, chrSum = 0, n = 0, i;
        for (i = 0; i < d.length; i += 16) {
          var r = d[i], g = d[i+1], b = d[i+2];
          lumSum += (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255; n++;
          var mx = Math.max(r, g, b), mn = Math.min(r, g, b);
          chrSum += mx ? (mx - mn) / mx : 0;
          var bk = [r >> 5, g >> 5, b >> 5].join(',');
          var cur = buckets[bk] || (buckets[bk] = { n: 0, r: 0, g: 0, b: 0 });
          cur.n++; cur.r += r; cur.g += g; cur.b += b;
        }
        var ranked = Object.keys(buckets).map(function(k){ return buckets[k]; }).sort(function(a, b){ return b.n - a.n; });
        var mid = ranked.filter(function(o){ var l = (0.2126 * (o.r / o.n) + 0.7152 * (o.g / o.n) + 0.0722 * (o.b / o.n)) / 255; return l > 0.04 && l < 0.90; });
        var picked = (mid.length >= 3 ? mid : ranked).slice(0, 5);
        var cols = picked.map(function(o){ return '#' + [o.r / o.n, o.g / o.n, o.b / o.n].map(function(v){ return Math.round(v).toString(16).padStart(2, '0'); }).join(''); });
        if (!cols.length) return;
        var nodes = ANCH.map(function(a){ return { x: a[0], y: a[1], w: 1 }; });
        applyRealPalette({ colors: cols, edge: cols[0], lum: n ? lumSum / n : 0.4, chroma: n ? chrSum / n : 0, nodes: nodes });
      } catch (e) {}
    };
    im.onerror = function(){};
    im.src = url;
  } catch (e) {}
}
/* --- Estado: polling a /me/player (el tickLoop local interpola entre sondeos) --- */
let pollTimer = null, pollInFlight = false, localDeviceId = '', localActive = false, sdkPlayer = null, sdkReady = false, extDevice = null;
function schedulePoll(ms){ clearTimeout(pollTimer); pollTimer = setTimeout(pollPlayer, ms); }
function pollSoon(){ schedulePoll(700); }
function pickImg(images, target){
  if (!images || !images.length) return '';
  var sorted = images.slice().sort(function(a, b){ return (a.width || 0) - (b.width || 0); });
  for (var i = 0; i < sorted.length; i++) if ((sorted[i].width || 0) >= target) return sorted[i].url || '';
  return sorted[sorted.length - 1].url || '';
}
function spotifyToState(p){
  var it = p.item || null;
  if (!it) return { media: { title: '', artist: '', album: '', posMs: 0, durMs: 0, playing: false } };
  var img = { url: pickImg(it.album && it.album.images, 640) };
  return { media: { title: it.name || '', artist: (it.artists || []).map(function(a){ return a.name; }).join(', '), album: it.album ? it.album.name : '', posMs: p.progress_ms || 0, durMs: it.duration_ms || 0, playing: !!p.is_playing, id: it.id || '', coverUrl: img.url || '' } };
}
function pollPlayer(){
  if (localMode) {
    /* Si Spotify arranca en ESTE mus mientras suena un local, que el local se detenga solo (nada de doble audio) */
    spotifyApi('/me/player').then(function(r){
      if (r.status === 200 && r.json && r.json.is_playing && r.json.device && r.json.device.id === localDeviceId) { stopLocalAudio(); pollSoon(); }
    }).catch(function(){});
    schedulePoll(6000);
    return;
  }
  if (pollInFlight) { schedulePoll(3000); return; }
  if (Date.now() < SP.backoffUntil) { schedulePoll(5000); return; }
  pollInFlight = true;
  spotifyApi('/me/player').then(function(r){
    pollInFlight = false;
    if (r.status === 200 && r.json) {
      localActive = !!(localDeviceId && r.json.device && r.json.device.id === localDeviceId);
      currentDeviceName = (r.json.device && r.json.device.name) || '';
      curShuffle = !!r.json.shuffle_state; curRepeat = r.json.repeat_state || 'off';
      if (r.json.device && r.json.device.volume_percent != null) currentVolume = r.json.device.volume_percent;
      bootHomeDone = true;
      /* Detector de rechazo en dispositivos Connect: si pedimos una pista y
         suena otra (salto) o no arranca, rescatarla por YouTube en este equipo */
      if (expectTrack) {
        var expUri = r.json.item && r.json.item.uri, expAge = Date.now() - expectTrack.at;
        if (expUri && expUri === expectTrack.uri) expectTrack = null;
        else if (expAge > 2500 && Date.now() - lastSkipAt > 3000 && expUri && expUri !== expectTrack.prevUri) { var et = expectTrack.track; expectTrack = null; toast('Esa canción no suena ahí; probando YouTube…', 3500); playYouTubeInstead(et); }
        else if (expAge > 12000) { var et2 = expectTrack.track; expectTrack = null; toast('Esa canción no arrancó ahí; probando YouTube…', 3500); playYouTubeInstead(et2); }
      }
      syncKeepAwake(localActive && !!r.json.is_playing);
      updateLocalBtn();
      onState(spotifyToState(r.json));
      schedulePoll(r.json.is_playing ? 3000 : 12000);
    } else if (r.status === 204) {
      localActive = false; currentDeviceName = ''; updateLocalBtn(); syncKeepAwake(false);
      if (!bootHomeDone) { bootHomeDone = true; openHome(); }
      if (expectTrack && Date.now() - expectTrack.at > 12000) { var et3 = expectTrack.track; expectTrack = null; toast('Esa canción no arrancó ahí; probando YouTube…', 3500); playYouTubeInstead(et3); }
      onState({ media: { title: '', artist: '', album: '', posMs: 0, durMs: 0, playing: false } });
      refreshExtDevice();
      schedulePoll(12000);
    } else if (r.status === 403 || r.status === 404) { refreshExtDevice(); schedulePoll(15000); }
    else schedulePoll(8000);
  }).catch(function(){ pollInFlight = false; schedulePoll(8000); });
}
/* --- Controles --- */
function devParam(sep){ return (localActive && localDeviceId) ? sep + 'device_id=' + encodeURIComponent(localDeviceId) : ''; }
function noDeviceToast(){
  if (localDeviceId) toast('Sin reproducción activa: pulsa «Reproducir en esta pantalla» o abre Spotify aquí', 4500, true);
  else toast('Sin dispositivo Spotify: abre Spotify en este equipo o en otro', 4500, true);
}
function spotifyControl(role, v){
  if (!isLogged()) { toast('Conecta Spotify primero', 3500, true); showLogin(true); return false; }
  /* Capturar la intención AHORA, síncrono: el handler del botón voltea M.playing
     optimísticamente justo después de llamar a run(), y leerlo en el .then()
     asíncrono enviaba la orden contraria (la pausa no servía). */
  var wasPlaying = !!(M && M.title && M.playing), hasTitle = !!(M && M.title);
  var devIdSnap = (localActive && localDeviceId) ? localDeviceId : '';
  if (role === 'toggle' && hasTitle && !localMode) stopLocalAudio();
  if (role === 'toggle' && localActive) activateSdk();
  if (role === 'prev' || role === 'next') lastSkipAt = Date.now();
  if (localMode && (localNativeOn || localAudio)) {
    if (role === 'toggle') {
      if (localNativeOn) {
        if (nativePaused) { NativeBridge.resumeLocalNative(); nativePaused = false; }
        else { NativeBridge.pauseLocalNative(); nativePaused = true; }
        refreshLocalBadges();
      } else if (localAudio.paused) { localAudio.play().then(function(){ refreshLocalBadges(); }).catch(function(){}); }
      else { localAudio.pause(); refreshLocalBadges(); }
      return true;
    }
    if (role === 'prev' || role === 'next') {
      refreshDownloads();
      var li = downloadsCache.findIndex(function(f){ return f.name === localFile; });
      var curPos = localNativeOn ? nativePos : Math.round((localAudio.currentTime || 0) * 1000);
      if (role === 'prev' && curPos > 3000) {
        if (localNativeOn) NativeBridge.seekLocalNative(0); else localAudio.currentTime = 0;
        return true;
      }
      var ni = (role === 'next' && localShuffle) ? pickNextLocalIndex(li) : li + (role === 'next' ? 1 : -1);
      if (ni >= 0 && ni < downloadsCache.length) playLocalFile(downloadsCache[ni].name);
      return true;
    }
    if (role === 'seek') {
      if (localNativeOn) { try { NativeBridge.seekLocalNative(Math.round(Math.max(0, v) * 1000)); } catch (e) {} }
      else { try { localAudio.currentTime = Math.max(0, v); } catch (e) {} }
      return true;
    }
  }
  function devQ(sep){ return devIdSnap ? sep + 'device_id=' + encodeURIComponent(devIdSnap) : ''; }
  (function(){
    spotifyToken(false).then(function(){
      if (role === 'seek') {
        return spotifyApi('/me/player/seek?position_ms=' + Math.max(0, Math.round(v * 1000)) + devQ('&'), { method: 'PUT' })
          .then(function(r){ if (r.status === 404) noDeviceToast(); pollSoon(); });
      }
      if (role === 'prev' || role === 'next') {
        return spotifyApi('/me/player/' + (role === 'prev' ? 'previous' : 'next') + devQ('?'), { method: 'POST' })
          .then(function(r){ if (r.status === 404) noDeviceToast(); else pollSoon(); });
      }
      if (role === 'toggle') {
        if (hasTitle && wasPlaying) {
          return spotifyApi('/me/player/pause' + devQ('?'), { method: 'PUT' }).then(function(r){
            if (r.status === 404) noDeviceToast(); else if (r.status >= 300) toast('No se pudo pausar (' + r.status + ')', 3500, true); pollSoon(); });
        }
        if (hasTitle) {
          return spotifyApi('/me/player/play' + devQ('?'), { method: 'PUT' }).then(function(r){
            if (r.status === 404) noDeviceToast(); else if (r.status >= 300) toast('No se pudo reanudar (' + r.status + ')', 3500, true); pollSoon(); });
        }
        /* Nada sonando en ningún lado: arrancar aquí (SDK local o app oficial de este equipo) */
        return startSomewhere().then(function(ok){ if (!ok) noDeviceToast(); pollSoon(); });
      }
      return null;
    }).catch(function(){});
  })();
  return true;
}
function activateSdk(){ try { if (sdkPlayer && sdkPlayer.activateElement) sdkPlayer.activateElement(); } catch (e) {} }
function transferLocal(){
  if (!localDeviceId) { toast('Este equipo aún no puede reproducir localmente', 3500, true); return Promise.resolve(false); }
  activateSdk();
  return spotifyApi('/me/player', { method: 'PUT', json: { device_ids: [localDeviceId], play: true } }).then(function(r){
    if (r.status >= 200 && r.status < 300) { localActive = true; updateLocalBtn(); toast('Sonando en esta pantalla'); pollSoon(); return true; }
    toast('No se pudo reproducir aquí (' + r.status + ')', 4000, true);
    return false;
  }).catch(function(){ return false; });
}
/* --- "Que suene en este equipo" sin SDK: la app oficial de Spotify instalada aquí es un dispositivo Connect --- */
function isThisPhysicalDevice(d){
  var m = /;\s*([^;]+?)\s+Build\//.exec(UA), model = m ? m[1].trim().toLowerCase() : '';
  var hay = ((d.name || '') + ' ' + (d.manufacturer || '')).toLowerCase();
  if (model && hay.indexOf(model) >= 0) return true;
  if (TV && (hay.indexOf('fire') >= 0 || d.type === 'TV' || d.type === 'STB')) return true;
  return false;
}
function findExternalDevice(){
  return spotifyApi('/me/player/devices').then(function(r){
    if (r.status !== 200 || !r.json || !r.json.devices) return null;
    var devs = r.json.devices.filter(function(d){ return !d.is_restricted; });
    if (!devs.length) return null;
    var pick = null, i;
    for (i = 0; i < devs.length; i++) if (isThisPhysicalDevice(devs[i])) { pick = devs[i]; break; }
    if (!pick) {
      var want = TV ? /tv|stb|fire|bravia/i : /smartphone|phone|mobile/i;
      for (i = 0; i < devs.length; i++) if (want.test((devs[i].name || '') + ' ' + (devs[i].type || '') + ' ' + (devs[i].manufacturer || ''))) { pick = devs[i]; break; }
    }
    if (!pick && devs.length === 1) pick = devs[0];
    return pick;
  }).catch(function(){ return null; });
}
function refreshExtDevice(){
  findExternalDevice().then(function(d){ extDevice = d; updateLocalBtn(); });
}
function transferToDevice(id, name){
  function attempt(){ return spotifyApi('/me/player', { method: 'PUT', json: { device_ids: [id], play: true } }); }
  return attempt().then(function(r){
    if ((r.status === 404 || r.status === 403)) return new Promise(function(res){ setTimeout(function(){ attempt().then(res); }, 900); });
    return r;
  }).then(function(r){
    if (r.status >= 200 && r.status < 300) { toast('Sonando en ' + name); pollSoon(); return true; }
    toast('No se pudo reproducir en ' + name + ' (' + r.status + ')', 4000, true);
    return false;
  }).catch(function(){ return false; });
}
function startSomewhere(){
  if (localDeviceId) return transferLocal();
  return findExternalDevice().then(function(d){
    extDevice = d; updateLocalBtn();
    if (!d) return false;
    return transferToDevice(d.id, d.name || 'este equipo');
  });
}
/* --- Favorito contra la biblioteca (ruta nueva /me/library, respaldo /me/tracks) --- */
function libContains(id){
  return spotifyApi('/me/library/contains?uris=' + encodeURIComponent('spotify:track:' + id)).then(function(r){
    if (r.status === 404) return spotifyApi('/me/tracks/contains?ids=' + encodeURIComponent(id));
    return r;
  }).then(function(r){ return !!(r.json && r.json[0]); });
}
function libSet(id, on){
  return spotifyApi('/me/library?uris=' + encodeURIComponent('spotify:track:' + id), { method: on ? 'PUT' : 'DELETE' }).then(function(r){
    if (r.status === 404) return spotifyApi('/me/tracks?ids=' + encodeURIComponent(id), { method: on ? 'PUT' : 'DELETE' });
    return r;
  });
}
function checkFavLibrary(){
  if (!M || !M.id || !isLogged()) return;
  var k = key, id = M.id;
  libContains(id).then(function(v){ if (k === key) { favs[k] = v; paintFav(); } }).catch(function(){});
}
function spotifyToggleFav(){
  if (!M || !M.id) { toast('Sin canción de Spotify', 3000, true); return; }
  var on = !favOf(key), id = M.id;
  favs[key] = on; paintFav();
  libSet(id, on).then(function(r){
    if (r.status >= 200 && r.status < 300) {
      try { on ? localStorage.setItem('fav:' + key, '1') : localStorage.removeItem('fav:' + key); } catch (e) {}
      toast(on ? 'Añadido a Me gusta' : 'Eliminado de Me gusta');
    } else { favs[key] = !on; paintFav(); toast('No se pudo guardar (' + r.status + ')', 4000, true); }
  }).catch(function(){ favs[key] = !on; paintFav(); toast('Error de red al guardar', 4000, true); });
}
/* --- Web Playback SDK: registra ESTE equipo como dispositivo de Spotify Connect --- */
/* Cada instalación es SU PROPIO mus: nombre único por equipo para saber adónde va el audio */
function modelNice(){
  var model = '';
  try { if (window.NativeBridge && NativeBridge.deviceModel) model = NativeBridge.deviceModel(); } catch (e) {}
  if (!model) { var m = /;\s*([^;]+?)\s+Build\//.exec(UA); model = m ? m[1].trim() : ''; }
  if (/^AFT/i.test(model)) return 'Fire TV';
  return model || 'este equipo';
}
function localDeviceName(){
  var s = '';
  try { s = localStorage.getItem('sp_device_name') || ''; } catch (e) {}
  if (s) return s;
  var n = 'mus · ' + modelNice();
  try { localStorage.setItem('sp_device_name', n); } catch (e) {}
  return n;
}
function cycleLocalName(){
  var presets = ['mus · ' + modelNice(), 'mus · Sala', 'mus · Cocina', 'mus · Cuarto', 'mus · Oficina', 'mus · Terraza'];
  var cur = localDeviceName(), idx = presets.indexOf(cur);
  var next = presets[(idx + 1) % presets.length];
  try { localStorage.setItem('sp_device_name', next); } catch (e) {}
  try { if (sdkPlayer && sdkPlayer.disconnect) sdkPlayer.disconnect(); } catch (e) {}
  sdkPlayer = null; sdkReady = false; localDeviceId = ''; sdkState = 'renombrando…'; updateLocalBtn();
  toast('Este mus ahora se llama «' + next + '» (tarda unos segundos en aparecer)');
  initSdk();
}
let keepAwakeState = false;
function syncKeepAwake(on){
  if (on === keepAwakeState) return;
  keepAwakeState = on;
  try { if (window.NativeBridge && NativeBridge.setKeepAwake) NativeBridge.setKeepAwake(on); } catch (e) {}
}
function initSdk(){
  if (sdkPlayer || !isLogged()) return;
  sdkState = 'cargando…';
  window.onSpotifyWebPlaybackSDKReady = function(){
    try {
      sdkPlayer = new Spotify.Player({
        name: localDeviceName(),
        getOAuthToken: function(cb){ spotifyToken(false).then(function(t){ cb(t || ''); }); },
        volume: 0.85
      });
    } catch (e) { return; }
    sdkPlayer.addListener('ready', function(d){
      sdkReady = true; sdkState = 'listo'; localDeviceId = d.device_id; updateLocalBtn();
      toast('Este equipo ya puede reproducir audio');
      pollSoon();
    });
    sdkPlayer.addListener('not_ready', function(d){ if (d.device_id === localDeviceId) { localDeviceId = ''; sdkState = 'desregistrado'; updateLocalBtn(); } });
    sdkPlayer.addListener('player_state_changed', function(st){
      if (!st || !localActive) return;
      syncKeepAwake(!st.paused);
      var t = st.track_window && st.track_window.current_track;
      if (!t) return;
      onState({ media: { title: t.name || '', artist: (t.artists || []).map(function(a){ return a.name; }).join(', '), album: t.album ? t.album.name : '', posMs: st.position || 0, durMs: t.duration_ms || 0, playing: !st.paused, id: t.id || '', coverUrl: (t.album && t.album.images && t.album.images[0] || {}).url || '' } });
    });
    sdkPlayer.addListener('initialization_error', function(e){ sdkState = 'error: ' + ((e && e.message) || 'inicialización'); console.log('sdk init', e); });
    sdkPlayer.addListener('authentication_error', function(e){ sdkState = 'error de token' + (e && e.message ? ': ' + String(e.message).slice(0, 60) : ''); console.log('sdk auth', e); });
    sdkPlayer.addListener('account_error', function(e){ sdkState = 'cuenta no Premium aquí'; console.log('sdk account', e); toast('Este equipo no puede reproducir (¿Premium activo?)', 4500, true); });
    sdkPlayer.addListener('playback_error', function(e){
      sdkState = 'error: ' + ((e && e.message) || 'reproducción'); console.log('sdk playback', e);
      if (M && M.title) {
        var fk = M.title + '|' + M.artist;
        if (window.__fbKey !== fk) {
          window.__fbKey = fk;
          var tr = { name: M.title, artists: M.artist ? M.artist.split(', ').map(function(n){ return { name: n }; }) : [], duration_ms: M.dur || 0, album: { images: M.coverUrl ? [{ url: M.coverUrl }] : [] } };
          toast('Este tema no suena en Spotify aquí; probando YouTube…', 3500);
          try { spotifyApi('/me/player/pause', { method: 'PUT' }).catch(function(){}); } catch (e) {}
          playYouTubeInstead(tr);
          return;
        }
      }
      toast('Error de reproducción en este equipo', 4500, true);
    });
    sdkPlayer.addListener('autoplay_failed', function(){
      var fk = M ? (M.title + '|' + M.artist) : '';
      if (window.__afKey === fk) return;
      window.__afKey = fk;
      console.log('sdk autoplay_failed');
      activateSdk();
      try { sdkPlayer.togglePlay(); } catch (e) {}
    });
    sdkPlayer.connect();
  };
  var s = document.createElement('script');
  s.src = 'https://sdk.scdn.co/spotify-player.js';
  s.async = true;
  document.head.appendChild(s);
  setTimeout(function(){
    if (isLogged() && !sdkReady) setHubStatus('Spotify conectado', 'Audio local no disponible en este WebView: se usará la app de Spotify de este equipo', 'Connect');
  }, 9000);
}
/* --- UI del hub / arranque --- */
function setHubStatus(t, s, meta){
  var st = $('hubStatus');
  setTxt($('hubStatusTitle'), t); setTxt($('hubStatusText'), s);
  if (meta != null) setTxt($('hubMeta'), meta);
  if (st) st.classList.toggle('live', isLogged());
}
function showLogin(show){
  var b = $('spLogin'); if (b) b.classList.toggle('show', !!show && !isLogged());
  var lg = isLogged();
  ['spDevices', 'spLibrary', 'spLogout'].forEach(function(id){ var el = $(id); if (el) el.classList.toggle('show', lg); });
  if (!lg) { var l = $('spLocal'); if (l) l.classList.remove('show'); }
}
function updateLocalBtn(){
  var b = $('spLocal'); if (!b) return;
  if (localDeviceId && !localActive) { b.textContent = 'Reproducir en esta pantalla'; b.classList.add('show'); }
  else if (!localActive && extDevice) { b.textContent = 'Reproducir en «' + extDevice.name + '»'; b.classList.add('show'); }
  else b.classList.remove('show');
}
function afterLogin(){
  showLogin(false);
  setHubStatus('Spotify conectado', 'Buscando reproducción…', 'Connect');
  initSdk();
  pollPlayer();
}
if (SPOTIFY_MODE) {
  setVars(['#1b2a4a', '#3a2440', '#402030', '#102838', '#24304a'], '#7c8cff', 0.2);
  setMesh('radial-gradient(60% 60% at 15% 20%, #1b2a4a, transparent 70%), radial-gradient(62% 62% at 86% 24%, #3a2440, transparent 72%), radial-gradient(60% 60% at 78% 86%, #402030, transparent 70%), radial-gradient(58% 58% at 16% 82%, #102838, transparent 70%), #050608');
} else hashPal('init');
$('spLogin').onclick = function(){ spotifyLogin(); };
$('spLocal').onclick = function(){ startSomewhere().then(function(ok){ if (!ok) noDeviceToast(); }); };

/* ===== Panel: biblioteca de playlists + selector de dispositivo de salida ===== */
let panelOpen = false, panelTab = 'lib', libStack = [{ type: 'home' }], fetchStatus = 200, homeOpen = false, currentDeviceName = '', bootHomeDone = false, curShuffle = false, curRepeat = 'off', currentVolume = -1, ownImeOpen = false, sdkState = 'sin iniciar', expectTrack = null, lastSkipAt = 0, fbCount = (function(){ try { return parseInt(localStorage.getItem('sp_fbcount') || '0', 10) || 0; } catch (e) { return 0; } })(), localMode = false, localSyncTimer = null, localShuffle = (function(){ try { return localStorage.getItem('sp_dlshuffle') === '1'; } catch (e) { return false; } })(), qualityPref = (function(){ try { return localStorage.getItem('sp_quality') || 'auto'; } catch (e) { return 'auto'; } })(), localNativeOn = false, nativePaused = false, nativePos = 0, fbIds = (function(){ try { return JSON.parse(localStorage.getItem('sp_fb_ids') || '[]'); } catch (e) { return []; } })();
function qualityLabel(full){
  if (qualityPref === 'auto') return full ? (LITE ? 'Automático (ligero)' : 'Automático (rico)') : 'Auto';
  return { low: 'Bajo', medium: 'Medio', high: 'Alto', max: 'Máximo' }[qualityPref] || 'Auto';
}
function applyQuality(q){
  var root = document.documentElement;
  root.classList.remove('lite', 'rich', 'max');
  var eff = q;
  if (q === 'auto') eff = LITE ? 'low' : 'high';
  if (eff === 'low') root.classList.add('lite');
  else if (eff === 'high') root.classList.add('rich');
  else if (eff === 'max') { root.classList.add('rich'); root.classList.add('max'); }
  var b1 = $('spQuality'); if (b1) b1.textContent = 'Gráficos: ' + qualityLabel(true);
  var b2 = $('homeQuality'); if (b2) b2.textContent = 'Gráficos: ' + qualityLabel(false);
}
function cycleQuality(){
  var order = ['auto', 'low', 'medium', 'high', 'max'];
  var i = order.indexOf(qualityPref); if (i < 0) i = 0;
  qualityPref = order[(i + 1) % order.length];
  try { localStorage.setItem('sp_quality', qualityPref); } catch (e) {}
  applyQuality(qualityPref);
  toast('Calidad gráfica: ' + qualityLabel(true), 2500);
}
function syncTabs(){
  $('tabLib').classList.toggle('on', panelTab === 'lib');
  $('tabQueue').classList.toggle('on', panelTab === 'queue');
  $('tabDev').classList.toggle('on', panelTab === 'dev');
}
function setPanelOpen(open){
  panelOpen = open;
  $('panel').classList.toggle('open', open);
  $('panel').setAttribute('aria-hidden', open ? 'false' : 'true');
  syncNativeOverlay();
}
function restorePanelFocus(){ if (hub) setFocus($('spLibrary')); else setFocus($('lib')); }
window.__closePanel = function(){
  if (!panelOpen) return;
  if (panelTab === 'lib' && libStack.length > 1) { libStack.pop(); renderLibView(libStack[libStack.length - 1]); }
  else { setPanelOpen(false); restorePanelFocus(); }
};
function setPanelTitle(t){ setTxt($('panelTitle'), t); }
function setPanelNote(t){ setTxt($('panelNote'), t || ''); }
function focusFirstRow(){ var r = $('panelBody').querySelector('.row'); if (r) { setFocus(r); r.scrollIntoView({ block: 'nearest' }); } }
function panelRow(opts){
  var b = document.createElement('button'); b.className = 'row'; b.setAttribute('data-nav', 'row');
  b.style.setProperty('--i', document.querySelectorAll('#panel .row').length);
  if (opts.num != null) { var n = document.createElement('span'); n.className = 'rnum'; n.textContent = opts.num; b.appendChild(n); }
  if (opts.img) { var im = document.createElement('img'); im.alt = ''; im.decoding = 'async'; im.loading = 'lazy'; im.fetchPriority = 'low'; im.src = opts.img; b.appendChild(im); }
  var mid = document.createElement('span'); mid.style.minWidth = '0'; mid.style.flex = '1';
  var nm = document.createElement('div'); nm.className = 'rname'; nm.textContent = opts.name || ''; mid.appendChild(nm);
  if (opts.sub) { var sb = document.createElement('div'); sb.className = 'rsub'; sb.textContent = opts.sub; mid.appendChild(sb); }
  b.appendChild(mid);
  if (opts.badge) { var bd = document.createElement('span'); bd.className = 'badge'; bd.textContent = opts.badge; b.appendChild(bd); }
  if (opts.dur != null) { var du = document.createElement('span'); du.className = 'rdur'; du.textContent = fmt(opts.dur); b.appendChild(du); }
  if (opts.onclick) b.addEventListener('click', opts.onclick);
  return b;
}
async function fetchPaged(pathBase, maxPages){
  var ep = pathBase;
  async function page(off){
    var sep = ep.indexOf('?') >= 0 ? '&' : '?';
    try { return await spotifyApi(ep + sep + 'limit=10&offset=' + off); }
    catch (e) { return { status: 0, json: null }; }
  }
  var first = await page(0);
  fetchStatus = first.status;
  if (first.status === 404 && ep.indexOf('/items') >= 0) { ep = ep.replace('/items', '/tracks'); first = await page(0); fetchStatus = first.status; }
  if (first.status !== 200 || !first.json) return [];
  var out = (first.json.items || []).slice();
  var total = first.json.total || out.length;
  var extraPages = Math.min(maxPages - 1, Math.max(0, Math.ceil(total / 10) - 1));
  if (extraPages > 0) {
    var reqs = [];
    for (var p = 1; p <= extraPages; p++) reqs.push(page(p * 10));
    var rest = await Promise.all(reqs);
    rest.forEach(function(r){ fetchStatus = r.status; if (r.status === 200 && r.json) out = out.concat(r.json.items || []); });
  }
  return out;
}
function playBody(body){
  function tryPlay(devId){
    if (devId && devId === localDeviceId) activateSdk();
    var q = devId ? '?device_id=' + encodeURIComponent(devId) : '';
    function go(){ return spotifyApi('/me/player/play' + q, { method: 'PUT', json: body }); }
    return go().then(function(r){
      if (devId && (r.status === 404 || r.status === 403)) return new Promise(function(res){ setTimeout(function(){ go().then(res); }, 900); });
      return r;
    });
  }
  var chain;
  if (localActive && localDeviceId) chain = tryPlay(localDeviceId);
  else chain = tryPlay(null).then(function(r){
    if (r.status === 200 || r.status === 204) return r;
    if (localDeviceId) return tryPlay(localDeviceId);
    return findExternalDevice().then(function(d){ extDevice = d; updateLocalBtn(); return d ? tryPlay(d.id) : r; });
  });
  return chain.then(function(r){
    if (r && r.status >= 200 && r.status < 300) { stopLocalAudio(); toast('Reproduciendo'); setPanelOpen(false); restorePanelFocus(); pollSoon(); return true; }
    toast('No se pudo reproducir' + (r ? ' (' + r.status + ')' : ''), 4000, true);
    return false;
  }).catch(function(){ return false; });
}
function playContext(uri, offsetUri){ var b = { context_uri: uri }; if (offsetUri) b.offset = { uri: offsetUri }; return playBody(b); }
function playUris(uris){ return playBody({ uris: uris }); }
function unwrapTrack(it){
  var t = it && it.item ? it.item : (it && it.track ? it.track : it);
  if (t && !t.uri && it && it.track) t = it.track;
  return t;
}
function renderLibView(view){
  if (view.type === 'playlist') renderPlaylist(view.pl);
  else if (view.type === 'recent') renderRecent();
  else if (view.type === 'liked') renderLiked();
  else if (view.type === 'search') doSearch(view.q);
  else if (view.type === 'downloads') renderDownloads();
  else renderLibHome(true);
}
async function renderLibHome(keepStack){
  panelTab = 'lib'; syncTabs();
  if (!keepStack) libStack = [{ type: 'home' }];
  setPanelTitle('Mis playlists'); setPanelNote('Cargando…');
  var body = $('panelBody'); body.textContent = '';
  body.appendChild(panelRow({ name: 'Me gusta', sub: 'Tus canciones guardadas', onclick: function(){ playContext('spotify:collection:your-library'); } }));
  body.appendChild(panelRow({ name: 'Reproducido recientemente', sub: 'Tus últimas canciones', onclick: function(){ libStack.push({ type: 'recent' }); renderRecent(); } }));
  refreshDownloads();
  body.appendChild(panelRow({ name: 'Descargado en este equipo', sub: downloadsCache.length ? downloadsCache.length + ' canciones · Música/mus' : 'Audio de YouTube guardado en el equipo', onclick: function(){ libStack.push({ type: 'downloads' }); renderDownloads(); } }));
  focusFirstRow();
  var pls = await fetchPaged('/me/playlists', 5);
  if (fetchStatus === 403) { setPanelNote('Faltan permisos de playlists: pulsa «Desconectar Spotify» en el inicio y vuelve a conectarte.'); return; }
  if (fetchStatus !== 200 && !pls.length) { setPanelNote('No se pudieron cargar las playlists (' + fetchStatus + ').'); return; }
  setPanelNote('');
  pls.forEach(function(pl){
    if (!pl || !pl.id) return;
    body.appendChild(panelRow({ name: pl.name, sub: (pl.tracks && pl.tracks.total != null ? pl.tracks.total + ' canciones' : 'Playlist'), img: pickImg(pl.images, 300), onclick: function(){ libStack.push({ type: 'playlist', pl: pl }); renderPlaylist(pl); } }));
  });
  if (!pls.length) setPanelNote('No tienes playlists todavía.');
}
async function renderPlaylist(pl){
  panelTab = 'lib'; syncTabs();
  setPanelTitle(pl.name); setPanelNote('Cargando canciones…');
  var body = $('panelBody'); body.textContent = '';
  body.appendChild(panelRow({ name: 'Reproducir todo', sub: 'Desde el principio', img: pickImg(pl.images, 300), onclick: function(){ playContext(pl.uri); } }));
  var items = await fetchPaged('/playlists/' + pl.id + '/items', 5);
  setPanelNote(fetchStatus === 200 ? '' : 'No se pudieron cargar las canciones (' + fetchStatus + ').');
  var n = 0;
  items.forEach(function(it){
    /* Formato nuevo: items[].item (track plano); antiguo: items[].track */
    var t = unwrapTrack(it);
    if (!t || !t.id || t.type === 'episode') return;
    n++;
    body.appendChild(panelRow({ num: n, name: t.name, sub: (t.artists || []).map(function(a){ return a.name; }).join(', '), img: pickImg(t.album && t.album.images, 300), badge: t.is_playable === false ? 'YT' : '', dur: t.duration_ms || 0, onclick: (function(tr, plu){ return function(){ playTrackSmart(tr, plu); }; })(t, pl.uri) }));
  });
  var dlTracks = [];
  items.forEach(function(it){ var t = unwrapTrack(it); if (t && t.id) dlTracks.push(t); });
  if (dlTracks.length) body.appendChild(panelRow({ name: 'Descargar letras (offline)', sub: 'Guarda letras y carátulas de esta lista en este equipo', onclick: function(){ downloadLyricsFor(dlTracks); } }));
  if (dlTracks.length) body.appendChild(panelRow({ name: 'Descargar todo (audio + letras)', sub: 'Audio de YouTube + letra y carátula, todo en este equipo', onclick: function(){ downloadAudioFor(dlTracks); } }));
  focusFirstRow();
}
async function renderRecent(){
  panelTab = 'lib'; syncTabs();
  setPanelTitle('Reproducido recientemente'); setPanelNote('Cargando…');
  var body = $('panelBody'); body.textContent = '';
  var r = await spotifyApi('/me/player/recently-played?limit=10');
  fetchStatus = r.status;
  if (r.status !== 200) { setPanelNote('No se pudo cargar el historial (' + r.status + ').'); return; }
  setPanelNote('');
  var seen = {};
  ((r.json && r.json.items) || []).forEach(function(it, idx){
    var t = unwrapTrack(it); if (!t || !t.id || seen[t.id]) return; seen[t.id] = 1;
    body.appendChild(panelRow({ num: idx + 1, name: t.name, sub: (t.artists || []).map(function(a){ return a.name; }).join(', '), img: pickImg(t.album && t.album.images, 300), dur: t.duration_ms || 0, onclick: (function(tr){ return function(){ playTrackSmart(tr, null); }; })(t) }));
  });
  focusFirstRow();
}
function updateVolUI(pct){
  var f = $('volFill'), t = $('volPct');
  if (f) f.style.transform = 'scaleX(' + Math.max(0, Math.min(1, pct / 100)) + ')';
  if (t) t.textContent = pct >= 0 ? pct + '%' : '—';
}
function setVolume(pct){
  pct = Math.max(0, Math.min(100, Math.round(pct)));
  currentVolume = pct; updateVolUI(pct);
  spotifyApi('/me/player/volume?volume_percent=' + pct + devParam('&'), { method: 'PUT' }).then(function(r){
    if (r.status >= 300) {
      toast('Este dispositivo no acepta volumen por API (' + r.status + ')', 3500, true);
      spotifyApi('/me/player').then(function(r2){ if (r2.json && r2.json.device && r2.json.device.volume_percent != null) { currentVolume = r2.json.device.volume_percent; updateVolUI(currentVolume); } });
    }
  }).catch(function(){});
}
function playQueueItem(uri){
  return spotifyApi('/me/player/next?uri=' + encodeURIComponent(uri), { method: 'POST' }).then(function(r){
    if (r.status >= 200 && r.status < 300) { toast('Reproduciendo'); pollSoon(); return true; }
    toast('No se pudo saltar a esa canción (' + r.status + ')', 3500, true);
    return false;
  }).catch(function(){ return false; });
}
async function renderQueue(){
  panelTab = 'queue'; syncTabs();
  setPanelTitle('Cola de reproducción'); setPanelNote('Cargando…');
  var body = $('panelBody'); body.textContent = '';
  var r = await spotifyApi('/me/player/queue');
  fetchStatus = r.status;
  if (r.status !== 200 || !r.json) { setPanelNote('No se pudo cargar la cola (' + r.status + '). Reproduce algo primero.'); return; }
  setPanelNote('');
  var n = 0;
  var cp = unwrapTrack(r.json.currently_playing || {});
  if (cp && cp.id) body.appendChild(panelRow({ num: '▶', name: cp.name, sub: (cp.artists || []).map(function(a){ return a.name; }).join(', '), img: cp.album && cp.album.images && cp.album.images[0] ? cp.album.images[0].url : '', dur: cp.duration_ms || 0, badge: 'SONANDO' }));
  (r.json.queue || []).forEach(function(it){
    var t = unwrapTrack(it);
    if (!t || !t.id) return;
    n++;
    body.appendChild(panelRow({ num: n, name: t.name, sub: (t.artists || []).map(function(a){ return a.name; }).join(', '), img: pickImg(t.album && t.album.images, 300), dur: t.duration_ms || 0, onclick: (function(tr){ return function(){ playQueueItem(tr).then(function(ok){ if (ok) setTimeout(renderQueue, 1200); }); }; })(t.uri) }));
  });
  if (!n && !cp) setPanelNote('La cola está vacía. Reproduce una playlist y aparecerá aquí.');
  focusFirstRow();
}
async function doSearch(q){
  q = String(q || '').trim();
  if (!q) return;
  panelTab = 'lib'; syncTabs();
  libStack = [{ type: 'home' }, { type: 'search', q: q }];
  setPanelOpen(true);
  setPanelTitle('Buscar: ' + q); setPanelNote('Buscando…');
  var body = $('panelBody'); body.textContent = '';
  var r = await spotifyApi('/search?q=' + encodeURIComponent(q) + '&type=track,playlist&limit=10');
  fetchStatus = r.status;
  if (r.status !== 200 || !r.json) { setPanelNote('No se pudo buscar (' + r.status + ').'); return; }
  setPanelNote('');
  var tracks = (r.json.tracks && r.json.tracks.items) || [];
  var pls = (r.json.playlists && r.json.playlists.items) || [];
  if (tracks.length) {
    var h1 = document.createElement('div'); h1.className = 'sheet-title'; h1.style.fontSize = 'calc(17px * var(--u))'; h1.textContent = 'Canciones'; body.appendChild(h1);
    tracks.forEach(function(t, i){
      if (!t || !t.id) return;
      body.appendChild(panelRow({ num: i + 1, name: t.name, sub: (t.artists || []).map(function(a){ return a.name; }).join(', '), img: pickImg(t.album && t.album.images, 300), dur: t.duration_ms || 0, onclick: (function(tr){ return function(){ playTrackSmart(tr, null); }; })(t) }));
    });
  }
  if (pls.length) {
    var h2 = document.createElement('div'); h2.className = 'sheet-title'; h2.style.fontSize = 'calc(17px * var(--u))'; h2.textContent = 'Playlists'; body.appendChild(h2);
    pls.forEach(function(pl){
      if (!pl || !pl.id) return;
      body.appendChild(panelRow({ name: pl.name, sub: (pl.tracks && pl.tracks.total != null ? pl.tracks.total + ' canciones' : 'Playlist'), img: pickImg(pl.images, 300), onclick: function(){ libStack.push({ type: 'playlist', pl: pl }); renderPlaylist(pl); } }));
    });
  }
  if (!tracks.length && !pls.length) setPanelNote('Sin resultados para «' + q + '».');
  focusFirstRow();
}
async function fetchOneLrc(title, artist, album, durSec){
  var t = clean(title), a = clean(artist);
  var q = new URLSearchParams({ track_name: t, artist_name: a });
  if (album) q.set('album_name', album);
  if (durSec) q.set('duration', durSec);
  var B = 'https://lrclib.net/api/';
  var jobs = [timed(B + 'get-cached?' + q, 5000), timed(B + 'get?' + q, 6500), timed(B + 'search?q=' + encodeURIComponent(t + ' ' + a), 6500)];
  var res = await Promise.all(jobs.map(function(p){ return p.catch(function(){ return null; }); }));
  function pick(j){
    if (!j) return null;
    if (!Array.isArray(j)) return j.syncedLyrics ? { s: j.syncedLyrics } : null;
    var c = j.filter(function(x){ return x.syncedLyrics && (!durSec || !x.duration || Math.abs(x.duration - durSec) <= 6); });
    c.sort(function(x, y){ return Math.abs((x.duration || durSec) - durSec) - Math.abs((y.duration || durSec) - durSec); });
    return c.length ? { s: c[0].syncedLyrics } : null;
  }
  for (var i = 0; i < res.length; i++) { var pk = pick(res[i]); if (pk) return pk; }
  for (var j = 0; j < res.length; j++) {
    var jj = res[j], pl = Array.isArray(jj) ? jj.find(function(x){ return x.plainLyrics; }) : (jj && jj.plainLyrics ? jj : null);
    if (pl) return { s: pl.plainLyrics, plain: 1 };
  }
  return null;
}
async function ensureLyricsCached(t){
  var artist = (t.artists || []).map(function(a){ return a.name; }).join(', ');
  var k = t.name + '|' + artist, has = false;
  try { has = !!localStorage.getItem('lrc:' + k); } catch (e) {}
  if (has) return 'had';
  var r = await fetchOneLrc(t.name, artist, t.album && t.album.name, Math.round((t.duration_ms || 0) / 1000));
  if (!r) return 'none';
  try { localStorage.setItem('lrc:' + k, JSON.stringify(r)); } catch (e) {}
  return 'new';
}
async function downloadLyricsFor(tracks){
  var total = tracks.length, done = 0, ok = 0;
  for (var i = 0; i < tracks.length; i++) {
    var t = tracks[i];
    if (!t || !t.name) continue;
    if (await ensureLyricsCached(t) === 'new') ok++;
    if (t.album && t.album.images && t.album.images[0]) { var im = new Image(); im.src = t.album.images[0].url; }
    done++;
    if (done % 5 === 0 || done === total) toast('Guardando letras ' + done + '/' + total, 1500);
    await new Promise(function(res){ setTimeout(res, 120); });
  }
  toast('Listo: ' + ok + ' letras nuevas guardadas (de ' + total + ')', 4000);
}
/* --- Descarga de audio desde YouTube (experimental, vía puente nativo Innertube) --- */
let downloadsCache = [], localAudio = null, localFile = '';
function refreshDownloads(){
  try { downloadsCache = JSON.parse(NativeBridge.listDownloads() || '[]'); } catch (e) { downloadsCache = []; }
  return downloadsCache;
}
function sanitizeFileBase(s){
  var out = String(s || 'cancion').replace(/[/\\:*?"<>|]/g, '-').replace(/\s+/g, ' ').trim();
  return out ? out.slice(0, 110) : 'cancion';
}
async function resolveVideoId(track){
  var artist = (track.artists || []).map(function(a){ return a.name; }).join(' ');
  var q = encodeURIComponent((track.name || '') + ' ' + artist);
  var durS = Math.round((track.duration_ms || 0) / 1000);
  var insts = [];
  try { var mine = localStorage.getItem('sp_piped'); if (mine) insts.push(mine); } catch (e) {}
  insts.push('https://api.piped.private.coffee', 'https://pipedapi.kavin.rocks');
  var firstFound = null;
  for (var i = 0; i < insts.length; i++) {
    try {
      var r = await timed(insts[i] + '/search?q=' + q + '&filter=music_songs', 8000);
      var items = (r && r.items) || [], best = null, bestDiff = 1e9;
      items.forEach(function(it){
        var vid = String(it.url || '').split('v=')[1];
        if (!vid) return;
        if (!firstFound) firstFound = vid;
        var diff = durS ? Math.abs((it.duration || 0) - durS) : 0;
        if (diff < bestDiff) { bestDiff = diff; best = vid; }
      });
      if (best && (!durS || bestDiff <= 15)) return best;
    } catch (e) {}
  }
  return firstFound;
}
function storeDlMeta(fname, t, coverOverride){
  try { localStorage.setItem('dlmeta:' + fname, JSON.stringify({ cover: coverOverride || (pickImg(t.album && t.album.images, 300)), dur: t.duration_ms || 0, spid: t.id || '' })); } catch (e) {}
}
async function saveCoverForTrack(t, base){
  var url = pickImg(t.album && t.album.images, 300);
  if (!url || !(window.NativeBridge && NativeBridge.saveFile)) return '';
  try {
    var resp = await fetch(url);
    if (!resp.ok) return '';
    var blob = await resp.blob();
    var dataUrl = await new Promise(function(res){ var fr = new FileReader(); fr.onload = function(){ res(fr.result); }; fr.onerror = function(){ res(''); }; fr.readAsDataURL(blob); });
    var b64 = String(dataUrl).split(',')[1] || '';
    if (!b64) return '';
    var fname = base + '.jpg';
    return NativeBridge.saveFile(fname, b64) ? fname : '';
  } catch (e) { return ''; }
}
async function downloadAudioFor(tracks){
  if (!(window.NativeBridge && NativeBridge.ytDownload)) { toast('La descarga de audio solo está en la APK', 4000, true); return; }
  refreshDownloads();
  var known = {};
  downloadsCache.forEach(function(f){ known[f.name.replace(/\.[^.]+$/, '')] = f.name; });
  var ok = 0, fail = 0, done = 0, firstFail = '', lyricsOk = 0;
  for (var i = 0; i < tracks.length; i++) {
    var t = tracks[i];
    if (!t || !t.name) continue;
    var artist = (t.artists || []).map(function(a){ return a.name; }).join(', ');
    var base = sanitizeFileBase(artist + ' - ' + t.name);
    if (await ensureLyricsCached(t) === 'new') lyricsOk++;
    if (t.album && t.album.images && t.album.images[0]) { var im2 = new Image(); im2.src = t.album.images[0].url; }
    if (known[base]) { var cf0 = await saveCoverForTrack(t, base); storeDlMeta(known[base], t, cf0 ? ORIGIN + '/local/' + encodeURIComponent(cf0) : ''); done++; continue; }
    setPanelNote('Buscando en YouTube ' + (i + 1) + '/' + tracks.length + ': ' + t.name);
    var vid = await resolveVideoId(t);
    if (!vid) { fail++; done++; continue; }
    var id = NativeBridge.ytDownload(vid, base);
    var deadline = Date.now() + 240000, st = '';
    while (Date.now() < deadline) {
      await new Promise(function(res){ setTimeout(res, 800); });
      try { st = NativeBridge.downloadStatus(id); } catch (e) { st = 'error:puente'; }
      if (st.indexOf('done:') === 0 || st.indexOf('error:') === 0) break;
    }
    if (st.indexOf('done:') === 0) { ok++; known[st.slice(5).replace(/\.[^.]+$/, '')] = st.slice(5); var cf1 = await saveCoverForTrack(t, base); storeDlMeta(st.slice(5), t, cf1 ? ORIGIN + '/local/' + encodeURIComponent(cf1) : ''); }
    else { fail++; if (!firstFail) firstFail = st.replace(/^error:/, ''); console.log('ytDownload fail', t.name, st); }
    done++;
    setPanelNote('Descargando audio ' + done + '/' + tracks.length + ' · ' + ok + ' listo' + (fail ? ' · ' + fail + ' sin resolver' : ''));
    await new Promise(function(res){ setTimeout(res, 150); });
  }
  refreshDownloads();
  if (panelOpen) setPanelNote(fail > 0 && ok === 0 ? 'Error: ' + firstFail.slice(0, 160) : '');
  toast(ok === 0 && fail > 0 ? 'Sin descargar: ' + firstFail.slice(0, 130) : 'Descargado todo: ' + ok + ' audios nuevos' + (lyricsOk ? ', ' + lyricsOk + ' letras nuevas' : '') + (fail ? ', ' + fail + ' sin resolver' : '') + ' (de ' + tracks.length + ')', 5000, fail > 0 && ok === 0);
}
function refreshLocalBadges(){
  document.querySelectorAll('#panel .row[data-file]').forEach(function(r){
    var bd = r.querySelector('.badge'), fn = r.getAttribute('data-file');
    var isCur = fn === localFile && localAudio && !localAudio.paused;
    if (isCur) {
      if (!bd) { bd = document.createElement('span'); bd.className = 'badge'; r.appendChild(bd); }
      bd.textContent = '▶';
    } else if (bd && bd.textContent === '▶') { bd.remove(); }
  });
}
function ensureLocalAudio(){
  if (!localAudio) {
    localAudio = document.createElement('audio'); localAudio.style.display = 'none'; document.body.appendChild(localAudio);
    localAudio.addEventListener('ended', function(){ if (M) { resync(Math.round((localAudio.currentTime || 0) * 1000), false); setPlay(); syncPaused(); } syncKeepAwake(false); refreshLocalBadges(); });
  }
  return localAudio;
}
function startLocalSync(){
  stopLocalSync();
  localSyncTimer = setInterval(function(){
    if (localNativeOn) {
      var s = '';
      try { s = NativeBridge.localState(); } catch (e) {}
      var p = String(s || '').split('|');
      if (p.length >= 3 && p[0] !== 'none') {
        var pl = p[0] === 'true';
        nativePaused = !pl;
        nativePos = parseInt(p[1], 10) || 0;
        var dur = parseInt(p[2], 10) || 0;
        if (dur > 0) M && (M.dur = dur);
        resync(nativePos, pl);
        syncKeepAwake(pl);
      }
      return;
    }
    if (!localAudio) return;
    if (localAudio.duration && isFinite(localAudio.duration)) M && (M.dur = Math.round(localAudio.duration * 1000));
    resync(Math.round((localAudio.currentTime || 0) * 1000), !localAudio.paused);
    syncKeepAwake(!localAudio.paused);
  }, 500);
}
function stopLocalSync(){ if (localSyncTimer) { clearInterval(localSyncTimer); localSyncTimer = null; } }
async function enterLocalMode(fname){
  var meta = null;
  try { meta = JSON.parse(localStorage.getItem('dlmeta:' + fname) || 'null'); } catch (e) {}
  var disp = fname.replace(/\.[^.]+$/, ''), parts = disp.split(' - '), art = parts.length > 1 ? parts[0] : '', ttl = parts.length > 1 ? parts.slice(1).join(' - ') : disp;
  var t = { name: ttl, artists: art ? [{ name: art }] : [], duration_ms: (meta && meta.dur) || 0, album: { images: meta && meta.cover ? [{ url: meta.cover }] : [] }, id: (meta && meta.spid) || '' };
  await ensureLyricsCached(t);
  setPanelOpen(false);
  if (homeOpen) closeHome();
  onState({ media: { title: ttl, artist: art, album: '', posMs: 0, durMs: t.duration_ms || 0, playing: true, id: t.id || '', coverUrl: meta && meta.cover ? meta.cover : '' } });
  startLocalSync();
}
function stopLocalAudio(){
  if (localAudio) { try { localAudio.pause(); } catch (e) {} }
  try { if (window.NativeBridge && NativeBridge.stopLocalNative) NativeBridge.stopLocalNative(); } catch (e) {}
  localFile = '';
  localNativeOn = false;
  localMode = false;
  stopLocalSync();
  refreshLocalBadges();
}
async function pauseSpotifyFirst(){
  try {
    await Promise.race([
      spotifyApi('/me/player/pause' + devParam('?'), { method: 'PUT' }).catch(function(){}),
      new Promise(function(r){ setTimeout(r, 700); })
    ]);
  } catch (e) {}
}
function playLocalFile(fname){
  if (window.NativeBridge && NativeBridge.playLocalFileNative) {
    if (localFile === fname && localNativeOn && !nativePaused) { NativeBridge.pauseLocalNative(); nativePaused = true; setPanelNote('Pausa: ' + fname); refreshLocalBadges(); return; }
    if (localFile === fname && localNativeOn && nativePaused) { NativeBridge.resumeLocalNative(); nativePaused = false; refreshLocalBadges(); return; }
    localFile = fname;
    localMode = true;
    localNativeOn = true;
    nativePaused = false;
    enterLocalMode(fname);
    (async function(){ await pauseSpotifyFirst(); NativeBridge.playLocalFileNative(fname); })();
    setPanelNote('Sonando en este equipo: ' + fname);
    return;
  }
  var a = ensureLocalAudio();
  if (localFile === fname && !a.paused) { a.pause(); setPanelNote('Pausa: ' + fname); refreshLocalBadges(); return; }
  a.src = ORIGIN + '/local/' + encodeURIComponent(fname);
  localFile = fname;
  localMode = true;
  enterLocalMode(fname);
  (async function(){ await pauseSpotifyFirst(); a.play().then(function(){ refreshLocalBadges(); setPanelNote('Sonando en este equipo: ' + fname); }).catch(function(){ toast('No se pudo reproducir el archivo', 3500, true); }); })();
}
function fmtSize(b){
  if (b < 1024) return b + ' B';
  if (b < 1048576) return Math.round(b / 1024) + ' KB';
  return (b / 1048576).toFixed(1) + ' MB';
}
async function renderDownloads(){
  panelTab = 'lib'; syncTabs();
  setPanelTitle('Descargado en este equipo'); setPanelNote('');
  var body = $('panelBody'); body.textContent = '';
  refreshDownloads();
  if (!downloadsCache.length) { setPanelNote('Nada descargado todavía. En una playlist pulsa «Descargar audio (YouTube)».'); return; }
  body.appendChild(panelRow({ name: 'Aleatorio', sub: localShuffle ? 'Activado' : 'Desactivado', badge: localShuffle ? 'ON' : '', onclick: function(){ localShuffle = !localShuffle; try { localStorage.setItem('sp_dlshuffle', localShuffle ? '1' : '0'); } catch (e) {} renderDownloads(); } }));
  downloadsCache.forEach(function(f){
    var wrap = document.createElement('div'); wrap.className = 'dlwrap';
    var disp = f.name.replace(/\.[^.]+$/, '');
    var parts = disp.split(' - '), art = parts.length > 1 ? parts[0] : '', ttl = parts.length > 1 ? parts.slice(1).join(' - ') : disp;
    var hasLrc = false;
    try { hasLrc = !!localStorage.getItem('lrc:' + ttl + '|' + art); } catch (e) {}
    var meta = null;
    try { meta = JSON.parse(localStorage.getItem('dlmeta:' + f.name) || 'null'); } catch (e) {}
    var row = panelRow({ name: ttl, sub: (art ? art + ' · ' : '') + fmtSize(f.size) + (meta && meta.dur ? ' · ' + fmt(meta.dur) : '') + (hasLrc ? ' · letra guardada' : ''), img: meta && meta.cover ? meta.cover : '', badge: f.name === localFile ? '▶' : (hasLrc ? '♪' : ''), onclick: (function(fn){ return function(){ playLocalFile(fn); }; })(f.name) });
    row.setAttribute('data-file', f.name);
    row.style.flex = '1'; row.style.width = 'auto';
    var del = document.createElement('button');
    del.className = 'rowdel'; del.setAttribute('data-nav', 'del'); del.setAttribute('aria-label', 'Borrar descarga'); del.textContent = '✕';
    del.addEventListener('click', function(ev){
      ev.stopPropagation();
      try { NativeBridge.deleteDownload(f.name); } catch (e) {}
      if (localFile === f.name) stopLocalAudio();
      refreshDownloads(); renderDownloads();
    });
    wrap.appendChild(row); wrap.appendChild(del); body.appendChild(wrap);
  });
  focusFirstRow();
}
/* Aleatorio inteligente (descargadas): bolsa sin repeticiones hasta agotar la lista */
function pickNextLocalIndex(li){
  var n = downloadsCache.length;
  if (n <= 1) return li;
  if (!window.__dlBag || !window.__dlBag.length) {
    window.__dlBag = [];
    for (var i = 0; i < n; i++) if (i !== li) window.__dlBag.push(i);
  }
  window.__dlBag = window.__dlBag.filter(function(i){ return i !== li && i < n; });
  if (!window.__dlBag.length) {
    for (var j = 0; j < n; j++) if (j !== li) window.__dlBag.push(j);
  }
  var bi = Math.floor(Math.random() * window.__dlBag.length);
  return window.__dlBag.splice(bi, 1)[0];
}
function playTrackSmart(t, contextUri){
  if (t && t.is_playable === false) { playYouTubeInstead(t); return; }
  if (t && t.id && fbIds.indexOf(t.id) >= 0) { playYouTubeInstead(t); return; }
  expectTrack = { uri: t.uri, at: Date.now(), prevUri: (M && M.id) ? 'spotify:track:' + M.id : '', track: t };
  if (contextUri) playContext(contextUri, t.uri);
  else playUris([t.uri]);
}
async function playYouTubeInstead(track){
  if (!(window.NativeBridge && NativeBridge.ytDownload)) { toast('Este tema no está en Spotify aquí y la descarga solo está en la APK', 4000, true); return; }
  if (window.__ytBusy) return;
  window.__ytBusy = true;
  try {
    fbCount++; try { localStorage.setItem('sp_fbcount', String(fbCount)); } catch (e) {}
  if (track && track.id && fbIds.indexOf(track.id) < 0) { fbIds.push(track.id); if (fbIds.length > 200) fbIds = fbIds.slice(-200); try { localStorage.setItem('sp_fb_ids', JSON.stringify(fbIds)); } catch (e) {} }
    toast('Spotify no puede con este tema; resolviendo en YouTube…', 3000);
    var vid = await resolveVideoId(track);
    if (!vid) { toast('Tampoco se encontró en YouTube', 3500, true); return; }
    refreshDownloads();
    var artist = (track.artists || []).map(function(a){ return a.name; }).join(', ');
    var base = sanitizeFileBase(artist + ' - ' + track.name);
    var existing = downloadsCache.find(function(f){ return f.name.replace(/\.[^.]+$/, '') === base; });
    if (existing) { playLocalFile(existing.name); toast('Sonando copia local (YouTube)'); return; }
    var id = NativeBridge.ytDownload(vid, base);
    var deadline = Date.now() + 240000, st = '';
    while (Date.now() < deadline) {
      await new Promise(function(r){ setTimeout(r, 800); });
      try { st = NativeBridge.downloadStatus(id); } catch (e) { st = 'error:puente'; }
      if (st.indexOf('done:') === 0 || st.indexOf('error:') === 0) break;
    }
    if (st.indexOf('done:') === 0) { refreshDownloads(); playLocalFile(st.slice(5)); toast('Sonando copia local (YouTube)'); }
    else toast('YouTube tampoco pudo: ' + st.replace(/^error:/, '').slice(0, 110), 4500, true);
  } finally {
    window.__ytBusy = false;
  }
}
/* Notificación multimedia del sistema (carátula + controles en bloqueo) */
window.__localNativeReady = function(durMs){ if (M && durMs > 0) M.dur = durMs; };
window.__localNativeEnded = function(){ if (M) { resync(Math.round(nativePos || 0), false); setPlay(); syncPaused(); } syncKeepAwake(false); refreshLocalBadges(); };
window.__localNativeError = function(msg){ toast('No se pudo reproducir el archivo (' + msg + ')', 4000, true); syncKeepAwake(false); };
let lastMediaKey = '', mediaEpoch = 0;
function pushMedia(){
  try {
    if (!window.NativeBridge || !NativeBridge.setMediaInfo) return;
    var has = !!(M && M.title);
    var key = has ? (M.title + '|' + M.artist + '|' + (M.coverUrl || '') + '|' + (M.playing ? '1' : '0') + '|' + mediaEpoch) : '';
    if (key === lastMediaKey) return;
    lastMediaKey = key;
    if (!has) { NativeBridge.clearMedia(); return; }
    var edge = '';
    try { edge = getComputedStyle(document.documentElement).getPropertyValue('--edge').trim(); } catch (e) {}
    NativeBridge.setMediaInfo(M.title, M.artist || '', M.coverUrl || '', Math.round(M.dur || 0), M.playing ? 1 : 0, Math.round(now()), edge);
  } catch (e) {}
}
window.__mediaCommand = function(cmd){
  if (cmd === 'play') { if (M && !M.playing) $('play').click(); }
  else if (cmd === 'pause') { if (M && M.playing) $('play').click(); }
  else if (cmd === 'next') $('next').click();
  else if (cmd === 'prev') $('prev').click();
  else if (cmd.indexOf('seek:') === 0) seekTo(parseInt(cmd.slice(5), 10) || 0);
};
async function emeTest(){
  if (!navigator.requestMediaKeySystemAccess) return { ok: false, why: 'sin API EME' };
  var tries = [
    ['SW_SECURE_DECODE', { initDataTypes: ['cenc'], audioCapabilities: [{ contentType: 'audio/mp4;codecs="mp4a.40.2"', robustness: 'SW_SECURE_DECODE' }] }],
    ['SW_SECURE_CRYPTO', { initDataTypes: ['cenc'], audioCapabilities: [{ contentType: 'audio/mp4;codecs="mp4a.40.2"', robustness: 'SW_SECURE_CRYPTO' }] }],
    ['sin robustez', { initDataTypes: ['cenc'], audioCapabilities: [{ contentType: 'audio/mp4;codecs="mp4a.40.2"'}] }],
    ['opus', { initDataTypes: ['cenc'], audioCapabilities: [{ contentType: 'audio/ogg;codecs="opus"'}] }]
  ];
  var last = 'NotSupportedError';
  for (var i = 0; i < tries.length; i++) {
    try {
      var acc = await navigator.requestMediaKeySystemAccess('com.widevine.alpha', [tries[i][1]]);
      var mk = await acc.createMediaKeys();
      if (mk) return { ok: true, why: tries[i][0] };
    } catch (e) { last = String((e && e.name) || e); }
  }
  return { ok: false, why: last };
}
function openWebViewUpdate(){
  try { if (window.NativeBridge && NativeBridge.openExternal) { NativeBridge.openExternal('market://details?id=com.google.android.webview'); return; } } catch (e) {}
  try { window.open('https://play.google.com/store/apps/details?id=com.google.android.webview'); } catch (e) {}
}
async function renderDevices(){
  panelTab = 'dev'; syncTabs();
  setPanelTitle('Escuchar en'); setPanelNote('Buscando dispositivos…');
  var body = $('panelBody'); body.textContent = '';
  var r = await spotifyApi('/me/player/devices');
  fetchStatus = r.status;
  if (r.status !== 200) { setPanelNote('No se pudieron listar los dispositivos (' + r.status + ').'); return; }
  setPanelNote('Si tu Alexa no aparece, reproduce algo en ella una vez y vuelve a abrir esta lista.');
  var devs = (r.json && r.json.devices) || [];
  if (localDeviceId) {
    body.appendChild(panelRow({ name: localDeviceName(), sub: localActive ? 'Sonando aquí' : 'Reproductor local de esta pantalla', badge: localActive ? 'SONANDO' : '', onclick: function(){ transferLocal().then(function(ok){ if (ok) { setPanelOpen(false); restorePanelFocus(); } }); } }));
  } else {
    body.appendChild(panelRow({ name: localDeviceName(), sub: 'No disponible aquí — mira el diagnóstico abajo', onclick: function(){ toast('Este WebView no puede reproducir local (' + sdkState + '). Abre la app de Spotify en este equipo y elígela arriba.', 5000, true); } }));
  }
  if (localDeviceId) {
    body.appendChild(panelRow({ name: 'Renombrar este mus', sub: 'Ahora: ' + localDeviceName(), onclick: function(){ cycleLocalName(); } }));
  }
  if (!devs.length && !localDeviceId) setPanelNote('Sin dispositivos: abre Spotify en este equipo o en otro (Alexa, móvil, PC…) y vuelve a intentarlo.');
  devs.forEach(function(d){
    if (d.is_restricted) return;
    var here = isThisPhysicalDevice(d);
    body.appendChild(panelRow({ name: d.name, sub: (d.type || '') + (here ? ' · este equipo' : ''), badge: d.is_active ? 'SONANDO' : (here ? 'ESTE EQUIPO' : ''), onclick: function(){ transferToDevice(d.id, d.name).then(function(ok){ if (ok) { setPanelOpen(false); restorePanelFocus(); } }); } }));
  });
  findExternalDevice().then(function(d){ extDevice = d; updateLocalBtn(); });
  var eme = await emeTest();
  var chromeM = /Chrome\/(\d+)/.exec(UA);
  var diag = document.createElement('div'); diag.className = 'diag';
  function diagLine(k, v){ var row = document.createElement('div'); var s = document.createElement('span'); s.textContent = k; var b = document.createElement('b'); b.textContent = v; row.appendChild(s); row.appendChild(b); diag.appendChild(row); }
  diagLine('WebView / Chrome', chromeM ? chromeM[1] : '—');
  diagLine('Contexto seguro', window.isSecureContext ? 'sí' : 'no');
  diagLine('Widevine (audio)', eme.ok ? 'sí (' + eme.why + ')' : 'no (' + eme.why + ')');
  diagLine('Reproductor local', (sdkReady ? 'listo' : 'no listo (' + (!eme.ok ? 'sin Widevine' : sdkState) + ')') + (fbCount ? ' · rescates YT: ' + fbCount : ''));
  diagLine('Gráficos', GPU ? GPU.slice(0, 44) : '—');
  diagLine('Modo visual', (document.documentElement.classList.contains('max') ? 'máximo' : (document.documentElement.classList.contains('rich') ? 'rico' : (document.documentElement.classList.contains('lite') ? 'ligero' : 'medio'))) + (qualityPref !== 'auto' ? ' (' + qualityPref + ')' : ''));
  body.appendChild(diag);
  if (!sdkReady) {
    body.appendChild(panelRow({ name: 'Abrir mus en Chrome', sub: SP.webUrl ? 'En Chrome el local puede funcionar (Widevine)' : 'Publica la web en Cloudflare y pega su URL (sp_web_url)', onclick: function(){ if (SP.webUrl) { try { if (window.NativeBridge && NativeBridge.openExternal) NativeBridge.openExternal(SP.webUrl); else window.open(SP.webUrl); } catch (e) {} } else toast('Primero publica index.html en Cloudflare Pages y guarda su URL en localStorage sp_web_url', 6000, true); } }));
  }
  body.appendChild(panelRow({ name: 'Actualizar WebView / Chrome', sub: 'Si es muy viejo, actualízalo en Play Store y reabre mus', onclick: function(){ openWebViewUpdate(); } }));
  body.appendChild(panelRow({ name: 'Desconectar Spotify', sub: 'Para volver a entrar con permisos de playlists', onclick: function(){ logoutSpotify(); } }));
  var vol = document.createElement('div');
  vol.className = 'volrow'; vol.id = 'volBar'; vol.setAttribute('data-nav', 'vol'); vol.setAttribute('tabindex', '0');
  vol.setAttribute('role', 'slider'); vol.setAttribute('aria-label', 'Volumen');
  vol.innerHTML = '<span class="vol-lb">Volumen</span><div class="volbar"><div id="volFill"></div></div><span class="vol-pct" id="volPct">—</span>';
  vol.addEventListener('click', function(){ var base = currentVolume < 0 ? 50 : currentVolume; setVolume(base + 10 > 100 ? 0 : base + 10); });
  body.appendChild(vol);
  updateVolUI(currentVolume);
  focusFirstRow();
}
function logoutSpotify(){
  try { if (sdkPlayer && sdkPlayer.disconnect) sdkPlayer.disconnect(); } catch (e) {}
  sdkPlayer = null; sdkReady = false; localDeviceId = ''; localActive = false; extDevice = null;
  clearTimeout(pollTimer);
  try { ['sp_access', 'sp_refresh', 'sp_expires', 'sp_verifier'].forEach(function(k){ localStorage.removeItem(k); }); } catch (e) {}
  setPanelOpen(false);
  onState({ media: { title: '', artist: '', album: '', posMs: 0, durMs: 0, playing: false } });
  showLogin(true);
  setHubStatus('Sin conexión', 'Conecta tu Spotify Premium para empezar', 'sin señal');
  toast('Spotify desconectado');
}
function openPanel(tab){
  if (!isLogged()) { toast('Conecta Spotify primero', 3500, true); showLogin(true); return; }
  panelTab = tab || 'lib';
  libStack = [{ type: 'home' }];
  setPanelOpen(true); syncTabs();
  if (panelTab === 'dev') renderDevices(); else renderLibHome();
  setFocus($('tabLib'));
}
$('lib').onclick = function(){ openHome(); };
$('spLibrary').onclick = function(){ openHome(); };
$('spDevices').onclick = function(){ openPanel('dev'); };
$('tabLib').onclick = function(){ if (panelTab !== 'lib') renderLibHome(); };
$('tabDev').onclick = function(){ if (panelTab !== 'dev') renderDevices(); };
$('tabQueue').onclick = function(){ if (panelTab !== 'queue') renderQueue(); };
$('panelClose').onclick = function(){ setPanelOpen(false); restorePanelFocus(); };

/* ===== Inicio: se ve todo (lo que suena + secciones para elegir) ===== */
let homeTimer = null, homeLastPlayHtml = '', homeCache = { at: 0, recent: [], playlists: [] };
function syncNativeOverlay(){ try { if (window.NativeBridge && NativeBridge.setPanelOpen) NativeBridge.setPanelOpen(panelOpen || homeOpen); } catch (e) {} }
window.__closeTop = function(){ if (ownImeOpen) { closeKeyboard(); return; } if (panelOpen) window.__closePanel(); else if (homeOpen) closeHome(); };
function setHomeOpen(open){
  homeOpen = open;
  $('home').classList.toggle('open', open);
  $('home').setAttribute('aria-hidden', open ? 'false' : 'true');
  syncNativeOverlay();
  if (open) { renderHome(); updateHomeNow(); homeTimer = setInterval(updateHomeNow, 500); }
  else if (homeTimer) { clearInterval(homeTimer); homeTimer = null; }
}
function closeHome(){ if (!homeOpen) return; setHomeOpen(false); restorePanelFocus(); }
function openHome(){
  if (!isLogged()) { toast('Conecta Spotify primero', 3500, true); showLogin(true); return; }
  setHomeOpen(true);
  setFocus($('homeClose'));
  loadHomeData();
}
function renderHome(){
  var d = new Date(), hh = d.getHours();
  setTxt($('homeGreet'), hh < 12 ? 'Buenos días' : hh < 20 ? 'Buenas tardes' : 'Buenas noches');
  try { setTxt($('homeDate'), dateFmt ? dateFmt.format(d) : ''); } catch (e) {}
  if (homeCache.at && homeCache.playlists.length) renderHomeCards(); else renderHomeSkeletons();
}
function skelCards(n){
  var out = [];
  for (var i = 0; i < n; i++) {
    var c = document.createElement('div'); c.className = 'card skel';
    c.innerHTML = '<div class="cimg"></div><div class="cline" style="width:75%"></div><div class="cline" style="width:50%"></div>';
    out.push(c);
  }
  return out;
}
function renderHomeSkeletons(){
  var r = $('homeRecent'), p = $('homePlaylists');
  r.textContent = ''; p.textContent = '';
  skelCards(4).forEach(function(c){ r.appendChild(c); });
  skelCards(4).forEach(function(c){ p.appendChild(c); });
  setTxt($('homeNote'), 'Cargando…');
}
function homeCard(opts){
  var b = document.createElement('button'); b.className = 'card'; b.setAttribute('data-nav', 'card');
  b.style.setProperty('--i', document.querySelectorAll('#home .card').length);
  if (opts.hero) b.classList.add('hero');
  if (opts.liked) { var d = document.createElement('div'); d.className = 'cimg cimg-liked'; d.textContent = '♪'; b.appendChild(d); }
  else if (opts.img) { var im = document.createElement('img'); im.alt = ''; im.decoding = 'async'; im.loading = 'lazy'; im.fetchPriority = 'low'; im.src = opts.img; b.appendChild(im); }
  else { var d2 = document.createElement('div'); d2.className = 'cimg'; b.appendChild(d2); }
  var nm = document.createElement('div'); nm.className = 'cname'; nm.textContent = opts.name || ''; b.appendChild(nm);
  var sb = document.createElement('div'); sb.className = 'csub'; sb.textContent = opts.sub || ''; b.appendChild(sb);
  if (opts.onclick) b.addEventListener('click', opts.onclick);
  return b;
}
async function loadHomeData(){
  if (homeCache.at && Date.now() - homeCache.at < 60000) { renderHomeCards(); return homeCache; }
  try {
    var rr = await spotifyApi('/me/player/recently-played?limit=10');
    var seen = {}, rec = [];
    ((rr.json && rr.json.items) || []).forEach(function(it){ var t = unwrapTrack(it); if (t && t.id && !seen[t.id]) { seen[t.id] = 1; rec.push(t); } });
    var pls = await fetchPaged('/me/playlists', 3);
    homeCache = { at: Date.now(), recent: rec, playlists: pls };
  } catch (e) {}
  renderHomeCards();
  return homeCache;
}
function renderHomeCards(){
  setTxt($('homeNote'), fetchStatus === 403 ? 'Faltan permisos de playlists: desconéctate y vuelve a conectarte.' : '');
  var rc = $('homeRecent'); rc.textContent = '';
  (homeCache.recent || []).slice(0, 10).forEach(function(t){
    rc.appendChild(homeCard({ name: t.name, sub: (t.artists || []).map(function(a){ return a.name; }).join(', '), img: pickImg(t.album && t.album.images, 300), onclick: (function(tr){ return function(){ playUris([tr]); }; })(t.uri) }));
  });
  if (!(homeCache.recent || []).length) { var s = document.createElement('div'); s.className = 'csub'; s.textContent = 'Sin recientes todavía: elige una playlist.'; rc.appendChild(s); }
  refreshDownloads();
  var hd = $('homeDownloads');
  if (hd) {
    hd.textContent = '';
    $('homeDlSec').style.display = downloadsCache.length ? '' : 'none';
    downloadsCache.slice(0, 6).forEach(function(f){
      var disp = f.name.replace(/\.[^.]+$/, ''), parts = disp.split(' - '), art = parts.length > 1 ? parts[0] : '', ttl = parts.length > 1 ? parts.slice(1).join(' - ') : disp;
      var meta = null;
      try { meta = JSON.parse(localStorage.getItem('dlmeta:' + f.name) || 'null'); } catch (e) {}
      hd.appendChild(homeCard({ name: ttl, sub: art, img: meta && meta.cover ? meta.cover : '', liked: !meta || !meta.cover, onclick: (function(fn){ return function(){ playLocalFile(fn); }; })(f.name) }));
    });
  }
  var pc = $('homePlaylists'); pc.textContent = '';
  pc.appendChild(homeCard({ name: 'Me gusta', sub: 'Canciones guardadas', liked: true, onclick: function(){ openLikedView(); } }));
  (homeCache.playlists || []).slice(0, 12).forEach(function(pl, pidx){
    if (!pl || !pl.id) return;
    pc.appendChild(homeCard({ name: pl.name, sub: (pl.tracks && pl.tracks.total != null ? pl.tracks.total + ' canciones' : ''), img: pickImg(pl.images, 300), hero: pidx === 0, onclick: function(){ openPlaylistView(pl); } }));
  });
}
function openPlaylistView(pl){
  panelTab = 'lib'; syncTabs();
  libStack = [{ type: 'home' }, { type: 'playlist', pl: pl }];
  setPanelOpen(true); renderPlaylist(pl); setFocus($('tabLib'));
}
function openLikedView(){
  panelTab = 'lib'; syncTabs();
  libStack = [{ type: 'home' }, { type: 'liked' }];
  setPanelOpen(true); renderLiked(); setFocus($('tabLib'));
}
async function renderLiked(){
  panelTab = 'lib'; syncTabs();
  setPanelTitle('Me gusta'); setPanelNote('Cargando…');
  var body = $('panelBody'); body.textContent = '';
  body.appendChild(panelRow({ name: 'Reproducir todo', sub: 'Tus canciones guardadas', onclick: function(){ playContext('spotify:collection:your-library'); } }));
  var items = await fetchPaged('/me/tracks', 5);
  setPanelNote(fetchStatus === 200 ? '' : 'No se pudo cargar la lista (' + fetchStatus + '). Puedes reproducir todo con el botón de arriba.');
  var n = 0;
  items.forEach(function(it){
    var t = unwrapTrack(it);
    if (!t || !t.id || t.type === 'episode') return;
    n++;
    body.appendChild(panelRow({ num: n, name: t.name, sub: (t.artists || []).map(function(a){ return a.name; }).join(', '), img: pickImg(t.album && t.album.images, 300), badge: t.is_playable === false ? 'YT' : '', dur: t.duration_ms || 0, onclick: (function(tr){ return function(){ playTrackSmart(tr, null); }; })(t) }));
  });
  var dlTracks2 = [];
  items.forEach(function(it){ var t = unwrapTrack(it); if (t && t.id) dlTracks2.push(t); });
  if (dlTracks2.length) body.appendChild(panelRow({ name: 'Descargar letras (offline)', sub: 'Guarda letras y carátulas de Me gusta en este equipo', onclick: function(){ downloadLyricsFor(dlTracks2); } }));
  if (dlTracks2.length) body.appendChild(panelRow({ name: 'Descargar todo (audio + letras)', sub: 'Audio de YouTube + letra y carátula, todo en este equipo', onclick: function(){ downloadAudioFor(dlTracks2); } }));
  focusFirstRow();
}
function updateHomeNow(){
  var has = !!(M && M.title);
  setTxt($('homeTitle'), has ? M.title : 'Nada sonando');
  setTxt($('homeArtist'), has ? [M.artist, M.album].filter(Boolean).join(' — ') : 'Elige una playlist o canción');
  $('homeCoverImg').style.display = has ? '' : 'none';
  $('homeCoverPh').style.display = has ? 'none' : 'grid';
  if (has && M.coverUrl && $('homeCoverImg').getAttribute('src') !== M.coverUrl) $('homeCoverImg').src = M.coverUrl;
  var f = (has && M.dur) ? Math.min(1, now() / M.dur) : 0;
  $('homeFill').style.transform = 'scaleX(' + f + ')';
  setTxt($('homeCur'), fmt(has ? now() : 0));
  setTxt($('homeDur'), has && M.dur ? '-' + fmt(Math.max(0, M.dur - now())) : '–:––');
  var h = (has && M.playing) ? PAUSE : PLAY;
  if (h !== homeLastPlayHtml) { homeLastPlayHtml = h; $('homePlay').innerHTML = h; }
  $('homeFav').classList.toggle('on', !!(key && favOf(key)));
  $('homeShuffle').classList.toggle('on', curShuffle);
  $('homeRepeat').classList.toggle('on', curRepeat !== 'off');
  $('homeRepeat').setAttribute('aria-label', curRepeat === 'track' ? 'Repetir canción activa' : 'Repetir');
  $('homeDevName').textContent = currentDeviceName || 'Aquí';
}
$('homePrev').onclick = function(){ $('prev').click(); };
$('homeNext').onclick = function(){ $('next').click(); };
$('homePlay').onclick = function(){ $('play').click(); };
$('homeFav').onclick = function(){ $('fav').click(); };
$('homeClose').onclick = function(){ closeHome(); };
$('homeDevChip').onclick = function(){ openPanel('dev'); };
$('homeTabDev').onclick = function(){ openPanel('dev'); };
function showKeyboard(){ try { ownImeOpen = !!(window.NativeBridge && NativeBridge.showKeyboard()); } catch (e) { ownImeOpen = false; } }
function closeKeyboard(){ if (!ownImeOpen) return; ownImeOpen = false; try { if (window.NativeBridge && NativeBridge.hideKeyboard) NativeBridge.hideKeyboard(); } catch (e) {} }
function submitSearch(){ var v = $('homeSearchInput').value; closeKeyboard(); doSearch(v); }
$('homeSearchBtn').onclick = function(){ submitSearch(); };
$('homeSearchInput').addEventListener('keydown', function(e){ if (e.key === 'Enter') { e.preventDefault(); submitSearch(); } });
$('homeSearchInput').addEventListener('blur', function(){ ownImeOpen = false; });
$('homeShuffle').onclick = function(){
  var next = !curShuffle;
  spotifyApi('/me/player/shuffle?state=' + next + devParam('&'), { method: 'PUT' }).then(function(r){
    if (r.status >= 200 && r.status < 300) { curShuffle = next; updateHomeNow(); }
    else toast('Aleatorio no disponible (' + r.status + ')', 3500, true);
    pollSoon();
  });
};
$('homeRepeat').onclick = function(){
  var order = ['off', 'context', 'track'], idx = order.indexOf(curRepeat);
  if (idx < 0) idx = 0;
  var next = order[(idx + 1) % 3];
  spotifyApi('/me/player/repeat?state=' + next + devParam('&'), { method: 'PUT' }).then(function(r){
    if (r.status >= 200 && r.status < 300) { curRepeat = next; updateHomeNow(); }
    else toast('Repetir no disponible (' + r.status + ')', 3500, true);
    pollSoon();
  });
};
/* Pantalla completa (nativa en la APK; API web si se abre en navegador) */
let fsOn = true;
try { fsOn = localStorage.getItem('sp_fs') !== '0'; } catch (e) {}
function applyFullscreenUI(){
  var b = $('spFs'); if (b) b.textContent = fsOn ? 'Quitar pantalla completa' : 'Pantalla completa';
  var h = $('homeFs'); if (h) h.setAttribute('aria-label', fsOn ? 'Quitar pantalla completa' : 'Pantalla completa');
}
function toggleFullscreen(){
  fsOn = !fsOn;
  try { localStorage.setItem('sp_fs', fsOn ? '1' : '0'); } catch (e) {}
  if (window.NativeBridge && NativeBridge.setFullscreen) { NativeBridge.setFullscreen(fsOn); }
  else if (document.fullscreenElement) { if (document.exitFullscreen) document.exitFullscreen(); }
  else if (document.documentElement.requestFullscreen) { document.documentElement.requestFullscreen(); }
  applyFullscreenUI();
}
document.addEventListener('fullscreenchange', function(){ if (!(window.NativeBridge && NativeBridge.setFullscreen)) { fsOn = !!document.fullscreenElement; applyFullscreenUI(); } });
$('spFs').onclick = function(){ toggleFullscreen(); };
$('homeFs').onclick = function(){ toggleFullscreen(); };
applyFullscreenUI();
$('spQuality').onclick = function(){ cycleQuality(); };
$('homeQuality').onclick = function(){ cycleQuality(); };
applyQuality(qualityPref);
$('spLogout').onclick = function(){ logoutSpotify(); };
(function bootSpotify(){
  try { if (window.NativeBridge && NativeBridge.consumeCode) { var nc = NativeBridge.consumeCode(); if (nc) { spotifyExchange(nc); return; } } } catch (e) {}
  try {
    var q = new URLSearchParams(location.search), code = q.get('code');
    if (code) { spotifyExchange(code); return; }
    var err = q.get('error');
    if (err) toast('Spotify: ' + err, 5000, true);
  } catch (e) {}
  if (isLogged()) afterLogin();
  else { showLogin(true); setHubStatus('Sin conexión', 'Conecta tu Spotify Premium para empezar', 'sin señal'); }
})();
clockTick(true);
</script>
</body>
</html>
```

### `android/app/src/main/java/com/phonebox/hub/MainActivity.java`

```java
package com.phonebox.hub;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.graphics.Bitmap;
import android.net.wifi.WifiManager;
import android.os.PowerManager;
import android.view.KeyEvent;
import android.view.View;
import android.view.WindowManager;
import android.view.inputmethod.InputMethodManager;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.ValueCallback;
import android.webkit.WebChromeClient;
import android.webkit.WebResourceRequest;
import android.webkit.WebResourceResponse;
import android.webkit.WebSettings;
import android.webkit.WebView;
import android.webkit.WebViewClient;
import android.util.Log;
import android.widget.Toast;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.File;
import java.io.FileInputStream;
import java.net.URLDecoder;
import java.util.Arrays;
import java.util.Comparator;
import java.util.concurrent.ConcurrentHashMap;

import java.io.ByteArrayInputStream;
import java.io.InputStream;
import java.util.Locale;

/**
 * mus — carcasa WebView para Fire TV / Android TV / móvil (Android 8+).
 *
 * Carga index.html desde assets/ bajo el origen seguro
 * https://appassets.androidplatform.net (así crypto.subtle y el Web Playback
 * SDK tienen contexto HTTPS sin necesitar red ni servidor).
 *
 * Puente JS <-> nativo (window.NativeBridge):
 *  - isTv()          el JS activa su modo TV/LITE
 *  - openAuth(url)   el login de Spotify se abre en este mismo WebView;
 *                    shouldOverrideUrlLoading intercepta el retorno
 *                    phoneboxhub://callback?code=... y se lo entrega al JS
 *  - consumeCode()   código OAuth guardado (sobrevive a que el proceso muera
 *                    mientras el usuario está en la pantalla de login)
 */
public class MainActivity extends Activity {

    private static final String ASSET_URL = "https://appassets.androidplatform.net/assets/index.html";
    private static final String ASSET_HOST = "appassets.androidplatform.net";
    private static final String REDIRECT_SCHEME = "phoneboxhub";

    private WebView webView;
    private SharedPreferences prefs;
    private String currentUrl = "";
    private boolean tvImeOpen = false;
    private boolean panelOpenNative = false;
    private boolean backLatch = false;
    private boolean fullscreenOn = true;
    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;
    private PowerManager.WakeLock dlWakeLock;
    private MediaNotifier notifier;
    private android.media.MediaPlayer localPlayer;
    private String localFileName = "";
    private boolean localPrepared = false;
    private android.media.AudioManager audioManager;
    private android.media.AudioManager.OnAudioFocusChangeListener focusListener;
    private final ConcurrentHashMap<Integer, String> dlStatus = new ConcurrentHashMap<>();
    private int dlSeq = 0;

    File musDir() {
        File ext = getExternalFilesDir(null);
        if (ext != null) {
            File d = new File(ext, "mus");
            if (!d.exists()) d.mkdirs();
            if (d.exists()) return d;
        }
        File internal = new File(getFilesDir(), "mus");
        if (!internal.exists()) internal.mkdirs();
        return internal;
    }

    private static String sanitizeBase(String s) {
        String out = s == null ? "cancion" : s.replaceAll("[\\\\/:*?\"<>|]", "-").trim();
        if (out.isEmpty()) out = "cancion";
        if (out.length() > 110) out = out.substring(0, 110).trim();
        return out;
    }

    /* Navegación espacial para páginas externas (login de Spotify): el JS de la app no corre ahí.
       Se inyecta en cada tecla; mueve document.activeElement entre elementos visibles
       con un outline verde, y __tvCenter devuelve el centro del elemento con foco
       para que Java sintetice un toque real (lo que abre el teclado en un input). */
    private static final String TV_NAV_SCRIPT =
            "window.__tvEls=function(){var s='a[href],button,input,select,textarea,[tabindex],[role=\"button\"],[role=\"link\"]';"
            + "return Array.prototype.filter.call(document.querySelectorAll(s),function(e){var r=e.getBoundingClientRect();var st=window.getComputedStyle(e);"
            + "return r.width>0&&r.height>0&&st.display!=='none'&&st.visibility!=='hidden'&&!e.disabled;});};"
            + "window.__tvNav=function(dir){var els=window.__tvEls();if(!els.length)return 'none';"
            + "if(!document.getElementById('pb-tv-focus')){var st=document.createElement('style');st.id='pb-tv-focus';"
            + "st.textContent='*:focus{outline:3px solid #1ed760 !important;outline-offset:3px !important}';(document.head||document.documentElement).appendChild(st);}"
            + "var cur=document.activeElement;var idx=els.indexOf(cur);"
            + "if(idx<0){window.__tvCur=els[0];els[0].focus();return 'first:'+els[0].tagName;}"
            + "var r0=cur.getBoundingClientRect(),x0=r0.left+r0.width/2,y0=r0.top+r0.height/2,best=null,bs=1e18;"
            + "for(var i=0;i<els.length;i++){var e=els[i];if(e===cur)continue;var r=e.getBoundingClientRect(),x=r.left+r.width/2,y=r.top+r.height/2,dx=x-x0,dy=y-y0,p=0,sec=0;"
            + "if(dir==='left'){if(dx>=-4)continue;p=-dx;sec=Math.abs(dy);}else if(dir==='right'){if(dx<4)continue;p=dx;sec=Math.abs(dy);}"
            + "else if(dir==='up'){if(dy>=-4)continue;p=-dy;sec=Math.abs(dx);}else{if(dy<4)continue;p=dy;sec=Math.abs(dx);}"
            + "var sc=p+sec*1.7;if(sc<bs){bs=sc;best=e;}}"
            + "if(best){window.__tvCur=best;best.focus();try{best.scrollIntoView({block:'nearest'});}catch(err){}return 'moved:'+best.tagName;}return 'stay';};"
            + "window.__tvCenter=function(){var e=window.__tvCur||document.activeElement;"
            + "if(!e||e===document.body){var els=window.__tvEls();if(!els.length)return null;e=els[0];window.__tvCur=e;e.focus();}"
            + "var r=e.getBoundingClientRect();return {x:r.left+r.width/2,y:r.top+r.height/2,tag:e.tagName};};"
            + "window.__tvNavFirst=function(){var els=window.__tvEls();if(!els.length)return 'none';var t=null,i;"
            + "for(i=0;i<els.length;i++){if(els[i].tagName==='INPUT'){t=els[i];break;}}if(!t)t=els[0];window.__tvCur=t;t.focus();"
            + "try{t.scrollIntoView({block:'center'});}catch(err){}return 'first:'+t.tagName;};"
            + "window.__tvActivate=function(){var e=window.__tvCur||document.activeElement;"
            + "if(!e||e===document.body){var els=window.__tvEls();if(!els.length)return 'none';e=els[0];window.__tvCur=e;}"
            + "e.focus();var t=e.tagName;if(t==='INPUT'||t==='TEXTAREA'||t==='SELECT'){try{e.click();}catch(err){}return 'input:'+t;}"
            + "if(e.click)e.click();return 'click:'+t;};";

    private boolean deviceIsTv() {
        if (getPackageManager().hasSystemFeature(PackageManager.FEATURE_LEANBACK)) return true;
        String model = Build.MODEL == null ? "" : Build.MODEL.toUpperCase(Locale.US);
        String maker = Build.MANUFACTURER == null ? "" : Build.MANUFACTURER.toUpperCase(Locale.US);
        return model.startsWith("AFT") || maker.contains("AMAZON") || model.contains("BRAVIA") || model.contains("TV");
    }

    /** Interfaz expuesta a JS como window.NativeBridge. */
    public class Bridge {
        @JavascriptInterface
        public boolean isTv() {
            return deviceIsTv();
        }

        @JavascriptInterface
        public void openAuth(String url) {
            final String u = url;
            runOnUiThread(new Runnable() {
                @Override public void run() { webView.loadUrl(u); }
            });
        }

        @JavascriptInterface
        public void setPanelOpen(boolean open) {
            panelOpenNative = open;
        }

        @JavascriptInterface
        public void setFullscreen(final boolean fs) {
            fullscreenOn = fs;
            prefs.edit().putString("sp_fs", fs ? "1" : "0").commit();
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    if (fs) {
                        getWindow().addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
                        applyImmersive();
                    } else {
                        getWindow().clearFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
                        webView.setSystemUiVisibility(0);
                    }
                }
            });
        }

        /** Actualiza la notificación multimedia (carátula + controles + seekbar). */
        @JavascriptInterface
        public void setMediaInfo(String title, String artist, String coverUrl, long durMs, int playing, long posMs, String colorHex) {
            if (notifier != null) notifier.update(title, artist, coverUrl, durMs, playing == 1, posMs, colorHex);
        }

        @JavascriptInterface
        public void clearMedia() {
            if (notifier != null) notifier.clear();
        }

        @JavascriptInterface
        public boolean showKeyboard() {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    if (webView != null) webView.requestFocus();
                }
            });
            try {
                InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
                return imm != null && imm.showSoftInput(webView, InputMethodManager.SHOW_FORCED);
            } catch (Exception e) {
                return false;
            }
        }

        @JavascriptInterface
        public void openExternal(final String url) {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        Intent i = new Intent(Intent.ACTION_VIEW, Uri.parse(url));
                        i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                        startActivity(i);
                    } catch (Exception e) {
                        try {
                            Intent i2 = new Intent(Intent.ACTION_VIEW, Uri.parse("https://play.google.com/store/apps/details?id=com.google.android.webview"));
                            i2.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                            startActivity(i2);
                        } catch (Exception ignored) {
                        }
                    }
                }
            });
        }

        @JavascriptInterface
        public void hideKeyboard() {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
                    if (imm != null) imm.hideSoftInputFromWindow(webView.getWindowToken(), 0);
                }
            });
        }

        @JavascriptInterface
        public String deviceModel() {
            return Build.MODEL == null ? "" : Build.MODEL;
        }

        /** Mantiene CPU+WiFi despiertos mientras suena en local (tablets que duermen la red y cortan el audio). */
        @JavascriptInterface
        public void setKeepAwake(final boolean on) {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (on) {
                            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
                            if (wakeLock == null && pm != null) {
                                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mus:playback");
                                wakeLock.setReferenceCounted(false);
                            }
                            if (wakeLock != null && !wakeLock.isHeld()) wakeLock.acquire(4 * 60 * 60 * 1000L);
                            try {
                                WifiManager wm = (WifiManager) getApplicationContext().getSystemService(WIFI_SERVICE);
                                if (wifiLock == null && wm != null) {
                                    wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL, "mus:wifi");
                                    wifiLock.setReferenceCounted(false);
                                }
                                if (wifiLock != null && !wifiLock.isHeld()) wifiLock.acquire();
                            } catch (Exception ignored) {
                            }
                        } else {
                            if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
                            try {
                                if (wifiLock != null && wifiLock.isHeld()) wifiLock.release();
                            } catch (Exception ignored) {
                            }
                        }
                    } catch (Exception ignored) {
                    }
                }
            });
        }

        /** Descarga el audio de un vídeo de YouTube (Innertube) a Música/mus. Devuelve id de tarea. */
        @JavascriptInterface
        public int ytDownload(final String videoId, final String baseName) {
            final int id;
            synchronized (dlStatus) { id = ++dlSeq; }
            dlStatus.put(id, "working");
            final String safeBase = sanitizeBase(baseName);
            new Thread(new Runnable() {
                @Override public void run() {
                    try {
                        // Que la pantalla no duerma la CPU a mitad de descarga (tablets Android 8)
                        try {
                            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
                            if (pm != null) {
                                dlWakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mus:download");
                                dlWakeLock.setReferenceCounted(false);
                                dlWakeLock.acquire(10 * 60 * 1000L);
                            }
                        } catch (Exception ignored) {
                        }
                        Innertube.AudioTrack t = Innertube.resolveAudio(videoId);
                        File out = new File(musDir(), safeBase + Innertube.extForMime(t.mime));
                        Innertube.download(t, out);
                        dlStatus.put(id, "done:" + out.getName());
                    } catch (Exception e) {
                        String m = e.getMessage() == null ? String.valueOf(e) : e.getMessage();
                        if (m.length() > 180) m = m.substring(0, 180);
                        dlStatus.put(id, "error:" + m);
                    } finally {
                        try {
                            if (dlWakeLock != null && dlWakeLock.isHeld()) dlWakeLock.release();
                        } catch (Exception ignored) {
                        }
                    }
                }
            }).start();
            return id;
        }

        @JavascriptInterface
        public String downloadStatus(int id) {
            String s = dlStatus.get(id);
            return s == null ? "" : s;
        }

        @JavascriptInterface
        public String listDownloads() {
            try {
                JSONArray arr = new JSONArray();
                File[] fs = musDir().listFiles();
                if (fs != null) {
                    Arrays.sort(fs, new Comparator<File>() {
                        @Override public int compare(File a, File b) { return a.getName().compareToIgnoreCase(b.getName()); }
                    });
                    for (File f : fs) {
                        String fn = f.getName().toLowerCase();
                        if (!f.isFile() || !(fn.endsWith(".m4a") || fn.endsWith(".webm") || fn.endsWith(".mp3") || fn.endsWith(".ogg"))) continue;
                        {
                            JSONObject o = new JSONObject();
                            o.put("name", f.getName());
                            o.put("size", f.length());
                            arr.put(o);
                        }
                    }
                }
                return arr.toString();
            } catch (Exception e) {
                return "[]";
            }
        }

        @JavascriptInterface
        public boolean deleteDownload(String filename) {
            try {
                if (filename == null || filename.contains("/") || filename.contains("..")) return false;
                File f = new File(musDir(), filename);
                if (!f.getCanonicalPath().startsWith(musDir().getCanonicalPath())) return false;
                return f.exists() && f.delete();
            } catch (Exception e) {
                return false;
            }
        }

        /** Guarda un archivo (carátula) en Música/mus desde base64. */
        @JavascriptInterface
        public boolean saveFile(String filename, String base64) {
            try {
                if (filename == null || filename.contains("/") || filename.contains("..")) return false;
                File f = new File(musDir(), filename);
                if (!f.getCanonicalPath().startsWith(musDir().getCanonicalPath())) return false;
                byte[] data = android.util.Base64.decode(base64, android.util.Base64.DEFAULT);
                java.io.FileOutputStream fos = new java.io.FileOutputStream(f);
                fos.write(data);
                fos.close();
                return true;
            } catch (Exception e) {
                return false;
            }
        }

        /** Reproducción local con MediaPlayer nativo (fiable en Android 8, sin depender del stack de media del WebView). */
        @JavascriptInterface
        public boolean playLocalFileNative(final String filename) {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (localPlayer != null && filename.equals(localFileName)) {
                            if (!localPlayer.isPlaying()) localPlayer.start();
                            return;
                        }
                        if (localPlayer != null) {
                            try { localPlayer.release(); } catch (Exception ignored) {}
                            localPlayer = null;
                            localPrepared = false;
                        }
                        File f = new File(musDir(), filename);
                        if (!f.exists()) {
                            webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('no-existe')", null);
                            return;
                        }
                        requestAudioFocusNative();
                        localPlayer = new android.media.MediaPlayer();
                        localPlayer.setAudioAttributes(new android.media.AudioAttributes.Builder()
                                .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                                .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                                .build());
                        localPlayer.setDataSource(f.getAbsolutePath());
                        localFileName = filename;
                        localPlayer.setOnPreparedListener(new android.media.MediaPlayer.OnPreparedListener() {
                            @Override public void onPrepared(android.media.MediaPlayer mp) {
                                localPrepared = true;
                                mp.start();
                                webView.evaluateJavascript("window.__localNativeReady && window.__localNativeReady(" + mp.getDuration() + ")", null);
                            }
                        });
                        localPlayer.setOnCompletionListener(new android.media.MediaPlayer.OnCompletionListener() {
                            @Override public void onCompletion(android.media.MediaPlayer mp) {
                                webView.evaluateJavascript("window.__localNativeEnded && window.__localNativeEnded()", null);
                            }
                        });
                        localPlayer.setOnErrorListener(new android.media.MediaPlayer.OnErrorListener() {
                            @Override public boolean onError(android.media.MediaPlayer mp, int what, int extra) {
                                webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('native-" + what + "-" + extra + "')", null);
                                return true;
                            }
                        });
                        localPlayer.prepareAsync();
                    } catch (Exception e) {
                        webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('prepare')", null);
                    }
                }
            });
            return true;
        }

        @JavascriptInterface
        public void pauseLocalNative() {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try { if (localPlayer != null && localPlayer.isPlaying()) localPlayer.pause(); } catch (Exception ignored) {}
                }
            });
        }

        @JavascriptInterface
        public void resumeLocalNative() {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try { if (localPlayer != null && localPrepared && !localPlayer.isPlaying()) localPlayer.start(); } catch (Exception ignored) {}
                }
            });
        }

        @JavascriptInterface
        public void seekLocalNative(final int ms) {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try { if (localPlayer != null) localPlayer.seekTo(ms); } catch (Exception ignored) {}
                }
            });
        }

        @JavascriptInterface
        public void stopLocalNative() {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (localPlayer != null) { localPlayer.release(); localPlayer = null; }
                        localPrepared = false;
                        localFileName = "";
                        if (audioManager != null && focusListener != null) audioManager.abandonAudioFocus(focusListener);
                    } catch (Exception ignored) {}
                }
            });
        }

        /** "playing|posMs|durMs|file" para sincronizar el modo música (lyrics/progreso). */
        @JavascriptInterface
        public String localState() {
            final String[] out = {""};
            final java.util.concurrent.CountDownLatch latch = new java.util.concurrent.CountDownLatch(1);
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        out[0] = localPlayer == null ? "none"
                                : (localPlayer.isPlaying() ? "true" : "false") + "|" + localPlayer.getCurrentPosition() + "|" + localPlayer.getDuration() + "|" + localFileName;
                    } catch (Exception e) {
                        out[0] = "none";
                    }
                    latch.countDown();
                }
            });
            try { latch.await(500, java.util.concurrent.TimeUnit.MILLISECONDS); } catch (Exception ignored) {}
            return out[0];
        }

        /** Tras el login, el historial ya no debe poder volver a la página de autorización. */
        @JavascriptInterface
        public void clearHistory() {
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    if (webView != null) webView.clearHistory();
                }
            });
        }

        @JavascriptInterface
        public String consumeCode() {
            String code = prefs.getString("oauth_code", "");
            if (!code.isEmpty()) {
                prefs.edit().remove("oauth_code").commit();
            }
            return code;
        }
    }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        prefs = getSharedPreferences("hub", MODE_PRIVATE);
        fullscreenOn = !"0".equals(prefs.getString("sp_fs", "1"));

        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 101);
        }

        webView = new WebView(this);
        webView.setBackgroundColor(0xFF050608); // sin esto, el primer frame del WebView es blanco (pantallazo)
        WebSettings s = webView.getSettings();
        s.setJavaScriptEnabled(true);
        s.setDomStorageEnabled(true);                 // tokens y letras en localStorage
        s.setMediaPlaybackRequiresUserGesture(false); // el SDK de Spotify suena tras transferir sin gesto directo
        s.setSupportZoom(false);
        s.setBuiltInZoomControls(false);
        s.setDisplayZoomControls(false);
        s.setAllowFileAccess(false);
        s.setAllowContentAccess(false);
        s.setMixedContentMode(WebSettings.MIXED_CONTENT_NEVER_ALLOW);
        s.setCacheMode(WebSettings.LOAD_DEFAULT);
        s.setTextZoom(100);

        webView.addJavascriptInterface(new Bridge(), "NativeBridge");
        webView.setWebChromeClient(new WebChromeClient() {
            // CLAVE para el local: sin conceder RESOURCE_PROTECTED_MEDIA_ID, el WebView
            // deniega requestMediaKeySystemAccess en silencio (Widevine -> NotSupportedError)
            // y el Spotify Web Playback SDK nunca registra el dispositivo local.
            @Override
            public void onPermissionRequest(PermissionRequest request) {
                try {
                    request.grant(new String[]{PermissionRequest.RESOURCE_PROTECTED_MEDIA_ID});
                } catch (Exception e) {
                    try { request.deny(); } catch (Exception ignored) {}
                }
            }
        });
        webView.setWebViewClient(new WebViewClient() {
            @Override
            public void onPageStarted(WebView view, String url, Bitmap favicon) {
                currentUrl = url == null ? "" : url;
                tvImeOpen = false;
                super.onPageStarted(view, url, favicon);
            }

            @Override
            public void onPageFinished(WebView view, String url) {
                currentUrl = url == null ? "" : url;
                super.onPageFinished(view, url);
                if (url != null && url.startsWith("https://accounts.spotify.com")) {
                    // Dar foco al primer elemento para que se vea el outline verde
                    view.postDelayed(new Runnable() {
                        @Override public void run() {
                            view.evaluateJavascript(TV_NAV_SCRIPT + ";window.__tvNavFirst && window.__tvNavFirst()", new ValueCallback<String>() {
                                @Override public void onReceiveValue(String v) { noteTvNavResult(v); }
                            });
                        }
                    }, 700);
                }
            }

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                if (REDIRECT_SCHEME.equals(uri.getScheme())) {
                    handleOAuthUri(uri);
                    return true;
                }
                return false;
            }

            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                if (!ASSET_HOST.equals(uri.getHost())) return null;
                String p = uri.getPath();
                if (p != null && p.startsWith("/local/")) return serveLocalFile(uri);
                return serveAsset(uri);
            }
        });

        webView.setFocusable(true);
        notifier = new MediaNotifier(this);
        try { startService(new Intent(this, MusService.class)); } catch (Exception ignored) {}
        setContentView(webView);
        if (deviceIsTv()) webView.requestFocus();
        if (fullscreenOn) applyImmersive();

        if (savedInstanceState != null) {
            webView.restoreState(savedInstanceState);
        } else {
            webView.loadUrl(ASSET_URL);
        }

        // Apertura en frío desde el enlace de retorno de OAuth
        Uri data = getIntent() != null ? getIntent().getData() : null;
        if (data != null && REDIRECT_SCHEME.equals(data.getScheme())) {
            handleOAuthUri(data);
        }
    }

    /** Sirve assets/ para el host appassets (sustituto sin AndroidX de WebViewAssetLoader). */
    private WebResourceResponse serveAsset(Uri uri) {
        String path = uri.getPath();
        if (path == null || path.equals("/")) path = "index.html";
        else {
            if (path.startsWith("/")) path = path.substring(1);
            // La URL es /assets/<fichero>; AssetManager ya parte de la raíz de assets/
            if (path.startsWith("assets/")) path = path.substring("assets/".length());
            if (path.isEmpty()) path = "index.html";
        }
        if (path.endsWith("favicon.ico")) {
            return new WebResourceResponse("image/x-icon", "UTF-8", new ByteArrayInputStream(new byte[0]));
        }
        try {
            InputStream in = getAssets().open(path);
            WebResourceResponse resp = new WebResourceResponse(mimeFor(path), "UTF-8", in);
            // Sin esto, el WebView puede servir el index.html cacheado del APK anterior tras reinstalar
            java.util.Map<String, String> hdrs = new java.util.HashMap<>();
            hdrs.put("Cache-Control", "no-cache, must-revalidate");
            hdrs.put("Pragma", "no-cache");
            resp.setResponseHeaders(hdrs);
            return resp;
        } catch (Exception e) {
            Log.e("PBHub", "fallo abriendo asset " + path + ": " + e, e);
            WebResourceResponse r = new WebResourceResponse("text/plain", "UTF-8", new ByteArrayInputStream(new byte[0]));
            r.setStatusCodeAndReasonPhrase(404, "Not Found");
            return r;
        }
    }

    private WebResourceResponse notFoundResp() {
        WebResourceResponse r = new WebResourceResponse("text/plain", "UTF-8", new ByteArrayInputStream(new byte[0]));
        r.setStatusCodeAndReasonPhrase(404, "Not Found");
        return r;
    }

    /** Sirve los audios descargados (Música/mus) para reproducirlos en el WebView. */
    private WebResourceResponse serveLocalFile(Uri uri) {
        try {
            String encoded = uri.getEncodedPath();
            if (encoded == null) return notFoundResp();
            String name = URLDecoder.decode(encoded.substring("/local/".length()), "UTF-8");
            if (name.contains("/") || name.contains("..")) return notFoundResp();
            File f = new File(musDir(), name);
            if (!f.exists() || !f.isFile()) return notFoundResp();
            if (!f.getCanonicalPath().startsWith(musDir().getCanonicalPath())) return notFoundResp();
            WebResourceResponse r = new WebResourceResponse(mimeFor(name), "UTF-8", new FileInputStream(f));
            java.util.Map<String, String> hdrs = new java.util.HashMap<>();
            hdrs.put("Cache-Control", "no-cache");
            hdrs.put("Content-Length", String.valueOf(f.length()));
            hdrs.put("Accept-Ranges", "bytes");
            r.setResponseHeaders(hdrs);
            return r;
        } catch (Exception e) {
            return notFoundResp();
        }
    }

    private static String mimeFor(String path) {
        String p = path.toLowerCase(Locale.US);
        if (p.endsWith(".html") || p.endsWith(".htm")) return "text/html";
        if (p.endsWith(".js")) return "text/javascript";
        if (p.endsWith(".css")) return "text/css";
        if (p.endsWith(".json")) return "application/json";
        if (p.endsWith(".png")) return "image/png";
        if (p.endsWith(".jpg") || p.endsWith(".jpeg")) return "image/jpeg";
        if (p.endsWith(".gif")) return "image/gif";
        if (p.endsWith(".svg")) return "image/svg+xml";
        if (p.endsWith(".woff2")) return "font/woff2";
        if (p.endsWith(".woff")) return "font/woff";
        if (p.endsWith(".m4a")) return "audio/mp4";
        if (p.endsWith(".webm")) return "audio/webm";
        if (p.endsWith(".mp3")) return "audio/mpeg";
        if (p.endsWith(".ogg")) return "audio/ogg";
        if (p.endsWith(".jpg") || p.endsWith(".jpeg")) return "image/jpeg";
        if (p.endsWith(".png")) return "image/png";
        return "application/octet-stream";
    }

    /** __tvNav devuelve 'moved:INPUT' / 'first:BUTTON'…: si el foco cayó en un campo
        de texto, el IME está (o va a estar) abierto y las teclas son para el teclado. */
    private void noteTvNavResult(String v) {
        if (v == null) return;
        if (v.contains(":INPUT") || v.contains(":TEXTAREA")) tvImeOpen = true;
        else if (v.contains(":")) tvImeOpen = false;
    }

    /** Centro = activar el elemento con foco en la página de login, vía JS:
        click() en botones/enlaces; focus()+click() en inputs (el foco solo ya
        abre el teclado del Fire TV, y forzamos showSoftInput por seguridad).
        Sin coordenadas: nada de toques sintéticos que puedan fallar el tiro. */
    private void activateTvFocused() {
        webView.evaluateJavascript(TV_NAV_SCRIPT + ";window.__tvActivate && window.__tvActivate()", new ValueCallback<String>() {
            @Override
            public void onReceiveValue(String v) {
                if (v == null || webView == null) return;
                if (v.contains("input:")) {
                    tvImeOpen = true;
                    webView.postDelayed(new Runnable() {
                        @Override public void run() {
                            InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
                            if (imm != null) imm.showSoftInput(webView, InputMethodManager.SHOW_FORCED);
                        }
                    }, 300);
                } else if (v.contains("click:")) {
                    tvImeOpen = false;
                }
            }
        });
    }

    private void requestAudioFocusNative() {
        try {
            if (audioManager == null) audioManager = (android.media.AudioManager) getSystemService(AUDIO_SERVICE);
            if (focusListener == null) {
                focusListener = new android.media.AudioManager.OnAudioFocusChangeListener() {
                    @Override public void onAudioFocusChange(int change) {
                        if (change == android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
                                || change == android.media.AudioManager.AUDIOFOCUS_LOSS) {
                            try { if (localPlayer != null && localPlayer.isPlaying()) localPlayer.pause(); } catch (Exception ignored) {}
                        }
                    }
                };
            }
            if (audioManager != null) {
                audioManager.requestAudioFocus(focusListener, android.media.AudioManager.STREAM_MUSIC, android.media.AudioManager.AUDIOFOCUS_GAIN);
            }
        } catch (Exception ignored) {
        }
    }

    /** Comandos de la notificación/sesión multimedia -> handler JS window.__mediaCommand. */
    void execMediaCommand(String cmd) {
        if (webView != null) {
            webView.evaluateJavascript("window.__mediaCommand && window.__mediaCommand(" + JSONObject.quote(cmd) + ")", null);
        }
    }

    /** Recibe phoneboxhub://callback?code=... (login en WebView o en navegador) y se lo pasa al JS. */
    private void handleOAuthUri(Uri uri) {
        String code = uri.getQueryParameter("code");
        String current = webView.getUrl();
        if (code == null || code.isEmpty()) {
            if (current != null && current.contains("accounts.spotify.com")) webView.loadUrl(ASSET_URL);
            return;
        }
        // Persistir primero: si el proceso muere, bootSpotify() lo recoge con consumeCode()
        prefs.edit().putString("oauth_code", code).commit();
        // Si el JS de la app está vivo (p. ej. el login abrió el navegador), entregarlo ya
        webView.evaluateJavascript(
                "window.__spotifyCode && window.__spotifyCode(" + JSONObject.quote(code) + ")", null);
        // Si estábamos en la página de login de Spotify, volver a la app (bootSpotify recoge el código)
        if (current == null || current.contains("accounts.spotify.com")) {
            webView.loadUrl(ASSET_URL);
        }
    }

    @Override
    protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        Uri data = intent.getData();
        if (data != null && REDIRECT_SCHEME.equals(data.getScheme())) {
            handleOAuthUri(data);
        }
    }

    @Override
    public boolean dispatchKeyEvent(KeyEvent event) {
        // Si el DOWN de Back ya lo atendimos (cerrar teclado/panel), el UP también se consume:
        // si no, el UP suelto puede salir de la app.
        if (event.getKeyCode() == KeyEvent.KEYCODE_BACK && event.getAction() == KeyEvent.ACTION_UP && backLatch) {
            backLatch = false;
            return true;
        }
        // Back con el teclado visible lo cierra siempre (sea la página que sea):
        // el IME de Fire TV a veces se queda abierto sobre la página equivocada.
        if (deviceIsTv() && webView != null && event.getKeyCode() == KeyEvent.KEYCODE_BACK
                && event.getAction() == KeyEvent.ACTION_DOWN && tvImeOpen) {
            InputMethodManager imm0 = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
            tvImeOpen = false;
            if (imm0 != null) imm0.hideSoftInputFromWindow(webView.getWindowToken(), 0);
            // Blur del campo: el IME suelta el foco del todo y la próxima tecla ya navega la página
            webView.evaluateJavascript("if (document.activeElement && document.activeElement.blur) document.activeElement.blur();", null);
            webView.postDelayed(new Runnable() {
                @Override public void run() { if (webView != null) webView.requestFocus(); }
            }, 250);
            backLatch = true;
            return true;
        }
        // Atrás con el panel abierto: retrocede de vista o cierra el panel (no sale de la app)
        if (panelOpenNative && webView != null && event.getKeyCode() == KeyEvent.KEYCODE_BACK
                && event.getAction() == KeyEvent.ACTION_DOWN) {
            webView.evaluateJavascript("window.__closeTop ? window.__closeTop() : (window.__closePanel && window.__closePanel())", null);
            backLatch = true;
            return true;
        }
        // D-pad en páginas externas (login de Spotify): navegación espacial propia.
        // Nuestro JS solo corre en la página de la app; en accounts.spotify.com mandamos nosotros.
        if (deviceIsTv() && webView != null && currentUrl.startsWith("https://accounts.spotify.com")) {
            // Sincroniza el flag con el elemento enfocado real (cubre el teclado
            // auto-abierto por la propia página, p. ej. al pasar a la contraseña).
            // Ojo: isAcceptingText() NO sirve aquí, se queda en true con el input enfocado.
            if (event.getAction() == KeyEvent.ACTION_DOWN) {
                webView.evaluateJavascript("(document.activeElement && document.activeElement.tagName) || ''", new ValueCallback<String>() {
                    @Override public void onReceiveValue(String v) {
                        if (v == null) return;
                        if (v.contains("INPUT") || v.contains("TEXTAREA")) tvImeOpen = true;
                        else if (v.contains("\"")) tvImeOpen = false;
                    }
                });
            }
            boolean imeShown = tvImeOpen;
            if (imeShown) {
                // Con el teclado en pantalla, las teclas van al IME (elegir letras / escribir).
                // Back lo cierra arriba (rama general) antes de llegar aquí.
                return super.dispatchKeyEvent(event);
            }
            if (event.getAction() == KeyEvent.ACTION_DOWN) {
                String dir = null;
                switch (event.getKeyCode()) {
                    case KeyEvent.KEYCODE_DPAD_LEFT: dir = "left"; break;
                    case KeyEvent.KEYCODE_DPAD_RIGHT: dir = "right"; break;
                    case KeyEvent.KEYCODE_DPAD_UP: dir = "up"; break;
                    case KeyEvent.KEYCODE_DPAD_DOWN: dir = "down"; break;
                    default: break;
                }
                if (dir != null) {
                    final String d = dir;
                    webView.evaluateJavascript(TV_NAV_SCRIPT + ";window.__tvNav && window.__tvNav('" + d + "')", new ValueCallback<String>() {
                        @Override public void onReceiveValue(String v) { noteTvNavResult(v); }
                    });
                    return true;
                }
                int kc = event.getKeyCode();
                if (kc == KeyEvent.KEYCODE_DPAD_CENTER || kc == KeyEvent.KEYCODE_ENTER || kc == KeyEvent.KEYCODE_NUMPAD_ENTER) {
                    activateTvFocused();
                    return true;
                }
            }
            return super.dispatchKeyEvent(event);
        }
        // Teclas multimedia del mando Fire TV -> evento JS (el WebView no siempre las traduce)
        if (event.getAction() == KeyEvent.ACTION_DOWN) {
            String key = null;
            switch (event.getKeyCode()) {
                case KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE: key = "MediaPlayPause"; break;
                case KeyEvent.KEYCODE_MEDIA_PLAY: key = "MediaPlay"; break;
                case KeyEvent.KEYCODE_MEDIA_PAUSE: key = "MediaPause"; break;
                case KeyEvent.KEYCODE_MEDIA_STOP: key = "MediaStop"; break;
                case KeyEvent.KEYCODE_MEDIA_NEXT: key = "MediaTrackNext"; break;
                case KeyEvent.KEYCODE_MEDIA_PREVIOUS: key = "MediaTrackPrevious"; break;
                default: break;
            }
            if (key != null) {
                webView.evaluateJavascript(
                        "document.dispatchEvent(new KeyboardEvent('keydown',{key:'" + key + "',bubbles:true}))", null);
                return true;
            }
        }
        return super.dispatchKeyEvent(event);
    }

    @Override
    public void onBackPressed() {
        if (webView != null && webView.canGoBack()) {
            webView.goBack();
        } else {
            super.onBackPressed();
        }
    }

    private void applyImmersive() {
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_FULLSCREEN);
        webView.setSystemUiVisibility(
                View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
                        | View.SYSTEM_UI_FLAG_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_FULLSCREEN
                        | View.SYSTEM_UI_FLAG_LAYOUT_HIDE_NAVIGATION
                        | View.SYSTEM_UI_FLAG_LAYOUT_STABLE);
    }

    @Override
    protected void onResume() {
        super.onResume();
        if (fullscreenOn) applyImmersive();
        if (webView != null) webView.onResume();
    }

    @Override
    protected void onPause() {
        if (webView != null) webView.onPause();
        super.onPause();
    }

    @Override
    protected void onSaveInstanceState(Bundle outState) {
        if (webView != null) webView.saveState(outState);
        super.onSaveInstanceState(outState);
    }

    @Override
    protected void onDestroy() {
        try { if (wakeLock != null && wakeLock.isHeld()) wakeLock.release(); } catch (Exception ignored) {}
        try { if (dlWakeLock != null && dlWakeLock.isHeld()) dlWakeLock.release(); } catch (Exception ignored) {}
        try { if (notifier != null) notifier.release(); } catch (Exception ignored) {}
        try { if (localPlayer != null) { localPlayer.release(); localPlayer = null; } } catch (Exception ignored) {}
        try { if (wifiLock != null && wifiLock.isHeld()) wifiLock.release(); } catch (Exception ignored) {}
        if (webView != null) {
            webView.removeJavascriptInterface("NativeBridge");
            webView.loadUrl("about:blank");
            webView.destroy();
            webView = null;
        }
        super.onDestroy();
    }
}
```

### `android/app/src/main/java/com/phonebox/hub/MediaNotifier.java`

```java
package com.phonebox.hub;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Color;
import android.media.MediaMetadata;
import android.media.session.MediaSession;
import android.media.session.PlaybackState;
import android.os.Build;

import java.io.File;
import java.io.FileInputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.net.URLDecoder;

/**
 * Notificación multimedia persistente (equivalente Android del Now Playing de
 * iOS): carátula, metadatos, seekbar y controles anterior/play-pause/siguiente
 * en la pantalla de bloqueo y en el panel de notificaciones, con comandos que
 * vuelven al JS (window.__mediaCommand) para reutilizar toda la lógica.
 */
final class MediaNotifier {

    private static final String CHANNEL_ID = "mus_playback";
    private static final String ACTION_CMD = "com.phonebox.hub.MEDIA_CMD";
    private static final int NOTIF_ID = 1001;

    private final MainActivity activity;
    private final NotificationManager nm;
    private final MediaSession session;
    private final BroadcastReceiver receiver;
    private String lastCoverUrl = "";
    private Bitmap lastCover = null;
    private int seq = 0;

    MediaNotifier(final MainActivity a) {
        this.activity = a;
        nm = (NotificationManager) a.getSystemService(Context.NOTIFICATION_SERVICE);
        if (Build.VERSION.SDK_INT >= 26 && nm != null) {
            NotificationChannel ch = new NotificationChannel(CHANNEL_ID, "Reproducción", NotificationManager.IMPORTANCE_LOW);
            ch.setDescription("Controles de reproducción de mus");
            ch.setLockscreenVisibility(Notification.VISIBILITY_PUBLIC);
            ch.setShowBadge(false);
            nm.createNotificationChannel(ch);
        }
        session = new MediaSession(a, "mus");
        session.setCallback(new MediaSession.Callback() {
            @Override public void onPlay() { a.execMediaCommand("play"); }
            @Override public void onPause() { a.execMediaCommand("pause"); }
            @Override public void onSkipToNext() { a.execMediaCommand("next"); }
            @Override public void onSkipToPrevious() { a.execMediaCommand("prev"); }
            @Override public void onSeekTo(long pos) { a.execMediaCommand("seek:" + pos); }
        });
        session.setActive(false);
        receiver = new BroadcastReceiver() {
            @Override public void onReceive(Context ctx, Intent intent) {
                String cmd = intent.getStringExtra("cmd");
                if (cmd != null) a.execMediaCommand(cmd);
            }
        };
        IntentFilter f = new IntentFilter(ACTION_CMD);
        if (Build.VERSION.SDK_INT >= 33) a.registerReceiver(receiver, f, Context.RECEIVER_NOT_EXPORTED);
        else a.registerReceiver(receiver, f);
    }

    synchronized void update(final String title, final String artist, final String coverUrl,
                             final long durMs, final boolean playing, final long posMs, final String colorHex) {
        final int mySeq = ++seq;
        new Thread(new Runnable() {
            @Override public void run() {
                Bitmap bmp = lastCover;
                if (coverUrl != null && !coverUrl.equals(lastCoverUrl)) {
                    bmp = loadCover(coverUrl);
                    synchronized (MediaNotifier.this) {
                        if (mySeq == seq) { lastCoverUrl = coverUrl; lastCover = bmp; }
                    }
                }
                final Bitmap fBmp = bmp;
                activity.runOnUiThread(new Runnable() {
                    @Override public void run() {
                        synchronized (MediaNotifier.this) { if (mySeq != seq) return; }
                        post(title, artist, fBmp, durMs, playing, posMs, colorHex);
                    }
                });
            }
        }).start();
    }

    private void post(String title, String artist, Bitmap bmp, long durMs, boolean playing, long posMs, String colorHex) {
        try {
            session.setActive(true);
            MediaMetadata.Builder mb = new MediaMetadata.Builder()
                    .putString(MediaMetadata.METADATA_KEY_TITLE, title)
                    .putString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE, title)
                    .putString(MediaMetadata.METADATA_KEY_ARTIST, artist)
                    .putString(MediaMetadata.METADATA_KEY_DISPLAY_SUBTITLE, artist);
            if (durMs > 0) mb.putLong(MediaMetadata.METADATA_KEY_DURATION, durMs);
            if (bmp != null) mb.putBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART, bmp);
            session.setMetadata(mb.build());
            long actions = PlaybackState.ACTION_PLAY | PlaybackState.ACTION_PAUSE | PlaybackState.ACTION_PLAY_PAUSE
                    | PlaybackState.ACTION_SKIP_TO_NEXT | PlaybackState.ACTION_SKIP_TO_PREVIOUS | PlaybackState.ACTION_SEEK_TO;
            session.setPlaybackState(new PlaybackState.Builder()
                    .setState(playing ? PlaybackState.STATE_PLAYING : PlaybackState.STATE_PAUSED,
                            Math.max(0, posMs), playing ? 1.0f : 0f)
                    .setActions(actions)
                    .build());

            Notification.Builder nb = Build.VERSION.SDK_INT >= 26
                    ? new Notification.Builder(activity, CHANNEL_ID)
                    : new Notification.Builder(activity);
            nb.setContentTitle(title)
                    .setContentText(artist)
                    .setSubText("mus")
                    .setSmallIcon(R.drawable.ic_stat_mus)
                    .setVisibility(Notification.VISIBILITY_PUBLIC)
                    .setShowWhen(false)
                    .setOnlyAlertOnce(true)
                    .setOngoing(true)
                    .setStyle(new Notification.MediaStyle()
                            .setMediaSession(session.getSessionToken())
                            .setShowActionsInCompactView(0, 1, 2))
                    .addAction(android.R.drawable.ic_media_previous, "Anterior", cmdIntent("prev", 10))
                    .addAction(playing ? android.R.drawable.ic_media_pause : android.R.drawable.ic_media_play,
                            playing ? "Pausar" : "Reproducir", cmdIntent(playing ? "pause" : "play", 11))
                    .addAction(android.R.drawable.ic_media_next, "Siguiente", cmdIntent("next", 12));
            if (bmp != null) nb.setLargeIcon(bmp);
            if (colorHex != null && colorHex.startsWith("#")) {
                try {
                    nb.setColor(Color.parseColor(colorHex));
                    nb.setColorized(true);
                } catch (Exception ignored) {
                }
            }
            Intent open = new Intent(activity, MainActivity.class);
            open.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP);
            nb.setContentIntent(PendingIntent.getActivity(activity, 0, open,
                    PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT));
            if (nm != null) nm.notify(NOTIF_ID, nb.build());
        } catch (Exception ignored) {
        }
    }

    private PendingIntent cmdIntent(String cmd, int req) {
        Intent i = new Intent(ACTION_CMD);
        i.setPackage(activity.getPackageName());
        i.putExtra("cmd", cmd);
        return PendingIntent.getBroadcast(activity, req, i,
                PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
    }

    private Bitmap loadCover(String url) {
        try {
            InputStream in;
            if (url.startsWith("http")) {
                HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
                c.setConnectTimeout(10000);
                c.setReadTimeout(15000);
                c.setRequestProperty("User-Agent", "mus/1.0 Android");
                if (c.getResponseCode() != 200) {
                    c.disconnect();
                    return null;
                }
                in = c.getInputStream();
            } else if (url.contains("/local/")) {
                String name = URLDecoder.decode(url.substring(url.indexOf("/local/") + 7), "UTF-8");
                if (name.contains("/") || name.contains("..")) return null;
                File f = new File(activity.musDir(), name);
                if (!f.exists()) return null;
                in = new FileInputStream(f);
            } else {
                return null;
            }
            Bitmap b = BitmapFactory.decodeStream(in);
            in.close();
            if (b != null) {
                int w = b.getWidth(), h = b.getHeight();
                float s = Math.min(1f, 512f / Math.max(w, h));
                if (s < 1f) b = Bitmap.createScaledBitmap(b, Math.max(1, (int) (w * s)), Math.max(1, (int) (h * s)), true);
            }
            return b;
        } catch (Exception e) {
            return null;
        }
    }

    synchronized void clear() {
        seq++;
        try { if (nm != null) nm.cancel(NOTIF_ID); } catch (Exception ignored) {}
        try { session.setActive(false); } catch (Exception ignored) {}
    }

    /** Para MusService.onTaskRemoved: cancela la notificación sin instancia viva. */
    static void cancelNotification(Context ctx) {
        try {
            NotificationManager nm = (NotificationManager) ctx.getSystemService(Context.NOTIFICATION_SERVICE);
            if (nm != null) nm.cancel(NOTIF_ID);
        } catch (Exception ignored) {
        }
    }

    void release() {
        try { activity.unregisterReceiver(receiver); } catch (Exception ignored) {}
        try { session.release(); } catch (Exception ignored) {}
        try { if (nm != null) nm.cancel(NOTIF_ID); } catch (Exception ignored) {}
    }
}
```

### `android/app/src/main/java/com/phonebox/hub/Innertube.java`

```java
package com.phonebox.hub;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/**
 * Mini-cliente Innertube (experimental) para resolver el audio de un vídeo de
 * YouTube y descargarlo. Clave: sin `visitorData` YouTube responde
 * LOGIN_REQUIRED ("confirm you're not a bot") o URLs que dan 403 al leerlas;
 * el id se acuña desde https://www.youtube.com/sw.js_data y viaja en la
 * cabecera X-Goog-Visitor-Id y en context.client.visitorData.
 *
 * Clientes rotados (de más a menos fiable para URLs directas sin firma):
 * VISIONOS (NewPipe lo usa por defecto: URLs planas), ANDROID_VR, TVHTML5.
 */
final class Innertube {

    private static final String API_KEY = "[CLAVE INNERTUBE: restringir/rotar en Google Cloud]";
    private static final String WEB_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36";
    private static final Pattern VISITOR_RE = Pattern.compile("Cg[A-Za-z0-9_%-]{40,}");

    private static String visitorData;

    static final class AudioTrack {
        String url;
        String mime;
        long bitrate;
        final Map<String, String> headers = new HashMap<>();
    }

    private static final class Cfg {
        final String name, version, ua, origin;
        final int num;
        final Map<String, String> fields = new HashMap<>();

        Cfg(String name, String version, String ua, int num, String origin) {
            this.name = name;
            this.version = version;
            this.ua = ua;
            this.num = num;
            this.origin = origin;
        }

        Cfg f(String k, String v) { fields.put(k, v); return this; }
    }

    private static final Cfg[] CLIENTS = {
            new Cfg("VISIONOS", "1.02",
                    "com.google.ios.youtube/19.29.1 (iPhone16,2; U; CPU iOS 18_0 like Mac OS X;)", 6, null)
                    .f("deviceMake", "Apple").f("deviceModel", "Apple Vision Pro")
                    .f("osName", "visionOS").f("osVersion", "2.0").f("platform", "MOBILE"),
            new Cfg("ANDROID_VR", "1.65.10",
                    "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip", 28, null)
                    .f("deviceMake", "Oculus").f("deviceModel", "Quest 3")
                    .f("osName", "Android").f("osVersion", "12L").f("androidSdkVersion", "32"),
            new Cfg("TVHTML5", "7.20260707.07.00",
                    "Mozilla/5.0(SMART-TV; Linux; Tizen 4.0.0.2) AppleWebkit/605.1.15 (KHTML, like Gecko) SamsungBrowser/9.2 TV Safari/605.1.15", 7,
                    "https://www.youtube.com")
                    .f("deviceMake", "Samsung").f("deviceModel", "SMART.TV")
                    .f("osName", "Tizen").f("osVersion", "4.0").f("platform", "TV"),
    };

    static synchronized String ensureVisitorData() throws Exception {
        if (visitorData != null) return visitorData;
        Map<String, String> headers = new HashMap<>();
        headers.put("User-Agent", WEB_UA);
        String body = httpGet("https://www.youtube.com/sw.js_data", headers);
        int sObj = body.indexOf('{');
        int sArr = body.indexOf('[');
        int s = (sArr >= 0 && (sObj < 0 || sArr < sObj)) ? sArr : sObj;
        if (s < 0) throw new Exception("sw.js_data sin JSON");
        Object root = new org.json.JSONTokener(body.substring(s)).nextValue();
        String vd = findVisitorData(root);
        if (vd == null) throw new Exception("visitorData no encontrado en sw.js_data");
        visitorData = vd;
        return vd;
    }

    private static String findVisitorData(Object el) {
        if (el instanceof JSONArray) {
            JSONArray a = (JSONArray) el;
            for (int i = 0; i < a.length(); i++) {
                String r = findVisitorData(a.opt(i));
                if (r != null) return r;
            }
        } else if (el instanceof JSONObject) {
            JSONObject o = (JSONObject) el;
            java.util.Iterator<String> it = o.keys();
            while (it.hasNext()) {
                String r = findVisitorData(o.opt(it.next()));
                if (r != null) return r;
            }
        } else if (el instanceof String) {
            String v = (String) el;
            if (VISITOR_RE.matcher(v).matches()) return v;
        }
        return null;
    }

    static AudioTrack resolveAudio(String videoId) throws Exception {
        Exception last = null;
        for (int attempt = 0; attempt < 2; attempt++) {
        String vd = ensureVisitorData();
        for (Cfg c : CLIENTS) {
            try {
                JSONObject client = new JSONObject();
                client.put("clientName", c.name);
                client.put("clientVersion", c.version);
                for (Map.Entry<String, String> e : c.fields.entrySet()) client.put(e.getKey(), e.getValue());
                client.put("hl", "en");
                client.put("gl", "US");
                if (vd != null) client.put("visitorData", vd);
                JSONObject ctx = new JSONObject();
                ctx.put("client", client);
                JSONObject body = new JSONObject();
                body.put("context", ctx);
                body.put("videoId", videoId);
                JSONObject pbc = new JSONObject();
                JSONObject cbc = new JSONObject();
                cbc.put("vis", 0);
                pbc.put("contentPlaybackContext", cbc);
                body.put("playbackContext", pbc);
                body.put("racyCheckOk", true);
                body.put("contentCheckOk", true);

                Map<String, String> headers = new HashMap<>();
                headers.put("Content-Type", "application/json");
                headers.put("User-Agent", c.ua);
                headers.put("X-YouTube-Client-Name", String.valueOf(c.num));
                headers.put("X-YouTube-Client-Version", c.version);
                if (vd != null) headers.put("X-Goog-Visitor-Id", vd);
                if (c.origin != null) {
                    headers.put("Origin", c.origin);
                    headers.put("Referer", c.origin + "/");
                }

                String resp = httpPost("https://www.youtube.com/youtubei/v1/player?key=" + API_KEY + "&prettyPrint=false",
                        body.toString(), headers);
                JSONObject d = new JSONObject(resp);
                JSONObject ps = d.optJSONObject("playabilityStatus");
                String status = ps == null ? "" : ps.optString("status", "");
                if (!"OK".equals(status)) {
                    last = new Exception(c.name + ": " + status + " " + (ps == null ? "" : ps.optString("reason", "")));
                    continue;
                }
                JSONObject sd = d.optJSONObject("streamingData");
                JSONArray fmts = sd == null ? null : sd.optJSONArray("adaptiveFormats");
                AudioTrack best = null;
                if (fmts != null) {
                    for (int i = 0; i < fmts.length(); i++) {
                        JSONObject f = fmts.optJSONObject(i);
                        if (f == null) continue;
                        String mime = f.optString("mimeType", "");
                        String url = f.optString("url", "");
                        if (!mime.startsWith("audio/") || url.isEmpty()) continue;
                        AudioTrack t = new AudioTrack();
                        t.url = url;
                        t.mime = mime;
                        t.bitrate = f.optLong("bitrate", 0);
                        if (best == null || better(t, best)) best = t;
                    }
                }
                if (best != null) {
                    best.headers.put("User-Agent", c.ua);
                    if (c.origin != null) {
                        best.headers.put("Origin", c.origin);
                        best.headers.put("Referer", c.origin + "/");
                    }
                    return best;
                }
                last = new Exception(c.name + ": sin URLs de audio directas");
            } catch (Exception e) {
                last = e;
            }
        }
        if (attempt == 0) visitorData = null;
        }
        throw last != null ? last : new Exception("ningún cliente Innertube respondió");
    }

    /** Prefiere AAC/mp4 hasta ~192 kbps; si no, el de mayor bitrate. */
    private static boolean better(AudioTrack a, AudioTrack b) {
        boolean aMp4 = a.mime.contains("mp4");
        boolean bMp4 = b.mime.contains("mp4");
        if (aMp4 != bMp4) return aMp4;
        if (aMp4) {
            boolean aOk = a.bitrate <= 200000, bOk = b.bitrate <= 200000;
            if (aOk != bOk) return aOk;
        }
        return a.bitrate > b.bitrate;
    }

    static void download(AudioTrack t, File out) throws Exception {
        final int CHUNK = 1024 * 1024;
        long written = 0;
        boolean first = true;
        while (true) {
            HttpURLConnection c = (HttpURLConnection) new URL(t.url).openConnection();
            c.setInstanceFollowRedirects(true);
            c.setConnectTimeout(20000);
            c.setReadTimeout(60000);
            for (Map.Entry<String, String> e : t.headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
            c.setRequestProperty("Range", "bytes=" + written + "-" + (written + CHUNK - 1));
            int code = c.getResponseCode();
            if (code == 416) break;
            if (code != 200 && code != 206) throw new Exception("HTTP " + code + " al descargar");
            InputStream in = c.getInputStream();
            OutputStream fos = new FileOutputStream(out, written > 0);
            byte[] buf = new byte[16384];
            int n;
            long chunkBytes = 0;
            while ((n = in.read(buf)) > 0) {
                fos.write(buf, 0, n);
                chunkBytes += n;
            }
            fos.close();
            in.close();
            c.disconnect();
            written += chunkBytes;
            if (code == 200) break; // el servidor ignoró Range: ya vino entero
            first = false;
            if (chunkBytes < CHUNK) break;
        }
        if (written == 0) throw new Exception("descarga vacía");
    }

    private static String httpGet(String url, Map<String, String> headers) throws Exception {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setConnectTimeout(15000);
        c.setReadTimeout(30000);
        for (Map.Entry<String, String> e : headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
        int code = c.getResponseCode();
        String body = readAll(code >= 200 && code < 300 ? c.getInputStream() : c.getErrorStream());
        c.disconnect();
        if (code < 200 || code >= 300) throw new Exception("HTTP " + code + " en " + url);
        return body;
    }

    private static String httpPost(String url, String json, Map<String, String> headers) throws Exception {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        c.setRequestMethod("POST");
        c.setDoOutput(true);
        c.setConnectTimeout(15000);
        c.setReadTimeout(30000);
        for (Map.Entry<String, String> e : headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
        OutputStream os = c.getOutputStream();
        os.write(json.getBytes(StandardCharsets.UTF_8));
        os.close();
        int code = c.getResponseCode();
        String body = readAll(code >= 200 && code < 300 ? c.getInputStream() : c.getErrorStream());
        c.disconnect();
        if (code < 200 || code >= 300) throw new Exception("HTTP " + code + " en player");
        return body;
    }

    private static String readAll(InputStream in) throws Exception {
        if (in == null) return "";
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        while ((n = in.read(buf)) > 0) bos.write(buf, 0, n);
        in.close();
        return bos.toString("UTF-8");
    }

    static String extForMime(String mime) {
        if (mime != null && mime.contains("webm")) return ".webm";
        if (mime != null && mime.contains("mpeg")) return ".mp3";
        if (mime != null && mime.contains("ogg")) return ".ogg";
        return ".m4a";
    }

    // Lista de clientes probada, por si se quiere depurar (no usada en runtime)
    static List<String> clientNames() {
        List<String> out = new ArrayList<>();
        for (Cfg c : CLIENTS) out.add(c.name);
        return out;
    }
}
```

### `android/app/src/main/java/com/phonebox/hub/MusService.java`

```java
package com.phonebox.hub;

import android.app.Service;
import android.content.Intent;
import android.os.IBinder;

/**
 * Micro-servicio centinela: su único trabajo es recibir onTaskRemoved cuando
 * el usuario barre la app de recientes y cerrar TODO (notificación fuera y
 * proceso muerto). La Activity de Android no tiene onTaskRemoved; Service sí.
 * Irse con Home no pasa por aquí: la música y la notificación siguen, como debe ser.
 */
public class MusService extends Service {

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        return START_NOT_STICKY;
    }

    @Override
    public void onTaskRemoved(Intent rootIntent) {
        try { MediaNotifier.cancelNotification(this); } catch (Exception ignored) {}
        stopSelf();
        android.os.Process.killProcess(android.os.Process.myPid());
    }

    @Override
    public IBinder onBind(Intent intent) {
        return null;
    }
}
```

### `android/app/src/main/AndroidManifest.xml`

```xml
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android">

    <uses-permission android:name="android.permission.INTERNET" />
    <uses-permission android:name="android.permission.ACCESS_NETWORK_STATE" />
    <uses-permission android:name="android.permission.WAKE_LOCK" />
    <uses-permission android:name="android.permission.ACCESS_WIFI_STATE" />

    <!-- Instalable en Fire TV (sin pantalla táctil) y en móviles -->
    <uses-feature android:name="android.software.leanback" android:required="false" />
    <uses-feature android:name="android.hardware.touchscreen" android:required="false" />

    <application
        android:allowBackup="true"
        android:banner="@drawable/banner"
        android:icon="@mipmap/ic_launcher"
        android:label="mus"
        android:supportsRtl="true"
        android:theme="@style/Theme.Mus"
        android:usesCleartextTraffic="false">

        <service
            android:name=".MusService"
            android:exported="false" />

        <activity
            android:name=".MainActivity"
            android:configChanges="keyboardHidden|orientation|screenSize|smallestScreenSize|screenLayout"
            android:exported="true"
            android:label="mus"
            android:launchMode="singleTask"
            android:screenOrientation="sensorLandscape">

            <!-- Launcher normal (móvil) y de TV (Fire TV / Android TV) -->
            <intent-filter>
                <action android:name="android.intent.action.MAIN" />
                <category android:name="android.intent.category.LAUNCHER" />
                <category android:name="android.intent.category.LEANBACK_LAUNCHER" />
            </intent-filter>

            <!-- Retorno de OAuth si el login termina en el navegador: phoneboxhub://callback?code=... -->
            <intent-filter android:label="mus">
                <action android:name="android.intent.action.VIEW" />
                <category android:name="android.intent.category.DEFAULT" />
                <category android:name="android.intent.category.BROWSABLE" />
                <data android:scheme="phoneboxhub" android:host="callback" />
            </intent-filter>
        </activity>
    </application>
</manifest>
```

### `android/app/build.gradle`

```gradle
plugins {
    id 'com.android.application'
}

android {
    namespace 'com.phonebox.hub'
    compileSdk 35

    defaultConfig {
        applicationId 'com.phonebox.hub'
        minSdk 25
        targetSdk 34
        versionCode 1
        versionName '1.0'
    }

    buildTypes {
        release {
            minifyEnabled false
        }
    }
    compileOptions {
        sourceCompatibility JavaVersion.VERSION_17
        targetCompatibility JavaVersion.VERSION_17
    }
}

// Copia ../index.html (la raíz del proyecto) a assets antes de empaquetar.
tasks.register('syncWeb', Copy) {
    from rootProject.file('../index.html')
    into 'src/main/assets'
}
tasks.matching { it.name.startsWith('merge') && it.name.endsWith('Assets') }.configureEach {
    dependsOn 'syncWeb'
}
```

### `android/build.gradle`

```gradle
plugins {
    id 'com.android.application' version '9.5.3' apply false
}
```

### `android/settings.gradle`

```gradle
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = 'phonebox-hub'
include ':app'
```

