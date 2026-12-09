# Audio online en iOS — registro de fallos y correcciones

> Si vuelve un fallo de reproducción, empieza por aquí: síntoma → causa raíz →
> corrección (commit) → qué NO revertir. Al final, cómo diagnosticar en el iPhone.

## 1. “Suena ~1 segundo y se pausa; al despausar no se escucha” (primer plano)

**Estado: CORREGIDO y verificado en el iPhone (commit `c5a2b72`).**

### Causas raíz (dos, encadenadas)

1. **El reproductor silencioso de keepAlive arrancaba con la canción.**
   Al sonar el primer título, `setMediaInfo` llamaba a `setKeepAlive(true)` →
   `keepAlivePlayer.play()` (un `AVQueuePlayer` con WAV de silencio en bucle).
   Arrancar un segundo `AVPlayer` interrumpe la sesión de audio del WKWebView
   y WebKit pausa su HTML5 audio: se oía ~1 s (lo que tardaba en llegar el
   título) y se pausaba.
2. **Reanudar no desbloqueaba el elemento del SDK.**
   El botón play mandaba el `PUT /me/player/play` por API sin esperar a que
   `activateElement()` confirmara. El comando llegaba al SDK antes de la
   activación, iOS bloqueaba el `play()` y el servidor creía que sonaba
   (metadatos/progreso visibles) sin audio. Agravantes: el handler de
   `autoplay_failed` tampoco encadenaba activación→`resume()`, y el primer
   `playback_error` se ignoraba en silencio (`__pbErrCount < 2 → return`).

### Correcciones (`c5a2b72`)

- Swift: `setKeepAlive(true)` **no reproduce el looper en primer plano**
  (`applicationState == .active` → `pause()`); solo suena al
  bloquear/pasar a segundo plano. Quitadas las llamadas directas a
  `keepAlivePlayer?.play()` en primer plano (`willEnterForeground`,
  fin de interrupción, reset de media services).
- JS: reanudar en local encadena `activateElement().then(() => sdkPlayer.resume())`
  antes del play por API; el mismo encadenado en `autoplay_failed` y en el
  primer `playback_error` (con throttle de 5 s). Margen de activación al
  lanzar canciones: 800 ms → 2.5 s (`playTrackSmart`, `playDJ`).

### Reglas que NO se deben revertir

- Nunca arrancar un `AVPlayer` nuevo mientras el SDK de Spotify está sonando
  dentro del WKWebView: interrumpe a WebKit y pausa el SDK.
- Toda reanudación en el dispositivo local: primero `activateElement()`,
  después `resume()` (o el play por API). Nunca al revés ni en paralelo.

## 2. Pausa al bloquear / pasar a segundo plano

**Estado: en curso.** Con el arreglo de §1, en primer plano funciona todo;
al bloquear, la música se pausa y la Lock Screen queda inútil.

### Hipótesis (a verificar en el iPhone)

Al bloquear, `willResignActive` arranca el looper (`LocalPlayer.swift`) en ese
instante — el mismo gesto que causaba la pausa en primer plano, ahora en el
bloqueo. Experimento aplicado: **pre-arrancar el looper en `init`** (al lanzar
la app, antes de que exista audio del SDK) para que bloquear no arranque nada
nuevo; el heartbeat de 2 s solo reintenta en segundo plano.

**Resultado de ese experimento:** la Lock Screen ya muestra nuestra sesión
(título/arte), pero la música se sigue pausando al bloquear y los controles
del Lock no responden. Dos hallazgos:

1. **Los controles del Lock estaban encolados por diseño.**
   `execMediaCommand` (`WebShell.swift`) encolaba todo comando si la app no
   estaba activa y solo lo entregaba al volver a primer plano: desde el Lock
   no se ejecutaba nada nunca. Corregido: se intenta `evaluateJavaScript`
   también en segundo plano y solo se encola si WebKit responde error.
2. **Primacía iOS 27 sin player real.** Nuestro `MediaSession` no tiene
   ningún player detrás cuando suena el SDK (el audio vive en WebKit): al
   bloquear, el sistema puede suspender a la sesión no primaria (la de
   WebKit, que sí suena) y pausar el audio, mientras la nuestra solo pinta
   la interfaz. Experimento en curso: **no reclamar `SystemPrimary`**
   mientras `webPlaying` (solo `ApplicationPrimary`), dejando que la sesión
   de WebKit sea la primaria del sistema en segundo plano — su audio y sus
   controles del Lock funcionan nativos, a costa de una Lock Screen menos
   “nuestra” para el online. Si funciona, el arte extendido se restaura por
   la vía que no desplace a WebKit (p. ej. metadatos `navigator.mediaSession`
   del propio WebKit, que el JS ya publica en `pushMedia`).

**Resultado:** controles del Lock funcionando, pero el audio se sigue
pausando al apagar la pantalla / pasar a segundo plano. Experimento siguiente:
quitar las dos interferencias restantes mientras suena el SDK web — (a) el
looper ya no se reinicia *nunca* mientras `webPlaying` (tampoco al bloquear;
solo sigue sonando si sobrevivió desde el pre-arranque de `init`), y (b)
ninguna reclamación de primacía iOS 27 (ni `ApplicationPrimary`) mientras
`webPlaying`, para que la sesión de WebKit sea la única candidata del sistema
en segundo plano. Si aun así se pausa, la causa ya no está en nuestros
arranques: quedaría la suspensión del WebContent del iframe del SDK, y la
salida sería un elemento de audio propio en la página principal manteniendo
vivo el proceso (o aceptar la sesión de WebKit tal cual viene).

**Resultado:** audio en bloqueo y controles del Lock funcionando. La Lock
Screen muestra la sesión de WebKit (“Spotify Embedded Player”, sin carátula)
para el online. Experimento siguiente: publicar los metadatos por el centro
clásico (`MPNowPlayingInfoCenter.default()`: título, artista, carátula y
arte animado extendido de `classicNowPlayingInfo()`) **sin** sesión ni
primacía nuestras, para vestir esa Lock Screen sin desplazar a WebKit.
Detalle de guarda: la primacía se bloquea por *fuente* (`currentFile`
vacío = web), no por “está sonando ahora” — si no, pausar un tema web y
bloquear reclamaría la primaria con el WebView en pausa.

**Resultado intermedio:** escribir solo el centro clásico por defecto no
pinta nada — iOS 27 muestra el centro de la sesión primaria (la de WebKit).
Experimento siguiente: sesión **clásica** propia ligada al player del looper
(que sí está sonando, a diferencia de la sesión del framework) publicando ahí
título/artista/carátula/arte animado, con sus comandos remotos registrados.
Riesgo conocido: si esa sesión desplaza a WebKit y vuelve la pausa en
bloqueo, revertirla y usar en su lugar un elemento de audio propio en la
página principal (alimenta la metadata de la propia sesión de WebKit:
`navigator.mediaSession` ya se publica en `pushMedia`). El debug incluye
`cs=` (sesión clásica activa) para discriminar.

**Resultado:** la sesión clásica tampoco llega a pintarse (el Lock sigue
mostrando “Spotify Embedded Player” en 27.2.1). Plan B aplicado: elemento
de audio propio en la página principal (`ensureSilentLoop` en el JS: bucle
de silencio `keepalive.wav` del servidor local, volumen ~0 sin `muted`,
arrancado en el gesto antes del play del SDK) para que la sesión de WebKit
sea la de esta página y tome la metadata de `pushMedia` (título/artista/
carátula), con handlers `mediaSession` (play/pause/prev/next → `__mediaCommand`)
para que los controles del Lock sigan mandando. Mismo WebContent: no debe
interrumpir al SDK como hacía un `AVPlayer`. Pendiente en el iPhone: que
pinte, que el audio siga en bloqueo y que los controles respondan.

**Resultado:** la sesión de la página ya pinta título/artista/carátula/
duración y los controles funcionan en bloqueo, pero la carátula no se
expande (es la imagen cuadrada de la metadata). Experimento siguiente:
ofrecer además el JPEG vertical 720×960 con fade extendido
(`art-<hash>_tall.jpg`, primer fotograma del clip 3:4 generado por Swift y
servido por el servidor local; el JS replica el djb2 de `stableHash` y
sondea el fichero antes de añadirlo al artwork). IPA anterior respaldado
como `mus-unsigned-planB-funciona.ipa` por si hubiera regresión.

Si aun así se pausa: revisar `keep=` en el debug (`Now Playing iOS`):
`keep=2` = looper sonando, `keep=0` = pausado, `keep=1` = esperando; y si la
pausa es al instante de bloquear o tras unos segundos (separa suspensión del
sistema de un arranque superpuesto).

## 3. Contexto (para no re-investigar lo ya descartado)

- La app se sirve desde `http://127.0.0.1:8787` (`LocalServer.swift`): bajo
  `musapp://` WKWebView no garantiza contexto seguro y el SDK quedaba “a medias”.
  El puerto es fijo para conservar origen/localStorage; la migración de
  `musapp://` se hace una sola vez (`migrate.html` + `musMigratedStorage`).
- El puente y la navegación aceptan **dos** orígenes (`musapp://app` y el local);
  un guard solo-`musapp` deja la página fuera del WebView y el puente muerto.
- Login: `redirect_uri = mus://callback` debe estar registrado **exacto** (sin
  barra final) en el dashboard de la app con Client ID `21bba…`; si no, Spotify
  responde “Redirect URI not matching configuration” sin llegar a consentir.
- El SDK en iOS se carga del CDN (la copia local mismo-origen es solo Android).

## 4. Si vuelve a fallar: diagnóstico en el iPhone

1. Reproduce el fallo (primer plano / bloqueo, según el caso).
2. Panel de diagnóstico (⚙ / dispositivos): anota **“Último error SDK”**,
   **“Now Playing iOS”** (categoría, primaria, estado del keepAlive) y
   **“Reproductor local”**.
3. 5 toques en la carátula: el recuadro inferior registra eventos del SDK
   (`play`/`PAUSA pos=…`, `autoplay_failed`, `playback_error …`).
4. Di qué estaba haciendo la app cuando pausó: primer plano, bloqueo al
   instante, o tras unos segundos bloqueado (eso separa arranque-superpuesto
   de suspensión del sistema).
