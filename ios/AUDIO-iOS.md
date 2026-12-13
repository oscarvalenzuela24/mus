# Audio online en iOS — registro de fallos y correcciones

> Si vuelve un fallo de reproducción, empieza por aquí: síntoma → causa raíz →
> corrección (commit) → qué NO revertir. Al final, cómo diagnosticar en el iPhone.

## 0. Estado completo (resumen de todo, actualizado a `1de9cb9`)

**Qué es mus**: reproductor Spotify Premium propio para iOS (web en
WKWebView servida desde `http://127.0.0.1:8787`, shell Swift). Objetivo:
sin crashes, audio online/offline estable en primer plano y bloqueo,
Lock Screen inmersiva y bien comunicada, portadas extendidas de calidad
(modo A entera / modo B pantalla completa inteligente), playlists estilo
Spotify con descarga agrupada y uso offline. Alcance: solo iOS
(iPhone 16e, iOS 27.2.1, UDID `00008140-000659290102801C`).

**IPA vigente**: `~/Descargas/mus-unsigned.ipa` (771 KB, sha256
`800fbce4…`, commit `1de9cb9`, CI `xcode-27` verde). Respaldos:
`mus-unsigned-4059-actual.ipa` (pre-experimento, sha `405993b7…`),
`mus-unsigned-preofflinefix.ipa`, `mus-unsigned-planB-funciona.ipa`.
Snapshot de código completo: `~/Descargas/mus-ios-completo.md`
(regenerar tras cada commit; script `/tmp/opencode/gen_snapshot.py`).

**Verificado en dispositivo** (builds `8e6695f`/`209f492`):

- Sin el crash «suena 1 s y se pausa» (§1) y audio en bloqueo online
  con controles del Lock funcionando (§2).
- Pintura de título/artista/álbum/duración en el Lock online vía
  metadata JS; la sesión clásica y el centro por defecto no pintan
  en iOS 27 (§3).
- Modo de portada A/B elegible en la app y persistido; detección
  «brutal» en general según el usuario, con fallos en álbumes
  concretos (§7–§10).
- Playlists completas estilo Spotify; descarga agrupada por playlist
  (`dlmeta.pl`+`ord`); local-primero (con internet suenan las copias
  descargadas, salvo en sesión DJ); cola local por grupo offline (§6–§7).
- Lock online sin saltar a «Spotify Embedded Player» tras pausa,
  seek o cambio, con la carátula visible (fix de arbitraje WebKit +
  metadata sin churn) — incorporado en `2fd8a45`, visto por el usuario.
- Botones del Lock online: **prev/next** (los ±15 s se anulan a
  propósito; en iOS desplazan a los de salto) — decreto del usuario (§11).
- Offline: duraciones correctas (manda `meta.dur`) y extensión sin
  fantasma de texto ni hueco negro (§10).

**Aplicado y SIN probar aún por el usuario** (IPA `1de9cb9`, §12):

- Tall JPEG generable en background con renderer software; poda que
  protege lo precargado; sondeo del tall con backoff corto; posición
  fresca al bloquear; poll bloqueado 12 s.
- Aleatorio: historial de escucha para «anterior» en local; toggle
  online optimista con reintento tras 404.
- Hub pulido (solo CSS).
- **Regresión de reconocimiento reportada** (ver §13): el usuario aún no
  ha probado esta IPA, pero el reconocimiento empeoró respecto a la
  build `8e6695f` (la del «brutal»). Sospechosos ordenados en §13;
  ninguno corregido todavía a propósito, para no mezclar versiones
  sin su prueba.

**Decisiones de arquitectura que NO se revierten:**

- Origen seguro `http://127.0.0.1:8787` + migración única desde
  `musapp://`; sin contexto seguro no hay MediaSession/EME fiables.
- Online NO se reclama primacía nativa (ni `ApplicationPrimary` ni
  `SystemPrimary`): la sesión que pinta/controla online es la WebKit
  de la página principal; reclamarla pausa el audio al bloquear
  (medido). El experimento `00b25a1` quedó revertido (`7c020a5`).
- Extendido **animado** online: imposible sin romper el audio en
  bloqueo (exigiría `SystemPrimary`, que expulsa a WebKit). Online =
  estático (JPEG tall); animado solo para ficheros locales.
- Guardianes de fondo: elemento de silencio JS en la página
  (grande-invisible, gana el arbitraje WebKit) + looper `AVPlayer`
  pre-arrancado en `init` que **nunca** se reinicia mientras suena web.
- DJ anclado a Spotify: nunca YouTube en sesión DJ; letra en todas
  las canciones del DJ; sin karaoke (lag).
- Duración local: manda el metadato Spotify (`meta.dur`); el
  `item.duration` de AVFoundation (~2× en m4a de YouTube) solo como
  fallback sin metadato.

**Pendiente (sin aplicar):**

- Instalación sin caducidad de 7 días (LiveContainer/SideStore/
  AltStore con cuenta nueva): login de SideStore bloqueado upstream
  (anisette 404/503) y cuenta principal con `-20970`.
- Registro §5: bandera DJ de sesión explícita (B4), rescates por
  observación con guardas de frescura (B5), secuencia de fuentes de
  estado completa (B6, mitigada), limpieza por etapas de la sesión
  clásica del 27 y del looper nativo para web (B1/F3/F9),
  idempotencia por press-id en comandos (A6 parcial).
- Clave pública Innertube en código/historial: restringirla/rotarla
  es acción del usuario en Google Cloud.

**Bloqueado:** extendido animado online (por diseño del sistema);
runner `xcode-27` intermitente (reintentar `gh run rerun <id>
--failed`); instalación sin caducidad semanal (acción del usuario).

**Diagnóstico en el iPhone:** 5 toques sobre la carátula → panel dbg
inferior (eventos SDK); líneas «Último error SDK» / «Now Playing iOS»
(`primaria=`, `web=`, `keep=`, `cs=`) en el panel de dispositivos.
Comandos: `./scripts/sync-web.sh` tras editar `index.html`;
`./scripts/verify.sh all`.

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

## 5. Auditoría completa (5 frentes) — registro

Estado verificado en el iPhone (27.2.1): primer plano bien; bloqueo con
audio, controles y pintura estática (vía sesión WebKit de la página
principal + elemento de silencio JS); carátula sin expandirse; fallos
intermitentes al cambiar de música desde el Lock. Las 5 auditorías
(primacía/expansión, segundo plano, controles, sincronía JS, carátulas)
convergen en lo siguiente. Las líneas son del código al momento de auditar.

### Veredicto sobre la expansión

**Aceptar carátula estática para el online; animado solo para ficheros
locales.** Expandir de verdad exige arte animado (claves `...AnimatedArtwork`
clásicas o `AnimatedArtwork` del framework) en la sesión *primaria*, y para
el online la primaria es la de WebKit, cuya metadata JS no tiene claves
animadas. Todas las rutas nativas para ser primarios fueron medidas en el
dispositivo: framework (pausa el audio al bloquear), centro por defecto
(ignorado), sesión clásica ligada al looper (no pinta). El JPEG vertical
`tall` puede no estar llegando siquiera (ver A1) y, aun llegando, la
metadata estática no declara aspecto de ranura: WebKit reduce la lista a
una imagen y el sistema la recorta a la cuadrada. Experimento discriminador
pendiente y barato: arreglar A1, probar artwork *solo* tall y comprobar en
el servidor local si WebKit pidió el `_tall.jpg` (200) — si lo pidió y sigue
cuadrado, se borra el camino tall del online y no se invierte más ahí.

### Críticos (puertas de un solo sentido y comandos perdidos)

- **A1 · El sondeo del tall se bloquea para siempre.**
  `probeTallArt` deja `__tallProbing[cover]=1` sin borrar jamás
  (`index.html:2165-2175`); si el JPEG llega tras la ventana de ~10,8 s
  (la generación compite con el render de clips y puede tardar más),
  esa portada nunca vuelve a sondear en la vida de la página, y Swift no
  avisa al terminar (`LocalPlayer.swift:744-759`). El hash djb2 JS ≡ Swift
  está probado idéntico para URLs ASCII; el servidor local sirve bien.
  Fix: Swift empuja aviso al escribir el JPEG (patrón `__localNativeEnded`)
  + sondas sin techo mientras la portada sea la actual.
- **A2 · El elemento de silencio JS se pausa sin reinicio.**
  `pushMedia` sin título lo pausa (`index.html:3551`) y la rama con título
  nunca lo re-arranca: solo lo hacen gestos (`spotifyControl`, plays).
  Un estado vacío transitorio en segundo plano (204, retención de 4 s
  vencida por cadencia de poll de 20 s) mata al guardián del WebContent
  para siempre. Fix: re-arranque si hay título+playing al principio de
  `pushMedia` (antes del dedupe), en `__musForeground` y en `resume`;
  diferir la pausa en `!has` 15–30 s.
- **A3 · `claimAudioSession` puede robar la primaria con la web pausada.**
  La guarda mira `webPlaying` (falso en pausa), no la fuente
  (`LocalPlayer.swift:290,299,302-310`): en la rama categoría≠.playback
  llama `becomeActiveIfPossible` de la sesión clásica en cada publish.
  Es el discriminador `cs=` del debug. Fix: guarda por fuente en todo el
  camino de publicación (web ⇒ ni reclamar ni activar, sonando o pausada).
- **A4 · El looper nativo ya no puede recuperarse nunca (código muerto).**
  `setKeepAlive(true)` es no-op si el looper está pausado y suena web
  (`LocalPlayer.swift:489-496`); todos los remedios (timer 2 s, bloquear,
  media-services) heredan el no-op. El guardián real hoy es el elemento
  JS. Fix por etapas: primero borrar los remedios no-op; después, con
  matriz en dispositivo (bloqueo 10/30 min, interrupción, BT), retirar el
  looper nativo para web en un commit aparte.
- **A5 · Next/prev desde el Lock se pierden o se aplican al dispositivo
  equivocado.** Cadena: snapshot de dispositivo viejo (`index.html:2059`,
  poll en segundo plano de 15–30 s) → 404 → `on404` recupera *la misma
  pista* y nunca reintenta el salto (`index.html:2040,2010-2034`); si ya
  hay una recuperación en vuelo, el intención se descarta. Además el
  vaciado de cola al desbloquear ocurre *antes* de que la recuperación y
  el poll fresco terminen (`WebShell.swift:359-362`). Fix: revalidar
  dispositivo al ejecutar si la foto tiene >~5 s, reintentar la intención
  una vez tras recuperar (sin `device_id` de respaldo) y vaciar la cola
  solo tras un poll fresco.
- **A6 · La cola de comandos no tiene edad ni identidad.**
  `pendingMediaCmds` guarda strings pelados (`WebShell.swift:451,476-487`):
  un toggle/seek viejo se ejecuta al desbloquear contra el estado que
  haya entonces, y dos next encolados se vacían seguidos y el segundo lo
  come la guarda de 700 ms *en tiempo de ejecución*
  (`index.html:2062-2066`) — doble salto perfecto colapsa a uno; un
  salto duplicado por doble ruta llega tras la guarda y salta dos.
  Fix: tuplas `(cmd, seq, ts)` con TTL (~10 s), colapsar play/pause al
  último, guardar el conteo de next/prev; guarda de 700 ms sobre el
  timestamp del toque, no de la ejecución.

### Altos

- **B1 · Tres rutas de comandos sin árbitro.** Sesión WebKit (handlers JS),
  framework y centro clásico están registrados a la vez; cada publish
  (2 s) discute la primacía. Un mismo toque puede llegar dos veces o a
  rutas con semántica distinta (seek). Arquitectura objetivo: **una ruta
  por fuente** — web: solo WebKit; local: solo framework (27+) o solo
  clásico (<27), con seek nativo en `handleRemoteCommand` antes de
  retirar el clásico.
- **B2 · Play/pause absolutos implementados como toggle con estado
  optimista.** `__mediaCommand('play')` mira `M.playing` (puede ser el
  optimista de 6 s, `index.html:1101-1105,1462-1465`) y clic-a
  `$('play')`; si `M` está stale, el toque se descarta o se invierte.
  Fix: semántica absoluta idempotente en `spotifyControl('play'|'pause')`.
- **B3 · Seek desde el Lock (ruta WebKit) no existe.** Solo hay handlers
  play/pause/prev/next (`index.html:2149-2154`) pero sí se publica
  `setPositionState` (hay barra que no hace nada); el debounce de 250 ms
  en segundo plano se congela y al despertar aplica la posición a la
  pista que haya entonces, o `onState` lo cancela. Fix: handlers
  `seekto/seekbackward/seekforward`; sin debounce si está oculto; nº de
  secuencia para descartar seeks fuera de orden.
- **B4 · La bandera DJ parpadea por segmento.** `__musDJ` se recalcula en
  cada `onState` según fuente/ctx/artista (`index.html:1439-1441`):
  segmentos de música sin ctx lo ponen a false a mitad de sesión DJ y
  se rearman los rescates a YouTube. Fix: bandera de sesión explícita
  (solo la ponen playDJ/playContext DJ y la quitan las acciones
  explícitas no-DJ), persistida.
- **B5 · Rescates por reloj de pared tras suspensión.** `expectTrack`
  (poll y sdkWatch), detector de salto y `playback_error` miden edades
  con `Date.now()` pero solo se evalúan cuando el timer descongelado
  corre: el primer tick tras despertar dispara con edades enormes,
  en pausa y aunque otro dispositivo haya saltado. Fix: exigir
  observación en ≥2 polls frescos, `is_playing` y edad desde la primera
  *observación* del desajuste; `transportGen` capturado antes de los
  `await` y limpiado en todo `playBody`.
- **B6 · Cuatro fuentes de estado sin secuencia.** SDK state / sdkWatch
  (3 s) / poll / optimista se pisan sin marcas de tiempo
  (`index.html:2384-2391,2353-2374,1982,1462-1472`): respuestas viejas
  pisan estado fresco si pasó la ventana de 4 s; `sdkWatch` pone
  `localActive=true` con cualquier estado no nulo.
- **B7 · `pushMedia`: clave sin id de pista ni posición, épocas que
  churnean.** Remasters con mismo título/duración colisionan y nunca se
  publican; las correcciones de posición nunca llegan al Lock (clave sin
  pos, `index.html:3541`); `mediaEpoch++` del sondeo tall y de seeks
  reconstruye metadata con flicker. Fix: clave += id + bucket de
  posición (5 s), bandera tall explícita en vez de época.
- **B8 · Observadores de sesión que contradicen al JS.**
  Interrupción/ruta voltean `webPlaying` (contra el invariante declarado
  en `LocalPlayer.swift:55`): `LocalPlayer.swift:201-224`. `didEnterBackground`
  pausa el looper al instante si `webPlaying` es false transitorio
  (`:157`), puenteando la gracia de 30 s. Fix: que solo `setMediaInfo`
  voltee `webPlaying`; pausa diferida en background.
- **B9 · `eval` con éxito ≠ comando aplicado.** La cola solo se llena si
  `evaluateJavaScript` *responde* error; si el WebContent está suspendido
  y no responde, el toque ni se ejecuta ni se encola
  (`WebShell.swift:489-507`). Fix: marca de último callback OK; si está
  stale, encolar primero y deduplicar en JS por id de pulsación.

### Medios y bajos (selección)

- `claimAudioSession` toca la sesión compartida con web pausada/buffering
  (`setCategory` pisa el modo de WebKit): guarda por fuente con *force*
  solo para local/reset (`LocalPlayer.swift:281-311`).
- Publicar cada 2 s + generar clips MP4 con la app bloqueada quema
  presupuesto térmico (jetsam): saltar stats si firma igual, diferir
  clips en segundo plano (`LocalPlayer.swift:135-144,594-611,763-785`).
  Para web solo hace falta el JPEG tall; los clips solo sirven a local.
- `prefetchCover/prepareArtwork` no generan el tall (arranca en frío al
  sonar); `pruneArtworkCache` puede borrar `_tall.jpg` ya anunciado.
- `pollInFlight` sin watchdog: un fetch suspendido deja el poll en
  no-op de 3 s para siempre (`index.html:1943-1947`).
- Snapshot `sp_resume` solo se escribe en primer plano y vale 180 s:
  un jetsam en segundo plano pierde la reanudación.
- `isIdleTimerDisabled` con cuatro escritores; solo afecta a primer plano.
- Cinco observers sin token retenido; helpers de comandos remotos nunca
  se retiran; haptic también en comandos descartados.
- `musDjb2` diverge de Swift solo con no-ASCII (UTF-16 vs UTF-8):
  usar `TextEncoder` para ser exactos; URLs CDN no afectadas.

### Orden de arreglo recomendado (sin tocar lo verificado)

1. **A2 + B8-parte-segura**: auto-rearranque del elemento JS y pausa
   diferida en `!has`; quitar volteos de `webPlaying` en observadores.
2. **A3**: guarda por fuente en `claimAudioSession`/publish (incluido
   dejar de sincronizar el modelo del framework para web).
3. **A5+A6+B2+B3**: identidad/edad en comandos, revalidación de
   dispositivo y reintento tras 404, play/pause absolutos, handlers seek.
4. **B4+B5+B6+B7**: bandera DJ de sesión, rescates por observación,
   secuencia en fuentes de estado, clave de `pushMedia`.
5. **A1+tall-only**: aviso Swift→JS del JPEG listo y prueba
   discriminadora; si WebKit lo pide y no expande, retirar el camino tall.
6. **Limpieza por etapas**: sesión clásica del 27 fuera (tras seek nativo
   local), looper nativo fuera para web, clips solo para local — cada
   etapa con su matriz en dispositivo y el IPA bueno respaldado.

#### Parche externo aplicado sobre esta auditoría

Se aplicó `mus-ios-auditoria.patch` (38 hunks) con veredicto conservador:
**aplicados** A1 (aviso Swift→JS `__tallReady` + sondeo que se libera),
A2 (re-arranque del elemento en `pushMedia`/`__musForeground`, pausa
diferida 20 s), A3 (guarda por fuente en `claimAudioSession`, completada
aquí también en la entrada), B8 (interrupción/ruta ya no voltean
`webPlaying`), B3-parcial (handlers `seekto/seekbackward/seekforward` +
seek sin debounce oculto), watchdog de `pollInFlight` con generación,
servidor local que se revalida/revive (`ensureRunning`, `.waiting` cuenta
como vivo) con allowlist de Host, fin de background task de descargas con
lock end-once, `layers()` nil sin fallback estirado (+ preview de la
portada tal cual en vez de transparente), `push()` con dedupe,
`consumeCode` limpia también `state`, tokens de observers, liberación de
tareas del scheme handler, `musDjb2` UTF-8 exacto, `sanitize` `art_`,
cancelación que no recorre clientes, temporales de chunks, rama muerta
`/local/` del scheme handler fuera (la viva es `streamLocalFile`).
**Rechazados:** ticks del writer 1000→5000 y el rechazo JS de `state`
OAuth (redundante con el chequeo existente, riesgo en logins legítimos).
**Siguen pendientes (pasos 3–4 del orden):** A5/A6 (identidad/edad de
comandos y reintento tras 404), B1/B2/B4–B7/B9.

## 6. Modo de portada A/B y playlists completas

- **Modo de portada elegible en la app** (botón «Portada» en Inicio;
  `sp_artmode` = `entera`|`full`, puente `setArtMode`, persistido en
  `musArtFullBleed`): **A entera** = composición actual con pluma hacia
  dentro en la costura (fade detallado + solape difuminado ~12 % sobre el
  borde superior); **B completa** = aspect-fill a todo el 3:4 con zoom
  lento de respiro (recorta ~12 % por lado). Solo afecta a clips locales
  animados y al JPEG tall de la metadata web (no lo expande en online:
  ver §5). Nombres nuevos: clips `_3x4v4a/_3x4v4b`, JPEG `_tallA/_tallB`;
  el cuadrado sigue `_1x1v3`. Al cambiar de modo se regenera el tema
  actual y el JS re-sondea con el sufijo nuevo.
- **Playlists estilo Spotify**: cabecera completa (portada grande, título,
  dueño, nº de canciones y duración total, descripción), acciones
  Reproducir/Aleatorio/Descargar playlist como filas enfocables, y filas
  con artista · álbum, duración y ✓ si ya está descargada.
- **Descarga por playlist agrupada**: «Descargar playlist» baja el audio
  que falta y guarda el grupo en `dlmeta.pl`; la vista de descargas se
  agrupa por ese nombre (con conteo y peso) y lo suelto va a «Descargado
  suelto». Los ficheros siguen planos en disco; la agrupación es de
  la lista (el siguiente/anterior local sigue la lista global).

## 7. Smart-crop B, offline sin pausas, local-primero y playlists offline

- **Modo B inteligente** (`smartCrop` en `ArtworkVideo.swift`): mapa de
  importancia en miniatura de 96 px (gradiente^1.5 + desviación +
  saturación), difuminado radio 2, ventana de menor coste con prioridad
  al centro; ancla de zoom en el centroide de importancia recortada al
  centro de la ventana y factor de zoom reducido (0.3× del respiro) si los
  bordes del recorte son ricos. Si ninguna ventana es segura (`lostBest`
  >0.20, ambos bordes >8 % con pérdida >0.12, o desplazar no ayuda),
  **cae a la composición entera A para esa portada** aunque el modo sea B.
  Versión de ficheros v5 (`_3x4v5a/_3x4v5b`, `_tallA5/_tallB5`); Apple no
  recorta en runtime: recompone el artista a mano (3:4 propio, safe area
  de texto/logos); esto aproxima ese juicio sin ML. En online el Lock
  sigue siendo estático (sesión WebKit): el tall nuevo se genera y guarda
  al sonar (también en prefetch de la siguiente y al descargar: sale del
  gate iOS 26 y `generateClipsDetached` ahora escribe el JPEG tall).
- **Offline sin pausas espurias**: la sesión clásica ahora incluye al
  player local (`[player, ka]`) y publica su info para locales; el looper
  no se apaga al entrar en segundo plano si suena un local ni al dar play
  a un fichero; el elemento JS de silencio ya no se re-arma en `localMode`
  (peleaba con el AVPlayer); el poll no mata el local recién empezado
  (gracia 10 s); `timeObserver` no convierte `.waiting` en pausa; repeat
  de un tema recrea el ítem; `clearMedia` no pisa el local.
- **Local primero también con internet**: `playTrackSmart` busca copia
  local por `dlmeta.spid` (luego por nombre) y la reproduce, salvo DJ.
- **Cola local por grupo**: `enterLocalMode` deriva el grupo de
  `dlmeta.pl`; next/prev/fin/error/aleatorio caminan la cola del grupo
  ordenada por `dlmeta.ord` (descargas nuevas), no la lista global.
- **Playlists offline**: «Mis playlists» lista los grupos descargados
  (construidos desde la caché de descargas, no escaneando localStorage)
  y `renderLocalPlaylist` los abre con cabecera, reproducir todo y
  aleatorio, también sin red. Borrar una descarga ya limpia su `dlmeta`.
- **Lock al día**: `setPositionState` se refresca cada 2 s en `tickLoop`
  sin reconstruir metadata (la clave de dedupe no incluía posición).

## 8. Smart-crop con Vision, B estático y comunicaciones del Lock

- **Smart crop v6 con Vision** (`smartCrop`): además del gradiente, se
  combinan saliency de atención (0.65) + objectness (0.3 dentro del mapa
  de visión) con el mapa de gradiente normalizado (0.35); las cajas
  salientes son suelo de importancia y las caras (rect expandido) suelo
  0.85 con clamp de la ventana para contener la unión de caras. Todo en
  una miniatura de `<=768 px`; si Vision falla, queda el gradiente. La
  investigación confirma que Apple no recorta en runtime: el artista
  recompone el 3:4 protegiendo texto/logos en la safe area — esto
  aproxima ese juicio. Umbrales sin cambio (fracciones de importancia).
- **B estático**: sin zoom Ken Burns ni cruce a la variante borrosa
  (adiós movimiento y cambios de brillo); el fallback a entera en modo B
  va en neutro (sin mezcla de paleta ni oscurecido superior). Calidad:
  interpolación `.high` también al normalizar, JPEG alto 0.90, bitrate
  alto del clip 5 Mbps, lienzo 720×960 (la fuente Spotify ya es 640 px:
  lienzos mayores no inventan detalle).
- **Comunicaciones del Lock**: handlers de `mediaSession` registrados de
  forma idempotente siempre en iOS (ya no dependen de crear el elemento
  ni de que la sesión no nazca en local); `seekbackward/seekforward` usan
  `details.seekOffset || 15` simétrico (en iOS esos botones desplazan a
  prev/next en el Lock — es el comportamiento del sistema); play/pause
  del Lock son absolutos e idempotentes; next/prev/seek revalidan el
  dispositivo si la foto es vieja y reintentan una vez tras recuperarse
  de un 404; la cola nativa lleva timestamp (TTL 15 s, play/pause
  repetidos colapsan); el fin de tema local no se pierde si el WebContent
  está suspendido (`pendingLocalEnded` al volver); en offline el seek del
  Lock va directo a `AVPlayer.seek` sin pasar por JS; duración nativa
  desde el ítem y `publish()` tras seek; clave de `pushMedia` con id de
  pista; el elemento JS se pausa al entrar en local.

## 9. Smart-crop v6 con Vision, B estático y Lock comunicado

- **Señales Vision ampliadas** (auditoría de señales): texto con
  `VNRecognizeTextRequest` Rev3 `.accurate` (caja de observación, confianza
  ≥0.3, suelo `min(.95, .45+1.5√area)`) y cuerpos con
  `VNDetectHumanRectanglesRequest` Rev2 `upperBodyOnly` (suelo 0.80, bajo
  el de caras 0.85), además de saliency+objectness+caras existentes.
  La máscara de instancia se **descartó**: cara, sin API de caja, falla en
  simulador y envenena el `perform` compartido.
- **Decisión memoizada** por hash de miniatura + aspecto destino
  (`cropCache`): JPEG, clips y previews comparten un solo análisis.
  Clamp por caja *dentro* de `pickAxis` (penalización por violación de
  cajas de caras/texto/cuerpos que caben en la ventana) con la pérdida
  recalculada sobre el candidato elegido — corrige también la
  inconsistencia previa de umbrales pre-clamp.
- **B estático**: sin zoom ni cruce de brillo (frames idénticos); el
  fallback a entera en modo B va en neutro (sin paleta ni oscurecido).
  Calidad: JPEG alto 0.90, bitrate alto 5 Mbps, interpolación alta también
  al normalizar, lienzo 720×960 (la fuente Spotify es 640 px: más píxeles
  no inventan detalle). Versión de ficheros v6 (`_3x4v6a/b`, `_tallA6/B6`).
- **Guarda de background para la GPU**: flag de ciclo de vida
  (`ArtworkComposer.isBackgrounded`); la generación se difiere entre
  etapas si la app está en segundo plano y se re-dispara al volver; las
  previews en background caen a la imagen plana en vez de componer.
  `beginBackgroundTask` no protege la GPU (y la entitlement GPU de iOS 26
  no existe en iPhone), por eso no se usa como escudo.
- **Previews desde disco**: los handlers leen primero el `_tallA6/B6.jpg`
  ya generado (sin recomponer); `animatedArtwork: nil` solo si faltan
  ambos clips. Sin `_prev.jpg` nuevos: el tall ya era ese fichero.
- **Lock comunicado**: handlers `mediaSession` registrados siempre en iOS
  (idempotente, fuera de la creación del elemento), seek ±15 s desde
  `details.seekOffset` (simétrico; en iOS desplazan a prev/next, es el
  comportamiento del sistema), play/pause absolutos e idempotentes,
  revalidación de dispositivo y reintento único tras 404 para
  next/prev, cola nativa con timestamp (TTL 15 s), fin de tema local
  reentregado al volver si el WebContent estaba suspendido, seek de
  Lock offline directo a `AVPlayer.seek`, duración nativa desde el ítem
  y `publish()` tras seek, clave de `pushMedia` con id de pista.
- **Web**: portada local guardada a 640 px (antes 300) y hero a 640 px;
  foco vertical calculado (`heroFocal`, Canvas 96 px con la misma
  importancia, ventana 21:10 de menor pérdida) aplicado solo al hero —
  el resto de superficies son 1:1→1:1 y no recortan — con compuertas
  Tizen/lite/lowPower/oculto y caché por URL. Sin canal push nativo
  nuevo: en iOS el hero usa el mismo analizador ligero (la nativa no
  veía el hero, solo la portada que suena).

## 10. Registro de fotos del usuario (pendiente — no implementar aún)

Primeras fotos (con internet, iOS 27.2.1, build con el experimento
`ApplicationPrimary` web `00b25a1`). El usuario avisó de que seguirá
mandando más fotos y contexto; **no aplicar cambios hasta que complete
el reporte**.

- **Lock pintando bien (0:41, «Die For You»)**: título/artista correctos,
  carátula cuadrada completa, progreso y tiempos bien, botones ±10 s
  visibles (desplazan a prev/next, ya documentado), sin extenderse.
- **Lock cayendo a «Spotify Embedded Player» (otra pista, 0:34)**: sin
  título/artista/carátula (cuadro gris vacío). Ocurre **al pausar o al
  añadir/restar segundos** y **al cambiar de canción**, y no vuelve solo
  a la sesión de la página. Hipótesis a auditar al implementar: al
  pausar/seek, la sesión del iframe del SDK recupera la primaria y la de
  la página principal no la recupera al cambiar de pista (arbitraje
  entre sesiones WebKit).
- **Letras (modo música, 0:58)**: línea vertical morada sobre el texto
  (artefacto de render); línea activa cortada por el borde derecho.
- **Progreso del modo música**: relleno bicolor rojo+blanco con corte
  visible; parpadea y se ve mal acomodado (saltos entre fuentes de
  posición: SDK/poll/optimista).
- **Sigue sin extenderse** el arte en online (el experimento
  `ApplicationPrimary` no lo desbloqueó en estas fotos).

### Tercera tanda (tras las correcciones de §10, build `8e6695f`)

- **Con internet no se ven los álbumes** en el Lock (el resto de bugs de
  §10 quedó resuelto). A auditar: selección de artwork en la metadata
  WebKit (tall primero), fetch del servidor local y poda de caché.
- **El usuario quiere los botones de saltar de canción (prev/next), no
  los de ±segundos**, en el Lock online. En iOS son excluyentes: con
  handlers `seekbackward/seekforward` registrados, el sistema desplaza
  a prev/next. Fix directo: no registrar seek ± (el scrubber `seekto`
  puede quedarse; no desplaza).
- **Info lenta o que no llega al Lock** (online y offline): título,
  carátula y posición tardan o quedan viejos a veces; los comandos
  tardan en responder.
- **Álbum concreto con fallo de extensión («Type Shit», offline)**: el
  extendido se ve en general muy bien y la detección acierta, pero en
  esta portada la franja superior queda **clara/gris con una línea de
  corte dura** sobre el cielo oscuro de la portada (costura visible a
  lo ancho), y el texto del artista se corta por la derecha. La costura
  coincide con el borde superior claro de la portada contra su cielo
  oscuro justo debajo.

### Correcciones aplicadas tras las 6 auditorías (sin implementar aún al anotar)

- **Flip a «Embedded»**: arbitraje de sesiones WebKit — la sesión del
  iframe gana la re-selección tras pausa/seek/cambio porque su elemento
  recibe `play()` audible fresco y la de la página conserva un timestamp
  de interacción viejo. Fix: elemento de silencio grande-invisible
  (supera el criterio de tamaño del selector), `reassertTopSession()`
  tras cada evento del SDK y al ocultar/volver, handlers registrados
  siempre. Experimento `00b25a1` **revertido**: `ApplicationPrimary` no
  muestra en Lock (solo `SystemPrimary`, que expulsa a WebKit y pausa).
- **Extensión (modo A)**: filas `far` del 8 % → 20 % (diluye siluetas de
  texto), levantado de luminancia del fondo lejano hacia la media de la
  portada si es casi negro, blur desde la costura (σ10 inicial, bandas
  desde 0.0), y fundido horizontal de la extensión cuando las filas
  superiores tienen alta energía de borde (texto): el título ya no se
  duplica en fantasma. Descartado el kernel Metal/CIKMeans (el bucle es
  suma prefijo, ~ms; la GPU en background es el riesgo, no la solución).
- **Duración ~2×**: la causa es `item.duration` de los m4a de YouTube
  (~2× la audible, comportamiento conocido de AVFoundation) promocionado
  sobre el `meta.dur` correcto de Spotify en tres sitios. Ahora manda el
  metadato (nativo y JS aceptan el del ítem solo si no hay metadato o
  coincide ±20 %), fin de tema local también por metadato, y
  `seek(toOffset:0)` tras truncar en descargas.
- **Clip que faltaba («Adore You»)**: la preview en background no cachea
  ya la imagen plana como tall; el timer de publish reintenta la
  generación si faltan ficheros; `animatedArtwork: nil` solo sin clips.
- **Letras**: la línea morada es la costura del clip/máscara de `#lyr`
  contra el borde de las capas con blur; recorte derecho por el
  `scale(1.03/1.06)` de la línea activa dentro de `overflow:hidden`.
  Fix: sin escala en `.l.on`, gutter movido a `#lines`, sin blur por
  línea en iOS, sin transición de `filter`, mesh quieto en iOS, y sin
  fallback de blur a pantalla completa si el canvas ambiental falla.
- **Progreso**: el bicolor es el degradado `--edge→#fff` pensado; el
  parpadeo era la lucha poll-vs-SDK con saltos hacia atrás y la
  transición CSS persiguiendo cada tick. Fix: sin transición ni
  cuantización en `#fill`, misma rampa en `#homeFill`, monotonicidad
  (remar hacia atrás solo con seek confirmado o dos muestras), guardia
  de seek pendiente, compensación de edad en el poll y ventana de
  supresión 4 s→12 s alineada con la intención original.

### Referencia Apple Music (última foto)

Imagen comparativa de Apple Music en iOS 26: «Coloratura» (Coldplay,
planetas repartidos, créditos sin cortar) y «Mystical Magical» (Benson
Boone, torso a pantalla completa borde a borde con la cabeza bajo el
reloj) en vista **expandida** del Lock. Clave a auditar: esos 3:4 son
activos **recompuestos por el artista**, no recortes de la cuadrada; el
sistema no recorta nada, solo muestra el asset entregado. El usuario pide
igualar ese resultado (detección que no corte nada ni se vea mal) con
auditorías + búsqueda, y mejorar todo el sistema de comunicaciones.

### Segunda tanda (offline, misma build)

- **«Out of Time» (0:02)**: el extendido sí aparece (sesión del framework
  pintando local), pero la extensión superior es un hueco casi negro con
  una mancha tenue: el pelo queda **cortado en seco** contra la banda
  oscura (costura visible sobre la cabeza) y el rostro va descentrado a
  la derecha y bajo, tapado en parte por la tarjeta del reproductor.
  Detección/centrado pobres para retratos oscuros.
- **«Die For You» (0:02)**: la extensión superior repite
  el título **STARBOY difuminado fantasma** sobre el nítido (las filas
  superiores de la portada son el texto; el fade por columnas lo
  extiende hacia arriba como una segunda fila de letras borrosa). Se ve
  sucio y duplicado, no como fondo ambiental.
- **«Adore You» (0:03)**: **ni siquiera se extendió**: portada cuadrada
  flotando sobre fondo difuso (estática del framework; el clip animado
  no se aplicó — ¿no generado aún por la guarda de background, falló la
  composición, o el sistema cayó a estática?).
- **Duración offline sistemáticamente ~2× la real** en las tres fotos:
  «Out of Time» muestra −7:07 (real ≈3:20), «Die For You» −8:39 (real
  ≈4:20), «Adore You» −6:54 (real ≈3:27). Sospecha: `durationSec`/
  `meta.dur` duplicado o duración del ítem descargado mal leída —
  contrastar `meta.dur` (Spotify) vs `item.duration` al implementar.
- Controles offline correctos en las tres (prev/play/next de la sesión
  del framework, sin ±15 s).

## 11. Resolución de las 6 auditorías (esta build)

- **Flip a «Embedded»**: el arbitraje WebKit elegía la sesión del iframe
  tras pausa/seek/cambio (su elemento oculto se re-admite en cada cambio
  del SDK; el nuestro, `display:none`, perdía el primer criterio de tamaño
  y conservaba un timestamp de interacción viejo). Fix: elemento de
  silencio grande-invisible (gana el criterio de tamaño), ciclo
  pausa+play **solo tras eventos del SDK** y al ocultar/volver
  (`reassertTopSession(true)`), y metadata sin churn (clave separada
  `metaKey`: los cambios de playing/posición ya no cancelan el fetch de
  la carátula). La carátula tall en la lista no se elige nunca (puntuación
  WebKit: cuadrada 512 = 1.0 > tall 720×960 = 0.4); el hueco venía del
  churn cancelando fetches y de la poda que podía borrar el tall
  anunciado. Ahora: cuadrada primero en la lista, tall excluido de la
  poda, caché inmutable+ETag en `/local/art-*`, listener revalidado
  también desde el timer de publish, y fuentes de cover canonicalizadas
  a 640 px.
- **Botones del Lock online**: por decreto del usuario vuelven
  **prev/next** (se anulan `seekbackward/seekforward` con `null`; en iOS
  esos handlers desplazan a los de salto de pista). El scrubber `seekto`
  se queda. Offline ya era correcto (el modelo no tiene comandos ±).
- **Info lenta**: poll buscando también con el Lock pausado (antes bucle
  sin fetch), watchdog 25 s→11 s, token refrescado al bloquear si caduca
  pronto, `__sdkStateAt` solo tras pasar la puerta de dedupe (sin
  supresión deslizante), re-anclaje con `mediaEpoch++` (la posición
  nativa se re-sincroniza con la del JS), publicación inmediata en
  `markPlaying` (el icono del Lock ya no espera al timer de 2 s), flush
  inmediato + reintentos del fin de tema local (2/6/15 s), y sin
  sincronizar el modelo del framework para la fuente web.
- **Costura en «Type Shit»**: la pluma estaba **muerta** — recortaba la
  imagen difuminada a media resolución con coordenadas de resolución
  completa (fuera de la imagen → nil siempre). Corregida la escala. Y
  para gradientes suaves sin texto, la extensión ahora **continúa la
  pendiente** vertical con decaimiento (y el color lejano es esa
  asíntota, no el promedio plano), con rampas de máscara smoothstep y
  solapes de banda más anchos: sin meseta pálida ni escalón Mach.
- **Detección en álbumes concretos**: la penalización de cajas pasa a
  **proporcional sobre las cajas crudas** (caras/texto/cuerpos sin
  expandir; el mandato de contener la unión era vacuo cuando la unión
  superaba la ventana) con **gate de retención ≥85 %** de esas cajas;
  la saliency plana (retratos oscuros) ya no se amplifica a rango
  completo (peso escalado por el máximo previo a los suelos). La
  colocación vertical por sujeto en modo A queda diferida (riesgo alto,
  ganancia parcial) — la costura era el problema, no la posición.
- **Experimento `ApplicationPrimary` revertido**: no muestra en Lock por
  diseño (solo `SystemPrimary` muestra, y esa pausa el audio al bloquear
  al expulsar a WebKit). Online seguirá estático; animado solo en locals.

## 12. Frescura de info, portadas en ambos modos, aleatorio y hub (build `209f492`+)

Auditoría completa en 4 frentes (info/portadas/aleatorio/hub) con estas
correcciones, sin tocar la propiedad de sesiones verificada:

- **Portadas teletransportadas al bloquear**: el JPEG tall ya se genera
  también en background con renderer de software (`ciSoft`, sin GPU,
  que en background mata la app), así que bloquear justo tras «play»
  ya no deja el tall esperando al primer desbloqueo. La decisión de
  recorte del modo B **no se memoiza** cuando se calculó sin Vision
  (background), para no envenenar la caché. La poda protege además el
  hash precargado (`lastPrefetchHash`), excluye ficheros `.tmp-` en
  curso y la guarda del tall es por hash+modo (alternar A/B regenera).
  El sondeo JS del tall usa backoff corto (250 ms→5 s) en vez de 1,2 s
  fijo: el tall aparece en el Lock ~1 s tras generarse.
- **Info al instante de bloquear**: `visibilitychange` publica la
  posición fresca antes de la suspensión; el poll en bloqueado
  sonando baja de 20 s a 12 s; al volver, `reassertTopSession(true)`
  (con ciclo) recupera la sesión principal en primer plano. La
  duración del modelo de iOS 27 usa el metadato y, solo sin él, la
  del ítem vivo como fallback.
- **Aleatorio**: en local, «anterior» con aleatorio vuelve a la última
  canción **escuchada** (pila `__dlHist` alimentada por cada cambio en
  `playLocalFile`, limpia al cambiar de cola), no a la vecina de la
  lista; la bolsa sigue excluyendo la actual al rellenar (sin repetir
  al cruzar el borde). Online, el botón cambia al momento (optimista,
  revierte si falla) y ante un 404 recupera el dispositivo y reintenta
  una vez, como el resto de controles.
- **Hub**: cabeceras de sección con filete y aire, tarjetas con
  degradado/sombra y portada con sombra, nowcard con sombra y
  elevación, barra de progreso con el color de la portada, tabs con
  `gap` y salto de línea en pantallas estrechas, y aire al final del
  scroll. Solo CSS: sin cambios de foco ni de estructura.

## 13. Regresión de reconocimiento reportada (sin probar la IPA `1de9cb9`)

**Reporte del usuario**: aún no ha probado la IPA `800fbce4…`
(`1de9cb9`), pero el reconocimiento (recorte B / extensión A) empeoró
respecto a la build `8e6695f` — la que describió como «brutal» con
fallos solo en álbumes concretos («Type Shit», §10/§11). Nada de esta
sección está corregido todavía: primero su prueba; mezclar un fix de
detección con la IPA sin probar haría indistinguibles los resultados.

### Sospechosos, en orden

1. **§11 — puerta de retención ≥85 % + cajas crudas sin expandir**
   (`ArtworkVideo.swift` `smartCrop`). La penalización pasó a
   proporcional sobre cajas *crudas* (caras/texto/cuerpos sin el
   margen de antes) y se exige retener ≥85 % del ancho total de esas
   cajas. Con varias cajas (p. ej. texto + dos caras + cuerpos), es
   fácil no llegar: el recorte se descarta y cae a modo A (entera) en
   casos que antes recortaba bien. Síntoma esperado: **más caídas a
   entera** en B, no recortes torcidos.
2. **§11 — peso de saliency escalado por su máximo**. Antes la
   saliency normalizada mandaba siempre con 0,65; ahora
   `vw = 0.65·min(1, heatMax/0.3)` y con `heatMax < 0.08` se ignora
   del todo. En retratos oscuros (saliency plana) manda el gradiente:
   centros descentrados y texto a los lados se pierden más que antes.
3. **`1de9cb9` — tall JPEG en background para el modo B**. Al generar
   el JPEG bloqueado se usa renderer software y, en background, el
   smart-crop **no corre Vision** (solo gradiente). La decisión ya no
   se memoiza (bien), pero el *fichero* JPEG sí se escribe con ese
   recorte pobre… y `ensureTallJpeg` ve que el fichero existe y **no
   lo regenera nunca** en primer plano. Resultado: cualquier tema
   cuyo tall se generó bloqueando (el caso típico: play y bloqueo) se
   queda para siempre con el recorte sin-Vision en el Lock online.
   Los clips offline sí difieren (se posponen en background), así que
   la regresión debería verse **online y en modo B**, no offline.
4. **§11 — tendencia extrapolada / rampas** (`extendedTall`): solo
   afecta a la *extensión* del modo A en cielos suaves, no a la
   detección. Si lo que empeoró es la costura en cielos, mirar aquí;
   si es el encuadre, mirar 1–3.

### Cómo distinguir (con la prueba de `1de9cb9`)

- ¿Empeora solo **online en B** y mejora al desbloquear/reabrir la
  misma canción? → sospechoso 3 (tall fijado en background).
- ¿Empeora igual online que offline, y en B caen a entera portadas
  que antes recortaba? → sospechoso 1.
- ¿Retratos oscuros descentrados peor, pero grupos/texto igual? → 2.
- ¿Solo la costura en cielos del modo A? → 4.

### Fixes candidatos (ordenados, sin aplicar)

1. [3] En background, no escribir el JPEG tall en modo B (esperar al
   primer plano), o regenerarlo al volver si se generó sin Vision.
   Modo A puede seguir generándose en background (la extensión es
   CPU pura, no usa Vision). Riesgo bajo.
2. [1] Suavizar la puerta: retención ≥0.75 en vez de ≥0.85, o que la
   retención solo bloquee si además `lostBest` es alto. Riesgo bajo;
   validar con los álbumes conocidos.
3. [2] Subir el suelo de `heatMax` (0.08→0.04) o dar peso mínimo 0.3
   a la saliency cuando hay cajas de caras/texto. Riesgo bajo-medio.
4. [1+2] Si la prueba confirma caída masiva a entera: revertir la
   puerta de retención y restaurar peso fijo 0.65, manteniendo la
   penalización proporcional (que era lo bueno de §11).

**Matriz de validación**: «Type Shit», «STARBOY», «Out of Time»,
«Adore You» + 2–3 que antes recortaran bien en B, probando online
bloqueando al instante y offline. Sin esa matriz no se toca la
detección (es lo más delicado del proyecto, ver §7–§9).

## 18. Aplicado: fixes offline de §17 (esta build)

En el orden del plan §17, sin reabrir lo verificado en §0:

- **Una línea**: `durationSec=0` al cambiar de identidad (título/
  fichero) antes del `>0`; `artworkImage=nil` antes del publish
  temprano de `setMediaInfo`; `__localErrSkips=0` al cursar play
  con éxito y en el primer sync con estado firme; `pauseSpotifyFirst`
  solo si sonaba Spotify (fuera los 700 ms muertos local→local);
  `__dlSkipHistPush` consumido también en la salida WebM; guarda
  `localMode` en el ciclo de `reassertTopSession`; `clearMedia`
  ya reseteaba `coverBase` (§14c).
- **Cola**: si había ended/error pendiente al volver, next/prev/
  toggle encolados se descartan antes del flush (eran consumidos
  por el avance natural); TTL por tipo (60 s estado/tiempo, 300 s
  next/prev/toggle) con fecha ORIGINAL al reencolar; `togglePlayPause`
  fuera del colapso de duplicados; purga TOTAL de la cola al
  reproducir un fichero a mano; retry de ended con guarda de
  identidad; entrega foreground con completion (solo limpia si
  llegó); `failedNotified` también en la notificación de fallo.
- **Identidad**: ended/error con nombre distinto se ignoran
  aunque `localFile` esté vacío (tras stopLocalAudio).
- **Fin de tema**: el observer republica la foto honesta (pausa a
  0) antes de soltar el item (framework y clásico dejan de
  divergir). **Espejo de siguiente pista** (`setNextLocal`):
  JS publica la siguiente ya resuelta al reproducir; si el
  WebContent está dormido al terminar, Swift reproduce la
  siguiente o repite — sin hueco hasta desbloquear. JS reconcilia
  por `localState` al despertar (el ended tardío se ignora por
  identidad). Solo para la ruta nativa de iOS; Android intacto.
- **Reanudación en frío**: el seek pendiente viaja como argumento
  al play nativo (`play(fileName:startMs:)`, seek en el item antes
  de play) y se reaplica en el primer sync firme como respaldo;
  `__localNativeReady(durMs,file)` ya no sobrescribe `M.dur`.
- **mediaServicesWereReset**: posición capturada ANTES de
  reemplazar el item (ya no busca siempre a 0).
- **Hash canónico offline**: `prepareArtwork` usa el nombre plano
  (`stableHash(name)`); el JS sondea/anuncia el tall con
  `musCoverBaseJS(coverUrl)` (mismo djb2 que Swift) y acepta
  `__tallReady` con esa forma. Online no cambia. Tall A pasa a
  **A7** (barrido V19 incluye `_tallA6.jpg`).
- **Previews**: firma tamaño+mtime del JPEG tall en `animID` y en
  el id clásico (regenerar el tall invalida la preview cacheada).
  Pareja elapsed/timestamp capturada junta en `syncModel27`.
- **Detección/composición**: marco exige escalón entre filas
  consecutivas (el degradado suave ya no es falso marco); gate
  de texto medido desde `frameY0`; suelo `vw` también con
  salientObjects; `memoizedLayers` no cachea si entró o salió
  en background.

**Sin aplicar a propósito**: veto por caja individual y bandas
híbridas (exigen la matriz de §17: grupo/cielo claro en A y B);
gate `localMode` ya aplicado arriba sustituye la parte segura;
`goLocalDJ` sí sube `__ytToken` y para el local en éxito.

## 19. Revisión externa (Claude) verificada y aplicada

Auditoría externa leída por el usuario (sin dispositivo). Verificado
contra el código: **acierta en los mecanismos** (espejo de un solo
nombre, reconciliación ausente por `p[3]`, framework sin re-sync en
el hueco, looper muerto tras el off de 30 s, ciclo oculto de
`reassertTopSession`, B9 sin watchdog, empuje `localState` 0,5 s).
Dos correcciones sobre su texto: el watchdog de comandos debe
ENCOLAR (no solo diagnosticar), y el espejo completo se publica en
cada `playLocalFile` cursado (ya existía el punto de publicación).
Aplicado (build siguiente, sin probar aún en dispositivo):

- **Looper**: reintegro diferido 5 s cuando `webPlaying` y está
  apagado (el off diferido de 30 s tras pausa larga era una vía
  sin vuelta: la rama «no reiniciar» era código muerto en ese
  caso). `didEnterBackground` ya no mata el looper con título web
  aunque `webPlaying` aún no se haya puesto (carrera del bloqueo).
- **`reassertTopSession` oculto**: nunca pausa con la página
  oculta (el `play()` sin gesto se deniega y dejaba al guardián
  pausado); solo `play()` si ya estaba pausado.
- **Espejo completo** `fichero|titulo|artista|cover|durMs`: al
  avanzar en nativo se fijan metadatos/duración y se carga la
  carátula antes de reproducir (el Lock no queda con la info
  anterior durante el hueco).
- **Reconciliación JS por `p[3]`**: `startLocalSync` adopta el
  fichero que suena (`adoptNativeFile` → `enterLocalMode` sin
  reproducir) y marca `__nativeAdopted*`; el `ended` tardío de la
  misma pista se ignora durante 15 s (sin doble arranque).
- **Hueco del observer**: `publish()` ANTES de vaciar
  `currentFile` (el modelo 27 sí se re-sincroniza a pausa@fin).
- **Watchdog de comandos (2 s)**: si `evaluateJavaScript` no
  responde (WebContent dormido), se encola una vez (B9 cerrado
  sin press-id: el `answered` local evita el doble encolado en
  el caso normal; si el callback llega tarde con error, puede
  encolar un duplicado — el flush deduplica play/pause y el JS
  deduplica skips por la ventana de 700 ms).
- **`pushLocalState` throttled a 2 s en background** (la posición
  la interpola el sistema; en primer plano sigue a 0,5 s).

**No aplicado**: espejo de cola completa con next/prev NATIVOS
offline (el espejo actual resuelve solo la siguiente al fin de
tema; next/prev en Lock siguen yendo a JS — con el watchdog ya
no se pierden encolados, pero tardan al desbloqueo). Cambiarlo
exige espejo de cola ordenada + índice + shuffle/repeat y es la
fase 2 de §17.3. El smart-crop «tonto»: la detección §13/§17 sigue
sin matriz en dispositivo con esta build; el trabajo de
convergencia de hash (prepareArtwork/JS) sí se aplicó en §18.

## 20. Segunda revisión externa (Claude) verificada y aplicada

Verificado contra el código: acierta en lo esencial. Aplicado con
dos correcciones sobre su propuesta (el watchdog debe encolar,
no solo diagnosticar; el espejo se publica en cada play cursado).
En `mus-cambios.md` se añadió la nota de la clave de Innertube.

- **Looper**: fuera el reintegro de 5 s con el SDK sonando (era el
  bug original de §1). `setKeepAlive(false)` ya no apaga en
  primer plano con título web y el off diferido pasa de 30 s a
  10 min en background. Reintegro seguro SOLO con el SDK en pausa
  (`setMediaInfo` !playing: arrancar no compite). `didEnterBackground`
  no mata el looper con título web aunque `webPlaying` aún no se
  haya puesto (carrera del bloqueo).
- **Guardián JS**: `pushMedia` no lo crea con la página oculta
  (el play sin gesto se deniega; se crea en el primer gesto/visible).
- **Press-id**: UUID corto por pulsación extremo a extremo
  (Swift genera, JS deduplica 60 s en `__seenCmd`). Cierra el
  doble-next del watchdog (evaluate tardío + encolado).
  `__pendingSkip` pasa a TTL 300 s (misma ventana que la cola
  Swift; usa la hora de pulsación guardada, no la de ejecución).
- **Espejo JSON de cola** (`setNextLocal`): `{cur,rep,ctx,list[]}`
  con metadatos por pista (título con `|` ya no rompe nada).
  `advanceNativeIfNeeded` consume la lista con historial nativo;
  `next/prev` nativos en Lock/`handleRemoteCommand` y en el centro
  clásico SOLO con fichero+espejo (online/DJ caen a JS como
  siempre). `adoptNativeFile` re-publica el espejo al adoptar.
- **`loadArtwork`** reconoce `http://127.0.0.1.../local/...`
  (carga directa de `musDir`, sin URLSession contra sí mismo).
- **`pushLocalState`** throttled a 2 s en background SOLO si solo
  cambia la posición (play/pausa/fichero empujan al instante).
- **Pendiente sin aplicar**: resume tras interrupción con el
  WebContent suspendido sigue dependiendo de JS (encolado con
  press-id; no se puede cubrir sin audio nativo online, que es la
  opción 2/3 ya descartada por el usuario). Smart offline sigue
  sin matriz en dispositivo.

## 21. Hueco del looper al reanudar desde el Lock (revisión externa 2)

Verificado en código: el reintegro de 5 s estaba eliminado (§20) y
el único reintegro era `setMediaInfo(playing:false)` o al volver a
primer plano. Faltaba el caso «pausa larga bloqueado → play desde
el Lock»: llega `playing:true` con `webPlaying` ya true y la rama
«no reiniciar» dejaba el proceso sin guardián. Fix: en
`handleRemoteCommand("play")` sin fichero y con título, y en el
toggle clásico cuando no suena, se arranca el looper ANTES de
reenviar a JS (el SDK sigue en pausa en ese instante: seguro por
la regla de §1). Sin tocar el toggle con fichero (va nativo).

Del mismo mensaje, verificado sin cambio necesario:
- Tras nexts nativos con JS dormido, `localState.p[3]` manda y
  `adoptNativeFile` re-publica el espejo (§20): el orden de
  shuffle NO se re-sorteara porque el espejo ya es la bolsa
  resuelta; el historial JS se reconstruye desde el fichero
  adoptado (el prev-shuffle posterior usa la pila JS nueva más
  el fichero adoptado como historia inmediata).
- Repeat-context nativo: al agotar la lista espejada Swift no
  envuelve (no guarda la cola completa original); JS reconcilia
  al despertar y re-publica con wrap. Queda como limitación
  conocida de la fase espejo (15 pistas), no como silencio
  permanente: al desbloquear, `ended`/`sync` avanzan con wrap JS.
- Handlers `mediaSession` JS sin press-id: otro camino, aceptado
  (el dedupe de skips de 700 ms cubre el rebote habitual ahí).

## 22. Capturas del usuario + revisión de Claude (tercera) verificadas

Fotos del Lock (modo A): duraciones correctas; Out of Time limpia
(fondo negro); Sign of the Times / Desenfocao' / STARBOY con LÍNEA
DURA en la costura y RAYAS verticales (letras/pelo) en la extensión;
Adore You con columna rosa desde el círculo. Causa en código
(`tallComposition`): la pluma dibuja la tira SIN voltear (la fila
visible en la costura es la de `bandH-featherH`, no la pegada) y
cerca de la costura solo hay σ10 (σ72 empezaba en 280px > bandH 232:
nunca se usaba en 1:1). Verificado en `ArtworkVideo.swift`.

Aplicado (esta build):
- **Pluma volteada** (`translate+scale` antes de dibujar la tira):
  la fila pegada a la costura es la última de la extensión.
- **Sigmas [28,40,56,72]** y bandas px `(0,70)(40,130)(100,200)(160,∞)`:
  el tope SÍ llega en 1:1 (160 < 232).
- **Desenfoque horizontal previo** (CIMotionBlur 30px, ángulo 0)
  sobre `stretched` antes de niveles: disuelve las rayas de
  columnas (letras/pelo) en origen; se dibuja la base suavizada.
- **Mezcla hacia la media de esquinas superiores** creciendo con la
  altura (mask rampa 0,55→1): la columna rosa de Adore You se funde
  hacia el fondo oscuro de las esquinas (nunca toca la costura).
- Bump de clips: los ficheros v6 existentes no se regeneran solos;
  el barrido los borra una vez (artClipsV19 ya corría; se añade
  `_tallA7/_tallB7` no: el cambio es de composición — se sube la
  versión de clip a v7 en el mismo barrido para forzar rehecho).

Offline (pausa al bloquear/desbloquear; puntos = sin audio):
- **`localMode` en `reassertTopSession`**: si hay local, solo se
  registran handlers y se retorna (ni ciclo ni pushMedia: el
  guardián JS ya no pelea con AVPlayer al desbloquear).
- **`userWantsPlaying`**: solo lo cambian comandos del usuario
  (play/pause/resume nativos y el flip a playing del observer);
  `willEnterForeground` reanuda si el usuario lo pidió aunque el
  observer haya volteado `isPlayingNow` a false. Log `pausa?` en
  el panel cuando el observer ve pausa no pedida (rate/tcs/want/bg).
- **`requestPrimary27` sin force** si ya está confirmada para el
  mismo título (willResignActive/didBecomeActive/foreground).
- Error: `localFile` se restaura al fallido antes de avanzar
  (sin eso, `advanceAfterLocalError` buscaba índice -1).

Online (info tarda):
- **Fuera `__tallArtOk` de `metaKey`**: el éxito del sondeo del tall
  ya no reconstruye la metadata (no reinicia la carga de la
  cuadrada). El artwork tall sigue ofreciéndose en la lista.
- **`pushMedia()` temprano** al inicio del bloque `!same` en
  `onState` (antes de lyrics/paleta): título/carátula junto al
  cambio de pista, no al siguiente tick.

**Sin aplicar**: experimento «solo tall» online (espera tu foto:
si con la build anterior la cuadrada llegaba y el tall no, es la
selección de WebKit — §14c). Auto-descarga de siguientes pistas
online para pasar a local: opción grande, no sin tu OK explícito.

## 23. Tercera revisión de Claude (6 puntos) verificada y aplicada

Verificado en código real: acierta en 1, 2, 3, 5 y 6; el 4 queda
adaptado (no destruir/recrear el guardián, ver abajo). El usuario
pidió además «no A/B, algo que se adapte»: eso es el modo B
inteligente (§8/§9: recorte por importancia con fallback a entera
cuando ninguna ventana conserva lo esencial) — sigue estático por
decisión del usuario; la adaptación es la decisión recorte-o-
entera por portada, no un tercer modo.

1. **Nombres en un solo sitio**: `tallJpegName(hash)` es el único
   que construye `art-<hash>_tallA7/B7.jpg` (6 usos sustituidos,
   incluido el chequeo `.nv` que tenía un `_ = d` huérfano) y JS
   usa `tallSuffix()` A7/B7 (ya estaba). El barrido `artClipsV19`
   borra además `_tallA7/_tallB7` NO: esos son los vigentes; borra
   v6/B6/A6/clips v6/v7-previos y `.nv` (la primera ejecución
   rehecha con la composición nueva queda fijada por nombre A7/B7;
   para forzar rehecho puntual está el botón de abajo).
2. **`Lb`**: se calcula desde `stretched` (sin motion blur) y la
   condición pasa a `>= bytesPerRow*height` (admite padding). El
   bloque de esquinas igual (`>=`), leyendo con `bytesPerRow`.
3. **`userWantsPlaying=false`** en: `stop()`, fin de cola sin
   siguiente, interrupción `.began`, desconexión de auriculares.
   (El comando remoto `pause` ya lo hacía vía `pause()`.)
4. **Guardián al salir de local**: NO se destruye el elemento en
   `enterLocalMode` (solo se pausa, como estaba); `ensureSilentLoop`
   recarga la fuente si `!a.src` (defensivo). Destruirlo y
   recrearlo reintroduce el riesgo de candidatura que §14c cerró.
5. **`pushMedia()` temprano**: se mueve justo tras actualizar `M`
   (después de `setTxt/setPlay`), solo si `!same`. Antes de este
   ajuste estaba al entrar al bloque `!same` (misma posición, tras
   `M=m`): no había doble asignación; se deja explícito.
6. **Botón «Regenerar portadas»** en Dispositivos (iOS): borra
   todo `art-*` y fuerza tall/clips de la pista actual en primer
   plano — comparación limpia sin depender de caches viejas.

Nota de prueba: con esta build la primera ejecución regenera
clips/tall v7 (calienta el equipo); no mezclar con la prueba de
pausa offline. Respaldo previo sugerido por Claude:
`mus-unsigned-9b25.ipa` (§22 quedó como anterior inmediata).

## 24. Auto A/B ambiente + cadena offline + id estable (revisión Claude 4)

Verificado en código: `layers()` elegía por el toggle de la app,
sin score de costura; la cadena de primer plano SÍ existía
(`__musWasLocal` sin guarda local, `recoverLocal` sin guarda,
poll local con `stopLocalAudio` a los 10 s); el id del contenido
incluía `artID` (`-wait`→`-ok`); el centro clásico ya iba por
`handleRemoteCommand` desde §20 (su sospecha 1 ya estaba). Aplicado:

- **Auto A/B por portada** (`resolvedFullBleed`): score de
  estructura de costura (sd/dx sobre la miniatura); si >1 y el
  recorte B es seguro (`smartCrop.useFull`), se resuelve B sin
  costura; si no, manda la preferencia de la app. Memoizado por
  hash; log `seamdec structure=… cropSeguro=… -> A/B` al panel.
  **Ficheros por decisión resuelta** (v8: `_tall8a/b`, `_3x4v8a/b`);
  barrido `artClipsV20`.
- **`ambientTall`** (modo A nuevo): fondo 2D (aspect-fill 1/4 +
  blur) + campo de costura (promedio 4% superior con motion blur
  horizontal, opaco hasta la costura y suave hasta 0,55·banda) +
  **máscara propia de la portada** (36 px, se disuelve ella: sin
  reflejo superpuesto, sin tapar letras) + oscurecido adaptativo.
  El fallback de B cuando el recorte no es seguro también usa
  ambiente neutro. `extendedTall` queda como camino alternativo
  no usado en `layers()` (se conserva para revertir si la matriz
  lo pide).
- **Offline primer plano**: `visibilitychange` no marca
  `__musWasLocal` en local; `recoverLocal` retorna en local; el
  poll en local pausa Spotify (`spotifyControl('pause')`) en vez
  de `stopLocalAudio`, y solo si el tema de Spotify no es el
  mismo que el local (`M.id`).
- **Comandos**: el centro clásico ya pasaba por
  `handleRemoteCommand` (§20); el id de contenido pasa a
  `mus-<hash(título|artista)>` estable (fuera `-wait/-ok`).
  El hueco post-fin ya no depende de `currentFile`: índice del
  espejo (`mirrorIdxFile`) para next/prev nativos.
- **Log de depuración**: anillo de 300 líneas con timestamp
  (cmds con ruta, `pausa?` con reasonForWaitingToPlay, seamdec,
  keep/web/primaria) visible en Dispositivos y copiable.

**Matriz pedida**: las 5 de las capturas + Type Shit en A y B,
con la línea `seamdec` del panel. Umbrales a calibrar con eso:
Out of Time debería dar bajo; Adore You/palmeras alto.

## 25. Auditoría completa (5 agentes) sobre las capturas: aplicados

Verificado en código (los agentes confirmaron dos bugs míos y
varios de diseño). Todo aplicado en orden:

**Botones offline (reiniciaban)** — causa raíz: `rep='1'` duro en
el publish (`index.html:3843`) + OR en Swift dejaban repeat-track
pegado siempre → todo next era `play(currentFile)`. Ahora:
- `rep` real desde JS (JSON manda); sin OR en Swift (en fallo de
  parseo repeat=false).
- `nativeNext` ya no repite (repeat solo al fin natural, y la
  lista se publica también con repTrack).
- `stop()/clearMedia()` limpian también repeat/ctx/índice.
- `enterLocalMode` publica el espejo al entrar (asigna
  `localFile` antes: sin eso el publish salía con el fichero
  viejo y el tick re-adoptaba en bucle consumiendo la bolsa).
  `adoptNativeFile` asigna `localFile=fname` antes de publicar.
- Fallback nativo sin espejo: next/prev desde el directorio de
  descargas ordenado (solo si hay fichero y no hay lista).
- Prev fiable: seek(0) solo con duración/meta fiable
  (`durationSec>0` y readyToPlay); si no, historial/fallback.
  En JS, `curPos>3000` se ignora si la duración fuente es 0.
- `play()` pone `userWantsPlaying=true` (si no, un play nativo
  pausado por el sistema no reanudaba al desbloquear).
- Poll local que pausa Spotify: va directo al endpoint
  `/me/player/pause` (con token), NO por `spotifyControl('pause')`
  (que en local interceptaba y pausaba EL LOCAL).

**Parpadeo de portada** — gate anti-intermedios en `syncModel27`:
sin imagen para un hash nuevo no se publica contenido nuevo (se
conserva la última foto buena); artID/animID/públicos estables
(hash+decisión, sin `-wait/-ok` ni sigs de ficheros); clips
monotónicos (un `fileExists` transitorio no apaga la animada);
`.nv` ya no borra el destino antes del reemplazo atómico.

**Auto A/B y composición**:
- Caché de decisión por CONTENIDO (miniatura con croma), no por
  tamaño (640×640 fijaba una decisión para todas); no cachea en
  background; log `seamdec` con hit/miss y preferencia.
- Nombre de clip por la decisión de la IMAGEN que se genera
  (antes: escritor por preferencia, lectores por resuelto →
  clip tall jamás encontrado con pref A + auto B).
- El tall online se ofrece con tall **declarado primero y
  cuadrada sin sizes** (score WebKit: gana el declarado);
  sondeo de AMBOS sufijos 8a/8b (guardando el que cargó) y
  `metaKey` dinámico de nuevo (el tall SÍ entra en la primera
  pista). Experimento reversible: si la foto del Lock online
  muestra recuadro, se cierra el tema (online imposible sin
  primacía, ya medido).
- `ambientTall`: el campo se diluye hacia la media de esquinas
  del propio campo con la altura (adiós columna rosa sin tocar
  la costura); `fh`/filas de campo adaptativos con el detalle
  del borde (letras pegadas: fh 12, campo de 1-2 filas).

**Sin aplicar**: preview del clásico con nombre v7 residual
(se recomputa por `layers()`, correcto aunque lento) y wrap de
repeat-context nativo al agotar (JS reconcilia al despertar).

## 26. Auditoría completa (5 agentes) sobre las fotos nuevas: aplicados

Evidencia: online el tall SÍ gana el scoring y llega (la cuadrada ni
se descarga si carga), pero el sistema lo presenta **recuadrado 1:1**
con blur (MPMediaItemArtwork estático; el 3:4 expandido exige arte
animado, que WebKit no expone). Sin camino honesto JS a 3:4 online
sin primacía (medido que pausa al bloquear). Offline, el recuadro
es ausencia del artefacto tall en el momento de mostrarse (preview
clásica buscaba nombre v7 muerto + generación abortada en bg) y la
decisión auto era ciega al croma. Aplicado:

- **main.py apagado: `python3 - <<` no** (esto es el registro).
- **Gate sin tragar estado**: con portada nueva aún sin cargar se
  publica título/playing/elapsed con la ÚLTIMA foto buena (ids y
  clips reutilizados, nada flipa). Antes el `return` congelaba el
  Lock en la pista anterior para siempre.
- **playMirror**: audio antes que portada; `durationSec` DESPUÉS
  de `play()` (antes lo borraba a 0); cover vacía → `<stem>.jpg`.
- **nativeNext/Prev**: next manual siempre salta (repeat solo al
  fin natural); prev guarda la saliente al frente de la lista y
  reinicia solo con reloj fiable (duración>0 + readyToPlay).
  **Fallback por directorio** sin espejo (next/prev de carpeta).
- **Espejo fresco**: `enterLocalMode` asigna `localFile` y publica
  (con fallback a lista global si el grupo no contiene el tema);
  `adoptNativeFile` asigna `localFile` ANTES de publicar (adiós
  bucle de adopción que consumía la bolsa cada 500 ms). La lista
  se construye también con repeat-track (rep ya no la vacía).
- **Poll local**: pausa Spotify por endpoint directo
  `/me/player/pause` (antes `spotifyControl('pause')` interceptaba
  la rama local y pausaba TU canción).
- **Absolutos JS sin sombra**: play/pause nativos siempre se
  envían (idempotentes), sin invertir por sombra rancia.
- **Preview clásica**: lee el tall v8 resuelto capturado fuera del
  handler `@Sendable` (antes buscaba `_tallB7/A7` muerto → poster
  cuadrado en background).
- **Name de clip por la imagen generada** (makeClips resuelve
  desde su imagen, no por preferencia heredada).
- **lastGood limpio** en stop/clear (sin fotos resucitadas).
- **`seamdec` sin log en hit** (el anillo de 300 ya no se llena de
  hits; queda 1 línea por portada nueva).
- **Online**: sondeo de ambos sufijos 8a/8b guardando el que
  cargó, `metaKey` dinámico de nuevo, tall declarado primero y
  cuadrada sin `sizes`. El recuadro restante es presentación del
  sistema (§26 arriba), no selección.

**Pendiente de tu foto**: Nokia/Adore You/Sign online bloqueado
tocando la portada (expandida): si se ve complete 3:4, el tall
estático sí entra en slot expandido en 27.2 y queda abierto; si
sigue recuadrado, tema cerrado (techo online = 1:1 con blur).

## 27. Auditoría offline profunda (4 agentes): mudo súbito y ciclo completo

Verificado en código (los agentes leyeron el árbol actual). Aplicado:

- **Mudo súbito (causa principal)**: el observer de 0,5 s detecta
  `.paused` del sistema y voltea a false **sin reanudar nunca**; sin
  render el proceso se suspende y solo revive al desbloquear.
  Fix: rescate supervisado (2 s en `.paused` con `userWantsPlaying`,
  máx. 1 vez/5 s, nunca si pausó el usuario/interrupción/ruta).
  La interrupción sin `shouldResume` sigue sin reanudar en `.ended`
  (correcto por guidelines): la intención se conserva para el
  primer plano, no se destruye en `.began`… se mantiene el borrado
  §23 pero `willEnterForeground` reanuda solo si el usuario lo pidió
  ANTES y nadie pausó después (pause/ruta lo limpian).
- **Doble conductor al despertar**: WebShell empujaba comandos sin
  estado fresco y el JS avanzaba desde el fichero viejo. Ahora
  `__musForeground` llama a `localSyncTick()` síncrono ANTES del
  poll (adopta lo que el nativo hizo y publica UNA vez), y el
  detector de fin por posición usa la duración nativa p[2].
- **Espejo completo**: la lista publicada ya no es ventana de 15:
  es la cola rotada completa (tope 500) con wrap de repeat-context
  pre-cocinado; en Swift, `ctx` se respeta al agotar (1 tema =
  repetir). Los toggles de shuffle/repeat re-publican. El espejo
  se publica una sola vez por adopción (fin de la doble bolsa).
- **Error de fichero**: avanza en nativo igual que el fin (tope 3
  seguidos), en vez de quedarse mudo hasta desbloquear.
- **Fin de tema**: `setKeepAlive(false)` solo si nadie avanzó; en
  repeat-track se restaura la duración tras `play()`.
- **transferToDevice**: para el local en éxito (antes sonaban ambos).
- **Boot en frío**: si el nativo tiene un fichero sonando/pausado
  (`localState` p[3]), se adopta ESE en vez de replay de
  `sp_local_resume` viejo; la adopción de `pushMedia` precede al
  dedupe y ya no exige `playing==true`.
- **Online 1:1 (foto Nokia)**: confirmado con source de WebKit que
  el tall GANA el scoring y llega (la cuadrada ni se descarga si
  carga), pero WebKit lo convierte en `MPMediaItemArtwork` estático
  y el sistema lo encuadra 1:1 con blur: la vista expandida 3:4
  exige arte animado, que WebKit no crea jamás (0 hits en
  MediaSessionManagerCocoa). GIF/WebP animado tampoco (se reduce a
  un bitmap único). Queda un ensayo aislado y apagado por defecto
  (`classicTrial=false`): `becomeActiveIfPossible` de la sesión
  clásica en fuente web SIN tocar AVAudioSession — nunca ensayado
  solo; si un día se enciende y pausa el audio al bloquear, se
  quita, y si no pinta, tema cerrado. Foto que lo zanja: online
  bloqueado tocando la portada (expandida).

## 28. Seis agentes (segunda ronda): rescate que cuenta, gate clásico, online honesto

Verificado en código (los agentes leyeron el árbol actual):
el rescate supervisado de §27 **nunca disparaba en frío** (el
primer tick hacía `markPlaying(false)` y la rama exigía
`isPlayingNow==true` para seguir contando: contador clavado en 1).
Aplicado:

- **Rescate que cuenta**: ticks `.paused` consecutivos sin exigir
  `isPlayingNow` (exigen `userWantsPlaying` + item listo + sin
  interrupción); reset de contadores en play/resume/pause/seek/
  stop/fin; guardia anti-altavoz (`routeIsSpeakerOnly` aborta y
  apaga la intención); claim FORZADO antes de rescatar y watchdog
  `.waiting` (>4 s → claim + play). Snapshot de
  mediaServices con `isPlayingNow || userWantsPlaying`.
- **Hueco clásico**: `classicNowPlayingInfo` usa `lastGoodArtwork`
  cuando `artworkImage==nil` (ya no borra la portada clásica en
  el hueco mientras el framework conserva la buena). `lastGood*`
  se resetea en stop/clearMedia.
- **Espejo con repeat**: la lista se llena también con
  repeat-track (next manual siempre salta; el repeat solo manda
  al fin natural, ya resuelto en Swift).
- **Online honesto**: el tall estático se presenta recuadrado 1:1
  (fill mutila / fit empequeñece: en ambos casos ≤ cuadrada).
  Se revierte la oferta online a **cuadrada con sizes** como única
  red; el tall animado queda para local (framework/clásico). El
  ensayo `classicTrial` (becomeActive sin tocar sesión) queda
  apagado y documentado como equivalente a ApplicationPrimary
  medido: si no desplaza no pinta; si desplaza, clase SystemPrimary
  medida (pausa al bloquear). No se recomienda encenderlo.
- **Nota**: `seamdec` en hit ya no loguea (sin spam del anillo);
  el nombre de clip/preview por imagen generada y el fallback por
  directorio ya estaban en §26/§27.

**Fotos que cierran lo pendiente**: Nokia/Adore You/Sign online
bloqueado + tocando la portada (expandida) para confirmar el techo
1:1; y una línea `pausa?` + `rescate` del panel si vuelve el mudo.

## 29. Auditoría final (6 agentes): posición online en sierra y conductor único

Verificado en código (los agentes leyeron el árbol actual):

- **Posición online 25s→5s en bucle**: el poll suma `ageMs`
  (medido desde ANTES del token; con el teléfono bloqueado la
  continuación despierta tras la suspensión y arrastra 10-20 s →
  ancla al futuro), el antirretroceso solo bloqueaba al poll, y
  el SDK corregía atrás sin límite → diente de sierra con período
  de poll. Fix: `ageMs` topado a 1500 ms; monotonicidad para
  TODA fuente en la misma pista sonando (atrás solo con seek
  confirmado o DOS snapshots de acuerdo); icono instantáneo con
  push temprano también al voltear playing.
- **Press-id**: dedupe JS de 60 s → 310 s (cierra el hueco contra
  el TTL nativo de 300 s); `__pendingSkip` con TTL 10 s (ya no
  ejecuta saltos rancios de minutos al despertar).
- **Un solo conductor al fin de tema**: si el espejo ya avanzó,
  Swift NO notifica `onEnded/onError` a JS (JS adopta por
  `localState`); el observer de fin solo apaga el looper si nadie
  avanzó. `didBecomeActive` replaya el estado fresco ANTES de
  entregar ended/comandos. El tick local ya no dispara avance por
  duración de meta (solo por ended real/posición nativa ≥dur).
- **Ventana de play**: la continuación async ya no exige
  `localFile===fname` (la adopción de un tick no aborta el tap);
  el contador de errores JS ya no se resetea al despachar (solo
  al sonar bien: tick con playing y pos>2000).
- **Boot**: se adopta el fichero nativo real (también pausado)
  ANTES del dedupe de `pushMedia`; `clearMedia` ignora si hay
  fichero sonando/pausado con intención (guard nativo).
- **Offline**: `transferToDevice` para el local tras éxito
  (ya estaba §27, verificado); toggles locales re-publican el
  espejo; al adoptar se empuja la saliente a `__dlHist`
  (prev coherente); `__resumeSpotifyAfterLocal` se limpia en
  `stopLocalAudio` y al entrar en local sin Spotify sonando.
- **Online**: el timer nativo de 2 s ya no escribe los centros
  clásicos en fuente web iOS 27 (un solo escritor: WebKit). El
  ancla Swift queda sin publicar (la posición la manda WebKit).
- **Respaldo**: IPA anterior guardada como `mus-unsigned-9b25.ipa`
  (sin cambios); el botón «Regenerar portadas» ya existía (§23).

## 14c. Auditoría online completa (5 agentes) y causa raíz: puente roto

**Causa raíz confirmada por ejecución (Node sobre el shim real)**:
`musCoverBase` se definió como propiedad del objeto literal en el
shim de `WebShell.swift`, pero `setMediaInfo` la llamaba como
identificador suelto → `ReferenceError` siempre → **ningún
`setMediaInfo` llegaba a nativo** en la build `614c565` (el
try/catch de `pushMedia` lo tragaba en silencio). Consecuencias:
`webPlaying` nunca true (looper nativo pausado al bloquear,
interrupciones sin auto-resume), `loadArtwork` nunca corría para
la pista actual (sin tall ni clips salvo prefetch), y el panel
«Now Playing iOS» quedaba en `—` sonando. **Introducido en
`341afc9`.** Fix: variable de clausura `__musCoverBase` + propiedad
que la referencia + try/catch que nunca aborta el post. Verificado
ejecutando el shim extraído (remoto, local y vacío OK).

Hallazgos de los 5 frentes, aplicados como fixes mínimos:

- **Guardián JS** (`ensureSilentLoop`/`reassertTopSession`):
  el ciclo sobre guardián inexistente era no-op (sesiones
  empezadas por playlist sin gesto nunca lo creaban) → ahora crea;
  `pushMedia` lo crea si falta sonando; listener `pause` lo re-arma
  solo visible (oculto, WebKit deniega el play sin gesto); se
  elimina la pausa diferida de 20 s en estado vacío (pausado al
  bloquear = pierde candidatura WebKit hasta desbloquear);
  tamaño 100 %×100 % (en landscape 100 %×60 % ya no era «grande»
  por aspect). La rama `resume` de `__mediaCommand` también asegura.
- **Sellado `__sdkStateAt`** en dedupe: revertido (decisión §11;
  el sello deslizante tapaba cambios externos indefinidamente).
- **Antirretroceso** de posición: solo para el poll; el SDK ancla
  siempre (un seek externo atrás se pinzaba para siempre).
- **Confirmación tardía** también tras `on404Retry` (las rutas 404
  la perdían: icono tardaba 8–15 s).
- **Play sin título** → `toggle`/`startSomewhere` (antes: pozo
  silencioso). **Optimista `pending`** también en play/pause
  absolutos del Lock.
- **`pendingSkip`** con TTL 5 s (no ejecuta saltos rancios al
  despertar). **Foto al bloquear** con clamp de posición a
  duración + `pollPlayer()` inmediato.
- **`Layers` memoizado** no guarda lo calculado en background
  (envenenaba la regeneración `.nv` del modo B). `clearMedia`
  resetea `coverBase`; el observer local ya no adopta
  `item.duration`. Sonda del tall con `&v=__tallVer`.

**Sin extensión online, la explicación completa**: con el puente
roto no se generaba el tall de la pista actual; y aunque exista,
WebKit puntúa la cuadrada 512 (1,0) sobre el tall 720×960 (0,4)
— el experimento «tall primero / sin sizes» queda pendiente de tu
prueba con esta build (si la cuadrada llega y el tall no, es eso).

**No aplicado**: TTL por tipo en la cola Swift (el 300 s uniforme
puede ejecutar intenciones rancias al desbloquear; exige matriz
bloqueo/desbloqueo), press-id extremo a extremo (cubre el caso
«evaluate sin respuesta»), ni tocar la rama DJ (el reset de
`__musDJ` en vacío sostenido ya basta; bajarlo con poll sin ctx
exige matriz DJ).

## 14b. Reporte del usuario (build `614c565`, sin detalle aún)

- **Online sigue muy bugueado** en el Lock e **igual sin mostrar la
  extensión del álbum** en online. Pendiente: fotos del Lock online
  (¿título? ¿controles? ¿«Embedded»?) y si la cuadrada llega. Nueva
  auditoría completa del modo online en curso (5 frentes); el
  compuesto de la extensión animada online ya se declaró imposible
  sin romper el audio (§0/§11), pero el **JPEG tall estático** sí
  debería poder verse: si no aparece, es cadena de generación/
  sondeo/selección, no primacía.

## 14. Investigación completa (6 agentes, HEAD `022c39d`)

Foto fija del sistema + plan rankeado. **Nada aplicado aún**: la IPA
`1de9cb9` sigue sin probar y mezclar fixes de detección con esa
prueba los haría indistinguibles (§13).

### Verificado por lectura directa (load-bearing)

- **Bug del fallback de fin de tema local**: `index.html:3422` pone
  `__localEndFired=1` y llama a `advanceAfterLocalEnded()`, que
  retorna en su primera línea (`:3730`) por ese mismo flag. Si el
  evento nativo `ended` se pierde (WebContent suspendido en Lock),
  el avance nunca ocurre y el flag queda a 1 hasta el próximo
  `playLocalFile`. Fix de una línea: no poner el flag antes de
  llamar (la función ya lo pone; el guard anti-doble-avance queda).
- **`sdkWatch` dedupe sin refrescar `__sdkStateAt`** (`:2435-2439`):
  tras 12 s el gate expira aunque el SDK esté sano y el poll pisa.
  Era decisión deliberada §11 (anti-supresión-deslizante); el frente
  de controles propone refrescarlo solo si el estado está fresco y
  con prueba en dispositivo. Sin aplicar hasta esa prueba.
- **Orden al volver a primer plano** (`WebShell.swift:363-369`):
  se vacían comandos y solo a +1,2 s se entrega `pendingLocalEnded`
  → un next viejo puede ejecutar primero y el ended avanzar otra
  vez (doble salto). Candidato: entregar ended antes que comandos.

### Online (frente 1)

- `onState` no llama a `pushMedia` (espera al tick ≤1 s en hub); los
  caminos SDK sí lo fuerzan vía `reassertTopSession(true)`.
- `play/pause` del Lock van a `spotifyControl` sin el optimismo
  `pending` que sí tiene el botón de la app → icono/tasa tardan
  hasta evento SDK/poll aunque el audio obedezca. Fix: reutilizar
  el click optimista con guarda absoluta.
- Confirmación tras comando = un solo `pollSoon` (700 ms); si
  Spotify aún no registró, siguiente oportunidad = cadencia
  8/12/15 s. Fix: una confirmación tardía a ~2,5 s (patrón ya usado
  en `playTrackSmart`).
- Cadencias: sonando externo oculto 12 s, local (no-DJ) 15 s, DJ 8 s,
  pausado 15 s. No bajarlas sin más: un 429 alimenta buckets con
  esperas hasta 90 s y alarga el peor caso.
- Cola nativa: si el WebContent suspendido no responde ni bien ni
  mal, el comando no se ejecuta ni se encola (caso B9 abierto);
  fix con press-id + watchdog (~2 s) en ambas rutas.
- Con la app suspendida, **ningún mecanismo nativo refresca datos
  online**: poll/sdkWatch/pushMedia viven en el WebContent; el
  timer nativo de 2 s solo reescribe el centro clásico, que con la
  sesión WebKit primaria no pinta. Confirmado, no es regresión.

### Offline (frente 2)

- Play/pause/seek con fichero son 100 % nativos (inmunes a la
  suspensión); **next/prev siempre pasan por JS** y en Lock con
  WebContent dormido dependen de la cola (TTL 15 s) → se pierden.
- Fin de tema en Lock: el observer deja item a nil (sin hueco
  sonoro), el silencio dura hasta que algo despierte al WebContent;
  al desbloquear avanza (pending a +1,2 s). Sin avance nativo.
- `onError` no tiene red de reintentos (se pierde en suspensión),
  a diferencia de `pendingLocalEnded`. Espejo barato.
- `__localNativeReady` sigue sin llamarse desde Swift (la
  reanudación en frío con seek pendiente no aplica la posición).
- Prev-en-shuffle **oscila**: `playLocalFile` apila la saliente
  también cuando viene de un prev-por-historial → A↔B sin caminar
  atrás. Fix: flag de un solo uso que consuma el empuje.
- `playLocalFile` anula `__localGroup` si no le pasan grupo y se
  re-deriva de `meta.pl`; sin `pl`, la cola pasa a toda la lista.
- Fallbacks de duración a `item.duration` sin guarda ±20 % en
  varios sitios Swift (`syncModel27`, clásico, `pushLocalState`,
  clamp de seek): pueden reintroducir el 2× si `meta.dur=0`.
- Fase 2 posible: avance nativo al fin de tema con espejo mínimo de
  cola JS→Swift (tras identidad de fichero en el ended).

### Controles/estado (frente 6); hub secundario

- Órdenes absolutas play/pause del Lock se convierten a toggle con
  foto `M` posiblemente rancia → inversión/no-op. Fix: endpoints
  absolutos sin foto (el toggle del widget sí con foto síncrona).
- Seek/pausa/play/repeat ante 404 **no reintentan** (solo prev/next
  vía `on404Retry`): orden perdida. Unificar con cuidado (seek/play
  sí; pausa con cautela: `recoverLocal` puede reanudar antes).
- Gate anti-spam 700 ms descarta en silencio y, al vaciar la cola,
  come ráfagas legítimas. Fix: intención pendiente o juzgar por
  tiempo de toque, no de ejecución.
- `__musDJ` parpadea a false con estados sin ctx (poll) y queda
  pegado a true tras play DJ fallido: es la única barrera del
  «DJ nunca YouTube». Fix: solo bajar a false con ctx presente
  y ≠DJ; reset en vacío sostenido/204.
- `curRepeat` compartida online/local (se hereda entre modos);
  `curShuffle` sin guarda pendiente frente a un poll en vuelo.
- Repeat online sin optimismo ni retry; shuffle ya optimista.
- Cola de 1 con shuffle: next = pausa (mismo fichero) en vez de
  reinicio. Menor.
- Hub: tabs de acción vestidas de tabs, acciones de playlist con el
  mismo peso que las pistas, sección descargada plana (máx. 6) vs
  panel agrupado, volumen tras el diagnóstico. Solo CSS donde se
  indica; el reagrupado de home y la atenuación de cola no son
  CSS-only.

### Detección — el frente grande (frentes 3 y 5, de acuerdo)

La regresión tiene **tres causas independientes** (ninguna en
`8e6695f`), verificadas con réplica numérica de la lógica:

1. **Puerta `retainedX ≥ 0.85` aritméticamente imposible** en casos
   frecuentes: ventana = 75 % del ancho; una caja de texto de ancho
   0,92 da retención máxima 0,815 < 0,85 → caída a A **siempre**.
   Grupo de 4 caras + 4 cuerpos: 0,819 (las caras⊂cuerpos cuentan
   dos veces en el denominador). Cara al borde + texto opuesto:
   0,773. Además la puerta solo existe en X: en fuentes verticales
   es vacua justo donde el riesgo es vertical.
2. **`vw` de saliency escalado**: con `heatMax<0.08`, se ignora
   también la rejilla con los suelos de caras (las cajas siguen
   penalizando, pero el mapa ya no empuja). En retratos oscuros con
   cara detectada, la saliency plana renormalizada de `8e6695f`
   era lo que salvaba el encuadre; Apple documenta que su heatmap
   plano ya lleva sesgo al centro.
3. **JPEG tall B fijado en background**: sin Vision se escribe el
   recorte pobre, `fileExists` lo congela, y ni el handler de
   foreground lo regenera. Fingerprint online+B.

Estructurales: los suelos rasterizados dominan el término Vision
(máx post-suelos normaliza la cara a 1,0 y comprime el pico real);
las mismas cajas cuentan 3 veces (suelo + `pen` + puerta); `pen`
sin normalizar supera 1 (grupo: 1,43) y monopoliza la ventana;
`pen` optimiza sin peso de ancho pero la puerta pondera por ancho
(desajuste de objetivos); `axisZoom` 0.3 y anclas están **muertos**
(nadie los lee; si se cablearan, encogerían: semántica invertida);
`cropCache` por nibbles cada 16 celdas colisiona en portadas
oscuras y puede memoizar una decisión sin-Vision si la app vuelve a
primer plano a mitad de cálculo. Texto: `.accurate` es correcto
(solo importan las cajas); `VNGenerateForegroundInstanceMask`
queda experimental en handler separado, solo si la matriz lo pide.

**Fixes de detección ordenados** (con la matriz §13, nunca los tres
a la vez sin prueba): F1 no fijar el JPEG B sin Vision (+ bump de
versión de fichero B6→B7 para invalidar los ya escritos) → F6
consistencia de memoización (capturar background al entrar) → F2
puerta sana (ancho de caja efectivo topado a la ventana, umbral
0,75, simetría Y) → F3 suelo de `vw` 0,3 cuando hay cajas → F4
`pen` normalizado por nº de cajas → F5 salientObjects como cajas
solo-pen (nunca de puerta) con conf ≥0,5. Harness sin dispositivo:
puro en CI Linux (extraer pickAxis/retención a función sobre
`[Float]`, con las simulaciones de arriba como tests) + humo Vision
en CI macOS simulador por **modo de decisión**, nunca píxel a píxel.

### Composición A/B (frente 4)

- Safe real 3:4 (plantilla Apple medida): UI superior 16,7 %,
  inferior 37,7 %, laterales 2,5 %. En A 1:1 la portada tiene 50 %
  bajo la zona UI inferior; en 16:9 solo 43 px sobre ella.
- Oscurecido fijo 0,40 insuficiente en cielos claros (reloj ~3:1);
  paleta 18 % fija grisácea sobre cielo. Propuesta adaptativa por
  luminancia `Lb` de la banda: paleta 0,08–0,24 y oscurecido
  `clamp(1−42/Lb, 0, 0.75)` con rampa ~t^0.7. Fácil y acotado.
- Marco sólido contamina `far`, pendiente y paleta (que aplasta la
  portada entera incluida la media del marco). Detección de marco
  por varianza intra-fila + escalón >30 niveles.
- Texto arriba: el gate por media (>16) no dispara con un título
  disperso sobre cielo (~7) → fantasma. Gate por fracción caliente
  (>2 % de píxeles |Δx|>40) + crecer L ×1,8 cerca de la costura.
- Tendencia: pendiente desde 2 filas (ruido JPEG ±10 → ±69 niveles
  de asíntota); mejor regresión sobre el 10 % superior, cap ±2/px,
  τ=80, `trendW` hasta 160. Levantado `<46` discontinuo (salto en
  el umbral) y hacia media global: continuo hacia media local.
- Bandas blur por % de `bandH`: en 16:9 la σ10 ocupa 197 px;
  anclar en px desde la costura. `bot=8` repite 1 fila: si difiere
  mucho de la fila −4, usar media. Sliver `bandH<48`: aspectFill
  centrado ciego → offset por importancia. Pluma pulsa con el
  respiro (levels[0] σ16 en variante soft): usar σ10 en ambas.
- **No anclar A por sujeto** como régimen: rompe el invariante
  (hueco negro abajo), el censo de cajas mezcla texto, y no saca
  rostros de la zona UI inferior en 1:1. Vision en A = suprimir
  (marco/texto) y derivar 16:9 a B.

### Pipeline de portadas (frente 5)

- La cuadrada gana siempre en WebKit (1,0 vs 0,4): el tall online
  sigue sin elegirse; experimento en dispositivo pendiente.
- Hash divergente: URL 640 vs `musapp://` vs `127.0.0.1/local/` vs
  legacy 300 px = hasta 4 cachés por álbum. Canonicalizar la clave.
- Previews: memoria se consulta antes que disco (una preview vieja
  sombrea el JPEG nuevo); clave clásica sin mtime de JPEG ni modo.
- Poda: protege solo un prefetch, LRU por creación (no toca mtime
  en aciertos), síncrona en main; si borra un tall anunciado, JS
  conserva `__tallArtOk=1` apuntando a 404.
- `layers()` se recompone hasta 3 veces por portada (JPEG + clip +
  preview): memoizar `Layers` por hash+modo+size con single-flight.
- `Thread.sleep` en render: ~60 ms/clip, despreciable; el coste es
  ocupar la cola serial. No prioritario.
- Fix estrella combinado: JPEG B en background marcado (`.nv`),
  regenerado al foreground si sigue la pista, con versión de URL
  en JS para no servir el viejo cacheado `immutable`. Modo A
  intacto (no usa Vision).

### Plan de aplicación (cuando el usuario pruebe `1de9cb9`)

1. **Una línea primero**: flag de fin de tema local (`:3422`) +
   orden ended-antes-que-comandos al volver. Bajos riesgo.
2. **Confirmación tardía** tras comandos (2,5 s) + play/pause
   optimistas del Lock. Bajos riesgo.
3. **F1+F6 detección** (no fijar JPEG B sin Vision + bump B7 +
   memoización consistente). Riesgo ~0; valida el sospechoso 3.
4. **F2+F3 detección** (puerta sana + suelo vw) con matriz §13.
5. Defensa de duración ±20 % en fallbacks Swift + identidad de
   fichero en ended/error con `pendingLocalError`.
6. Bandas blur en px + oscurecido/paleta adaptativos (composición).
7. Prev sin oscilación, grupo no anulado, `__musDJ` sin parpadeo.
8. Press-id + TTL-por-tipo en la cola de comandos (toca ambas
   rutas; probar matriz de bloqueo/desbloqueo).
9. Fase 2 (opcional): next/prev y fin de tema nativos offline.

## 15. Aplicado: todo lo seguro de §14 (esta build)

Aplicado en orden, sin tocar propiedad de sesiones ni primacía web.
**Pendiente de la prueba del usuario**: la matriz §13 (detección) y la
de bloqueo/desbloqueo (cola/nativo). La propuesta de detectar
`document.hidden` en `onState` se descartó: el poll ya cadencia a
12 s oculto y el propio comentario del código advierte que el JS
queda suspendido en Lock; no se añadió lógica que solo correría con
la pantalla despierta.

- **Fin de tema local (verificado)**: `startLocalSync` ya no pone
  `__localEndFired` antes de llamar; `advanceAfterLocalEnded(f)`
  ignora ended de otra pista y `__localNativeEnded(file)` por
  identidad; `WebShell` entrega ended/error **antes** que comandos
  al volver y limpia ended/error/next/prev al reproducir a mano.
  Error con reintentos espejo (2/6/15 s) y guarda por fichero.
- **Cola de comandos**: TTL 300 s para intenciones (los seeks siguen
  coalesciendo), colapso también de `togglePlayPause` duplicado.
- **Confirmación tardía** tras comandos (poll a ~2,5 s) y
  play/pause absolutos sin foto rancia (`togglePlay`): endpoints
  directos y rama local absoluta. Seek/play con 404 reintentan una
  vez vía `on404Retry` (pausa no, a propósito). El 2.º salto dentro
  de la ventana de 700 ms se guarda y ejecuta al vencer.
- **`__musDJ` sin parpadeo**: solo baja con ctx presente ≠DJ; reset
  en estado vacío sostenido. Rama local exenta del gate `isLogged`.
- **Aleatorio/grupo**: prev-en-shuffle ya no oscila (flag de un solo
  uso), `__localGroup` no se anula sin grupo, historial/bolsa se
  limpian al togglear shuffle. `__pendingLocalSeek` se aplica al
  primer tick local.
- **Duración**: sin `meta.dur` se publica 0 en todos los fallbacks
  Swift/JS (nunca el `item.duration` ~2×); un 0 transitorio de JS no
  borra la duración buena en `setMediaInfo`.
- **Detección (F1/F2/F3/F4/F5/F6/F7 de §14)**: JPEG tall B pasa a
  **B7** con marcador `.nv` si se generó sin Vision (background al
  entrar o al salir) y se regenera al foreground si sigue la
  pista; barrido `artClipsV19` borra B6/clips v6 una vez. Puerta de
  retención con ancho de caja topado a la ventana + simetría Y +
  umbral 0,75; suelo `vw` 0,3 con cajas; `pen` normalizado por nº
  de cajas; salientObjects (conf ≥0,5) solo en `pen`; memoización
  consistente (`bgAtEntry` + `visionOk`); clave de caché más fina.
- **Composición**: marco superior detectado (varianza + escalón) y
  extensión construida desde el inicio del contenido; tendencia por
  regresión sobre el 10 % superior (cap ±2/px, τ=80, hasta 160 px);
  gate de texto por fracción caliente >2 % además de la media;
  levantado continuo hacia media local (sin salto en 46);
  oscurecido adaptativo `clamp(1−42/Lb,0,0.75)` con rampa ~t^0.7 y
  paleta 0,08–0,24 por luminancia de banda; bandas blur en px
  desde la costura; sliver `bandH<48` con offset por importancia;
  `bot=8` usa la fila −4 si difiere >25; pluma σ-base en ambas
  variantes (sin pulso de respiro).
- **Pipeline**: hash canónico de portada vía `coverBase`
  (`musCoverBase` en el shim: misma portada online/offline = mismo
  hash); poda protege dos prefetches; `Layers` memoizado por
  hash+modo+size (single-flight) para no recomponer 3 veces;
  `generateClipsDetached` publica si la pista sigue; JPEG tall a
  prioridad `.medium`.
- **Con prueba pendiente**: en el dedupe de `sdkWatch` ahora sí se
  refrescan `__sdkStateAt`/`localActive` (antes caducaba el gate de
  12 s con el SDK sano). Es lo contrario de la decisión §11
  anti-supresión-deslizante: validar que un skip hecho desde otro
  dispositivo con SDK local en reposo sigue reflejándose (el
  `sdkWatch` ve el cambio en ≤3 s, así que debería). Si en la
  prueba el poll pisa mal, revertir solo esas dos líneas.
  La cadencia de poll solo se unificó a 12 s en oculto. Fase 2
  nativa (next/prev y fin de tema sin JS) queda para cuando esta
  capa esté probada.


## 17. Auditoría offline extensa (5 agentes, HEAD `c110870`)

Foto completa del modo offline + regresiones de `341afc9`/`c110870`.
**Nada aplicado aún**: primero la prueba del usuario de la IPA
`8613a1b2…` (online ya lleva el arreglo del puente); aplicar ahora
mezclaría ambas pruebas. Hallazgos verificados por lectura directa:
`prepareArtwork` hashea el string completo de la URL local
(`LocalPlayer.swift:918`, huérfano frente a `artHash`) y
`__localErrSkips` solo se resetea en el huérfano
`__localNativeReady` (`index.html:3794` vs `:3836`).

### Reproducción y fin de tema

- **Hueco de fin en Lock sin cota**: al acabar bloqueado, el observer
  deja `currentFile=""`/item nil; si `evaluateJavaScript` falla
  (WebContent dormido), el avance espera al desbloqueo (minutos/
  horas de silencio). El reintento de foreground pierde el fin si
  el WebView aún no está listo (limpia el pending **antes** de
  evaluar, sin completion). Fix de fondo: avance nativo mínimo con
  espejo de siguiente-pista publicado por JS al reproducir (roba la
  semántica del ACK de identidad, ya añadida).
- **Doble salto al desbloquear**: el ended se entrega primero PERO
  el flush de comandos corre en el mismo tick; el `next` encolado
  se ejecuta contra la pista nueva (el `playLocalFile` espera
  ≤700 ms a `pauseSpotifyFirst`). Fix barato: si había ended/error
  pendiente, descartar next/prev/toggle encolados antes del flush.
- **`__localErrSkips` nunca se resetea en iOS** (huérfano): tras 3
  errores en la vida de la página, el auto-avance por error muere.
  Fix: resetear tras cursar play con éxito.
- **Retry de ended sin guarda de identidad** (el de error sí la
  tiene): un retry viejo puede borrar el pending de un fin nuevo.
  `failedNotified` no se marca en la notificación de fallo → doble
  `onError` posible (2 skips por 1 fallo).
- **Reanudación en frío siempre en 0 en nativo**: `startLocalSyncOnce`
  consume `__pendingLocalSeek` en `enterLocalMode`, antes de que
  exista el item (el seek cae en vacío). Y la posición guardada al
  bloquear no compensa el tiempo bloqueado (at en el guardado).
  Fix: pasar el seek como argumento al play nativo o aplicarlo al
  `readyToPlay`; persistir posición desde `onLocalState` en Swift.
- **700 ms muertos** en cada cambio local→local (`pauseSpotifyFirst`
  se llama aunque no suene Spotify). Fix: saltarlo si `!wasSp`.
- **`mediaServicesWereReset`** captura la posición DESPUÉS de
  reemplazar el item → seek a 0 siempre (Lost sí lo hace antes).
- Grupo rancio: tap en suelto/playTrackSmart conserva el grupo de
  otra playlist → next/fin recorren la cola equivocada; sin grupo
  válido, fallback silencioso a toda la lista. Cola de 1: transporte
  pausa en vez de repetir/no-op. `curRepeat` compartida online/local
  (repeat-track online se hereda en local).

### Verdad del Lock (campos)

- **Duración**: con `meta.dur` llega antes del primer publish (bien).
  Sin meta: hereda la de la pista anterior TODA la pista (la guarda
  `durationMs>0` nunca resetea al cambiar; el echo JS es circular:
  `localState` devuelve la misma `durationSec` nativa). La
  corrección por sync nunca adopta porque exige `M.dur` truthy.
  Fix: resetear `durationSec` al cambiar de identidad (título/
  fichero) antes de aplicar el `>0` de la misma pista.
- **Carátula anterior bajo id nuevo**: en `setMediaInfo`, el publish
  temprano de `markPlaying` va ANTES de `loadArtwork` (que pone
  `artworkImage=nil`): título nuevo + foto vieja bajo
  `mus-art-<hashNuevo>-ok` (envenena el id). Fix: nil antes.
- **Dos centros divergen tras el fin**: framework queda pausado@fin,
  clásico a 0; el publish de la rama sin-fichero no limpia si el
  título coincide. Fix: republicar tras limpiar en el observer.
- **Preview fijada**: ni `animID` ni el id clásico incluyen la firma
  del JPEG tall → regenerar el tall no invalida la preview que el
  sistema cacheó (plana o pobre). Fix: incluir tamaño+mtime.
- Pareja elapsed/timestamp desacoplada en `syncModel27` (elapsed
  capturado fuera, `Date()` dentro del Task): con MainActor ocupado
  la barra va rezagada y salta. Fix: capturar ambos juntos.
- `refreshElapsed` 0,5 s solo toca el clásico; la suavidad del
  framework depende de la interpolación (suficiente en steady-state,
  salta en stalls/seek).

### Controles y cola

- Hueco post-ended: play/seek/prev caen en vacío o se aplican a la
  pista siguiente; pause en el hueco nunca cancela el avance (se
  pierde la intención). Toggle encolado se aplica al estado del
  flush (inversión posible); doble toggle encolado colapsa a uno.
- TTL 300 s con refresco al reencolar: intenciones de hace minutos
  ejecutan al desbloquear (incl. seek cruzado de pista). Fix: fecha
  original + tope por tipo + sello de fichero al encolar.
- La purga de `playLocalFileNative` llega tarde para lo ya
  despachado y no cubre play/pause/seek encolados.
- Sombra `nativePaused` rancia en play/pause absolutos (≤500 ms y
  congelada tras `"none"`). Fix: refresco síncrono desde
  `localState()` antes de decidir.
- `__pendingSkip` puede disparar contra la pista siguiente si esta
  avanzó por fin natural en la ventana; flag `__dlSkipHistPush`
  se fuga vía el guard WebM. Prev-shuffle destruye historial al
  cambiar de grupo (pop destructivo). Firma de bolsa por ORDEN:
  reordenar borra historial.
- Guardián JS: `reassertTopSession(true)` en foreground no respeta
  `localMode` (revive el guardián contra AVPlayer, query mudo).
  DJ: `goLocalDJ` no sube `__ytToken` ni para el local en éxito →
  un fallback YouTube tardío puede secuestrar la sesión DJ.

### Arte offline (hash huérfano y preview A vieja)

- **`prepareArtwork` usa el hash de la URL completa** (confirmado
  `:918`): los clips/tall generados al descargar son invisibles
  para la reproducción (`artHash` = hash del nombre). Se regenera
  todo al primer play; doble trabajo si ambas colas coinciden.
  El tall que ve JS offline tampoco casa (`musDjb2(cu)` completo
  vs `artHash` nombre). Fix: canónico único en Swift
  (`stableHash(name)`) y en JS para covers `/local/` (sondeo y
  `__tallReady`); online no cambia.
- **Preview A del algoritmo anterior**: el barrido V19 no borra
  `_tallA6.jpg` → póster y vídeo no coinciden. Fix: bump A7 +
  barrido (como B7).
- Detección: puerta 0,75 reabre B cortando extremos (texto 0,92 →
  0,815 pasa cortando ~9 %/lado; grupo puede excluir a la persona
  débil si `lostBest≤0,20`). Marco: degradado vertical puede dar
  falso positivo (fila uniforme + escalón acumulado). Tendencia:
  el endpoint de regresión en la costura puede crear línea si el
  horizonte es curvo; `far` sobrescrito anula el levantado oscuro.
  Oscurecido adaptativo con `Lb` de la banda ya extrapolada puede
  disparar 0,75 sobre cielos medios. Bandas px: en 1:1 σ72 nunca
  llega (manda σ48). Sliver sin prior de centro.
- `memoizedLayers`: `layersInFlight` nunca se limpia (fuga) y la
  captura `wasBg` al entrar no cubre bloqueo a mitad de cálculo.

### Plan ordenado (cuando el usuario pruebe la IPA actual)

1. **Una línea**: resetear `durationSec` al cambiar de pista +
   `artworkImage=nil` antes del publish temprano + reset
   `__localErrSkips` al cursar play + `pauseSpotifyFirst` solo si
   `wasSp` + consumir `__dlSkipHistPush` antes del guard WebM +
   guarda `localMode` en el ciclo de `reassertTopSession`.
2. **Cola**: descartar next/prev/toggle si había ended pendiente;
   fecha original al reencolar + tope por tipo; purga total al
   reproducir; `failedNotified` en la notificación; identidad en
   el retry de ended.
3. **Reinicio en frío**: seek aplicado tras ready (argumento al
   play nativo) + posición persistida desde Swift.
4. **Hash canónico offline** (prepareArtwork + JS) y **A7** con
   barrido; firma de tall en IDs de preview.
5. **Avance nativo mínimo** al fin de tema (espejo de siguiente).
6. Detección: veto por caja individual si la matriz lo pide;
   marco exige escalón entre filas consecutivas.

## §30 Diseño quirúrgico v11 + fixes de auditoría (Claude 22 + ChatGPT)

### Decisión de portada (canvas unificado, sin A/B manual)
- Una sola imagen 720×960 por portada: fondo = la propia portada a pantalla
  completa con giro suave (`CITwirlDistortion`, ángulo 0,45, radio 0,55·max)
  + gaussiano fuerte a media resolución; encima la portada nítida pegada
  abajo con máscara **smoothstep larga** (~32 % de su alto, tope 280 px).
  El fondo contiene los mismos colores/texturas que la capa nítida: no hay
  franja de costura ni `cornerMean` (desaparece el bug de la Y invertida).
- Si el recorte B es seguro (`smartCrop` + puerta de retención), el lienzo
  va a sangre completa (como antes). La preferencia A/B de la app queda
  como sesgo de la decisión resuelta, no como interruptor duro.
- Clip tall **estático** (sin Ken Burns ni cambios de brillo: decisión de
  producto previa se mantiene frente a la propuesta genérica). Online
  sigue cuadrada 512 honesta (techo WebKit medido, §29/`e52f4c0`).
- Nombres nuevos: `art-<hash>_3x4v11a/b.mp4`, `art-<hash>_tall11a/b.jpg`
  (JS `tallSuffix` sincronizado). `ambientTall` queda de fallback si el
  canvas unificado devuelve nil. Primera ejecución regenera (calienta):
  no mezclar esa prueba con la de pausa offline.
- `Lb` del oscurecido se mide recortando la zona superior **ya compuesta**
  (geometría explícita), no leyendo filas del búfer del lienzo.

### Fixes aplicados (verificados por lectura de código; JS con `node --check`)
Offline: carrera de lanzamiento (`__localLaunching`: el tick no adopta el
fichero viejo durante el `await` de `pauseSpotifyFirst`); seek inicial
consumido una sola vez y aplicado en Swift al quedar `.readyToPlay`
(`pendingStartMs`); `play()` valida existencia ANTES de tocar estado y
recibe la duración verificada `dlmeta` por el puente (Lock sin caer a 0);
grupo de cola desde `dlmeta.pl` (un suelto no hereda la playlist previa);
bolsa por lectura al publicar el espejo (`ensureDlBag` sin consumirla) +
historial/bolsa coherentes al adoptar un avance nativo; toggles locales
republican el espejo; repeat local separado (`sp_dlrepeat`/`localRep`,
`effRepeat()`); wrap repeat-context en next/prev locales; cola de 1 tema
con `forceRestart` (no pausa); `stopLocalAudio` limpia
`__resumeSpotifyAfterLocal` (los avances la guardan/restauran); sin corte
prematuro por `M.dur-250`; badge ▶ con `localNativeOn`; boot adopta el
fichero nativo también pausado; rescate YouTube guarda portada + `dlmeta`;
`enterLocalMode` pausa de verdad el guardián JS.
Swift espejo: `coverBase` canónica (hash por nombre de fichero, no por URL
completa) en `playMirror`/`setMediaInfo`; `nativeHist` con metadatos
completos (prev ya no borra título/duración ni sale de la playlist);
next al final de un espejo válido no salta al directorio global;
contadores de rescate reseteados en play/pause/resume/seek/stop y
`errStreak` al sonar con progreso; gate de foto con `coverRef` vacío no
hereda la anterior; `clearMedia` con guarda si hay local cargado;
`setKeepAlive(false)` no pausa el looper en primer plano con título web;
modelo framework limpio siempre en fuente web (sin comparar títulos);
centro clásico web con throttle por firma (solo reescribe si cambió).
Online: `alive` solo desde `/me/player/devices` (el `track_window`
cacheado retenía dispositivos expulsados); reconexión conservando
`context_uri` (playlist/álbum/DJ) y posición; sellos `lastSkipAt`/
`lastPollTrack` al elegir pista (sin rescate falso <3,5 s); guarda de 12 s
solo con `localActive` (dispositivos externos ya no se suprimen);
`pushMedia` sin sondeo tall ni sufijos en `metaKey`; `playBody` espera la
activación SDK antes del PUT local y sin doble play en `tryExternal`;
`spotifyApiReq` sin bypass del cooldown; local-primero antes de
`is_playable`/fallbacks en `playTrackSmart`.
Infra: fuera `layersInFlight` (solo `NSCache` con límite); decisión de
portada cacheada por hash+preferencia (sin miniatura por publish); HEAD
de `LocalServer` cierra tras enviar cabeceras; cola de comandos con
fecha original (`originalAt`) y dedupe por `pressId` en `enqueueMediaCmd`;
`Innertube.download` no copia el `.tmp` si expiró por cancelación.

### No aplicado (a propósito, con motivo)
- **`flipY` en las cajas de Vision**: `heatGrid` ya compensa la Y (rejilla
  con origen abajo, `hy = h-1-hyRaw`) y la detección está validada en
  dispositivo (matriz §9/§25). Invertir las cajas rompería lo que funciona;
  se trata como no verificado.
- **Nil de los centros clásicos en web**: se mantiene la escritura con
  throttle por firma en vez de `nowPlayingInfo = nil` cuando
  `classicTrial == false`, porque la ruta online verificada en dispositivo
  (Lock rápido al bloquear, JS suspendido) depende de la metadata nativa.
- **Ken Burns/rebound del diseño genérico**: contradice la decisión de
  producto (tall estático). El canvas unificado es el fondo; si se quiere
  movimiento, se añade sobre este lienzo sin tocar la composición.
- Paso 4 de `ambientTall` (fallback): se conserva tal cual; el camino vivo
  es `unifiedTall`.

### Pendiente de dispositivo (matriz obligatoria)
Fotos A/B de Type Shit/STARBOY/Out of Time/Adore You/Sign of the Times/
TU VAS SIN con el canvas v11 (¿se nota el borde de la capa nítida? →
acortar fundido; ¿fondo «loco»? → bajar ángulo del twirl a la mitad);
offline bloqueado (fin de 3 temas, next/prev ×3, duración desde el
primer segundo, badge ▶); online bloqueado 3–5 min + pausa/next de Lock
(reconexión con contexto); cambio de pista <3,5 s sin rescate YouTube.

## §31 Optimizaciones de rendimiento (auditoría de cuellos de botella)

Aplicado:
- **Guarda online en generación de arte**: `ensureTallJpeg()` (variante sin
  imagen) y `ensureAnimatedClips()` retornan si `currentFile` está vacío.
  Online ya no se generan el JPEG tall ni los clips 3:4/1:1 que el Lock nunca
  presenta en fuente web (WebKit manda con su cuadrada). La pre-generación al
  descargar/prefetch NO se ve afectada: usa `ensureTallJpeg(image:hash:)`
  (sin guarda) vía `generateClipsDetached`. En local, `playMirror` carga la
  portada antes de `play()`; el timer de publish (2 s) genera al estar ya
  sonando. El botón «Regenerar portadas» en online queda sin efecto visual
  (solo regenera en local).
- **Texto en `.fast`**: `VNRecognizeTextRequest` pasa de `.accurate` a `.fast`
  (para recortar solo importan las cajas). `usesLanguageCorrection` ya estaba
  en `false`. PENDIENTE revalidar en dispositivo la matriz con texto
  (STARBOY): si `.fast` pierde cajas de texto estilizado, volver a accurate.
- **Vision en un solo `perform` para el grupo ligero**: saliency atención +
  objectness + caras + cuerpos en una llamada; el texto (el pesado) aparte y
  aislado (si falla, el resto sigue). Antes iban en dos grupos distintos.
- **Warm-up de Vision**: `ArtworkComposer.warmUpVision()` al arrancar (cola
  utility, imagen gris 96×96, una sola vez) para que el primer `smartCrop`
  no pague la carga de modelos.

Ya estaba hecho (verificado, sin cambio):
- Clips a **12 FPS** (mejor que los 15 propuestos), 5 s, bitrate 5 Mbps en tall;
  el 3:4 se genera primero y se publica al terminar (`onTallDone`).
- **Pre-generación al descargar**: `saveCoverForTrack` → `prepareArtwork` →
  `generateClipsDetached` (JPEG tall + clips) ya corre tras cada descarga.
- `CIContext` único reutilizado (`ci`/`ciSoft` estáticos).
- `aspectFill` y `unifiedTall` ya usan `CGContext` directo.

Descartado/diferido (con motivo):
- `heatGrid` sin lock manual: dibujar el `CVPixelBuffer` en un `CGContext`
  también lo bloquea por dentro; el lock `readOnly` actual es correcto y la
  pasada es de 96×96 una vez por decisión (cacheada).
- `normalized` con `UIGraphicsImageRenderer`: una llamada por portada,
  cacheada por `memoizedLayers`; el coste real está en Vision, no ahí.
  Pasar a `CGContext` con `cgImage` perdería la orientación EXIF de la foto.
- **Auto-descarga online → cambio seamless a local**: DIFERIDO. Consume datos
  en cada pista reproducida y exige cambio de reproductor a media pista con
  JS dormido (Lock) — riesgo medio y gasto de datos que debe aceptar el
  usuario explícitamente. Si se quiere: flag opt-in (apagado por defecto),
  excluir DJ, cancelar al cambiar de pista, seek con `__seekToApplyOnReady`.
- `classicTrial`: confirmado callejón sin salida (pausa al bloquear, medido).
  Se queda apagado.

## §32 Contraste con Smart Crop Hybrid v9 de ChatGPT (no adoptado en bloque)

La base v9 es el snapshot reparado anterior (`b96b763` + fixes ChatGPT), sin
§30/§31. Verificado por diff contra HEAD: su `ArtworkVideo.swift` pesa 42 KB
frente a 84 KB (reescribe el compositor; sin `unifiedTall`/twirl) y su
`ios/web/index.html` diverge de la fuente única (`sync-web.sh`).

Coincide con lo nuestro (no es nuevo): decisión única por portada sin elegir
A/B, mismas señales Vision, misma composición para JPEG/clip/preview,
caché acotada, 12 FPS, sin Vision en background. ChatGPT reconoce que el
algoritmo interno de Apple Music no está publicado (igual que marcamos el
twirl como hipótesis, no como hecho).

Adoptado de v9 (seguro, sin cambio visual): `centerDec` con `useFull=false`
(sin miniatura fiable no se recorta a ciegas), `totalCostLimit` 72 MB con
coste en `layersCache`, y doble chequeo `!isBackgrounded` al cachear la
decisión de crop.

Interesante, NO adoptado aún: su `ambientTall` de geometría única
(mismo bitmap escalado una vez + `clampedToExtent` + blur + pluma 2D de
28–72 px) como alternativa a nuestro `unifiedTall` con twirl. Ambos están
sin validar en dispositivo: primero se prueba la matriz v11 ya compilada;
si el fondo torcido se ve mal, la geometría v9 es la candidata a probar.
El `single-flight` con `NSCondition` de v9 queda como mejora posterior
posible (hoy `generatingHashes`/`tallJpegHashes` ya deduplican en
`LocalPlayer`; el doble cálculo en `memoizedLayers` solo desperdicia).

Rechazado de v9: zoom respirado del canvas tall (~1,2 %; tall estático por
decisión de producto), texto `.accurate` (vamos en `.fast`, §31, pendiente
revalidar STARBOY), sondeo tall en `pushMedia` con sufijo en `metaKey`
(retirado en §30; además su JS sondea pero solo ofrece la cuadrada),
renombres tall9/3x4v9 (churn sin ganancia), y la capa UI exclusiva para
iOS en `ios/web` (rompe la fuente única web; el hub ya se pulió en §CSS).

## §33 Smart Crop Hybrid v12 integrado (motor nuevo, decisión automática)

Integrado sobre el repo completo (HEAD), conservando §30/§31. Fichero nuevo
`ios/Shell/ArtworkHybridV12.swift` (incluido por carpetas en project.yml).

Cambios estructurales adoptados del v12:
- **Ventana 2D conjunta**: `smartCrop` delega en `ArtworkHybridV12.analyze`
  (imagen integral, búsqueda completa de la ventana; fuera la optimización
  por ejes `pickAxis` y la retención con ancho topado). Cobertura por región
  sobre el área completa de la caja; mínimos críticos cara 0,96 / texto 0,94
  (sobre cajas expandidas), cobertura ponderada ≥0,91, pérdida ≤0,215.
- **Saliency con fuerza absoluta**: normalización por percentil p95 con
  amplitud/contraste; mapas planos/débiles se descartan como señal (las
  cajas de caras/texto siguen guiando vía regiones). Fuera la normalización
  por máximo y el suelo que la amplificaba.
- **Rejilla 160 por el lado largo** conservando aspecto (antes 96 fijo en
  ancho) e **identidad por contenido FNV sobre todos los RGBA** + aspecto +
  revisión (fuera la clave dispersa por luminancia).
- **Decisión automática sin preferencia**: `resolvedFullBleed` devuelve
  `analyze(...).useCrop` (fail-closed: sin Vision en background, ambiental);
  `preferFull` queda por compatibilidad y se ignora. `setArtMode` pasa a
  puente no-op. Fuera el botón A/B de la UI (`homeArt`, `cycleArtMode`,
  `sp_artmode`) y su sincronización al arrancar.
- **Canvas ambiental de geometría única**: `unifiedTall` rehace el fondo
  desde el MISMO bitmap escalado (clamp + blur a media resolución) en vez
  del fondo aspect-fill torcido v11; frente nunca recortado (aspect-fit en
  fuentes ya verticales). Se mantiene nuestro fundido smoothstep largo y
  el oscurecido adaptativo (alphaT). Nombres `_tall12a/b`, `_3x4v12a/b`.
- **Preview con ratio estricto**: la preview 3:4 nunca devuelve la imagen
  cuadrada original (JPEG tall verificado → primer fotograma → `fillPreview`
  con el ratio destino); la cerradura de background ya no deja la cuadrada.
- Conservado de §31: texto en `.fast`, warm-up de Vision, guarda online
  (sin tall/clips en fuente web), una pasada Vision principal + texto aparte.
  El motor v12 traía `.accurate`: se mantiene `.fast` (pendiente STARBOY).

Borrado (un solo motor): `visionMaps`/`heatGrid` antiguos, `pickAxis` y la
fusión de importancia anterior dentro de `smartCrop`, `seamStructure`,
`seamCacheKey`, `seamDecCache` y `cropCache`. `ambientTall` antiguo queda
solo como fallback si `unifiedTall` no crea contexto.

Pendiente de dispositivo (matriz §11 obligatoria): Type Shit (sin línea
gris), STARBOY (texto completo, sin fantasma), Out of Time (cara+margen),
Adore You (sin columna de color), Sign (sin cortar cabeza), TU VAS SIN
(sin alterar), Abbey Road (todas las caras). Ojo a la orientación Y de las
cajas (se conserva la convención validada del motor anterior; si una cara
sale desplazada al lado opuesto, es ahí). Logs: `seamdec smart12 crop=…
conf=… reason=…`.

## §34 Todo lo anotado (Gemini #2 como guía) implementado con cuidado

Login completo de los Textos 1–4 de `~/Descargas/mus-notas-ia.md`, adaptado a
las firmas reales (los snippets adjuntos por los modelos no compilaban tal cual).

- **Lock offline (1.1/1.2/1.3)**: `playMirror`/fallbacks reproducen ANTES de
  `loadArtwork` (currentFile poblado al publicar; el barrido web ya no limpia
  el modelo en avances nativos). `resolvedFullBleedNow()` ya no corre Vision
  en main: lectura de caché + `resolveFullBleedAsync` en artQueue con
  republicación al llegar. Nombres tall/clip con decisión explícita calculada
  sobre SU imagen en prefetch/descarga (fuera el sufijo decidido por la pista
  actual). `mirrorIdxFile` de instancia; fuera `mirrorIdx`.
- **Identidad por álbum**: token de imagen común online/offline
  (`img-<id>` desde la URL remota; `alb-<id>.jpg` compartido en descargas, con
  skip si ya existe). Un análisis/clips por álbum, no por pista.
- **Smart Crop bordes**: `aspectFill` con `offY` corregido (`y:-cy`, era el
  recorte invertido en fuentes altas); importancia Hybrid con el raster
  espejado a la rejilla lower-left (fuera la mezcla de orientaciones);
  `unifiedTall` con fade adaptativo por detalle superior (12 px si hay letras)
  y blur mayor en ese caso; oscurecimiento siempre (neutro solo lo topa) y
  extendido sobre la zona fundida. OCR en `perform` separado del grupo.
- **Preview iOS 27**: `NowPlayingModel.previewData` nunca devuelve la cuadrada
  para 3:4 (fillPreview en background y en fallback; ruta clásica ya estaba).
- **Rendimiento**: tall estático sin blend redundante (`soft=nil`), frame
  rasterizado una vez y copiado por buffer a 6 fps; `layers()` con un solo
  `analyze`; fuera ~445 líneas muertas (extendedTall/tallComposition/rampMask/
  blurred/constantes); debugRing solo en foreground y si creció; haptic solo
  en comando nuevo; prune con throttle de 60 s; `LocalServer.start()` en ctl
  y chunks encadenados a cabeceras; barrido v21 (v8/v11 incluidos); `Cfg` sin
  campos muertos y fuera ANDROID_VR.
- **Online (experimento, sin tocar primacía)**: se retiran las guardas de
  generación en web y la firma de publish incluye si el clip tall existe, para
  que lo generado se publique por el centro clásico. `classicTrial` sigue
  false por la medición §29 (pausa al bloquear): si en dispositivo el Lock
  sigue en cuadrada, el techo es WebKit y no se fuerza nada más.
- **YouTube**: búsqueda YouTube Music (WEB_REMIX + filtro Songs, verificado
  HTTP 200) con respaldo a la general; scoring corregido (duración desconocida
  penaliza 45, tope diff 30, badWords ampliados, bonus Topic, artista con
  límite de palabra, norm Unicode `\p{L}`, core sin sufijos ` - …`, query con
  artista principal); lista de hasta 3 candidatos probada en orden en
  descarga agrupada y rescate; WebM filtrado dentro de `resolveAudio` (se pasa
  al siguiente cliente); duración validada tras resolver (±20 s vs Spotify).
- **Local-primero/persistencia**: `playLikedUris` resuelve la primera copia
  local (helper `findLocalHit` compartido con playTrackSmart); interceptación
  del avance automático (SDK/poll de este equipo → copia local, nunca DJ);
  letras a fichero `.lrc` en musDir con fallback de lectura en `loadLyrics`;
  metas con sidecar `.dlmeta.json`. `saveFile` acepta .lrc/.txt/.json con
  topes por tipo.

Diferido a propósito (documentado, no aplicado): migración async de
`Innertube.request` (semáforo en utility, nunca bloquea main; tocarlo todo
junto a los clientes es riesgo sin red de seguridad en dispositivo),
`URLSessionConfiguration.background` para descargas, poda que proteja
álbumes descargados (Swift no conoce dlmeta: haría falta puente nuevo), y
`classicTrial`/primacía (ver arriba).

Pendiente en dispositivo: matriz §11 (Starboy sin rayas ni letras diluidas,
resto de álbumes), avance offline bloqueado (fin de tema → siguiente con
título+3:4 sin parpadeo ni hueco), online (¿pinta algo el centro clásico ahora
que se genera y se republica?), descargas YTM (candidatos y duración),
Liked con copias locales, y letras tras purga de localStorage.

## §35 Paquete crítico shim/identidad + higiene LocalPlayer (instrucciones ChatGPT verificadas)

Ejecutado tal cual lo verificado en Textos 5–8 de `mus-notas-ia.md`, con
`classicTrial = false` intacto y sin tocar Innertube/Downloads ni el tick:

- **Shim**: `__musCoverBase` (WebShell.swift:36) es ahora copia literal de
  `musCoverBaseJS` (token `img-<id>` en remoto y en `alb-*` local; escapes de
  regex escapados para el literal Swift `"""…"""` — el primer build falló por
  `\.`/`\/` inválidos y se corrigió).
- **`setMediaInfo`**: `coverBase = canonicalCoverBase(coverBase ?? cover)`
  siempre (red de seguridad idempotente).
- **`loadArtwork`**: guarda `artHash() == hash` — la primera descarga remota
  ya se asigna en su pasada (bug vivo desde §34, cerrado).
- **`clearMedia`**: resetea `lastWebClassicSig`.
- **`deinit`**: retira también `localItemTokens` y cancela `keepAliveOff`.
- **`syncModel27`**: fuera `tjSig`/`sig()` muertos (2 stats por publish).
  El `tjSig` de `animatedArtwork` se conserva (sí entra en el id clásico).
- **`pruneArtworkCache`**: throttle de 60 s en el caller; listado+stat+borrado
  en `artQueue` con las claves capturadas.
- **Fuera `nextLocalFile`** (muerto) y guarda `remoteCommandsRegistered`
  (solo tras registrar de verdad, para no fijar el miss de la ruta iOS 27).
- Equivalencias respetadas: sin reset de `waitingTicks` en `.playing`, sin
  unificar restore de mediaServices (quedan las dos ramas actuales con sus
  resets), fallbacks sin tocar.

Pendiente en dispositivo: portada remota nueva visible al primer intento;
misma pista web tras clearMedia/pausa repuebla el Lock; online sigue sin
pausar al bloquear; avance offline bloqueado sin hueco.

## §36 Streaming online nativo (AVPlayer) + micro-arreglos Gemini (Texto 10)

El online deja de depender del SDK para sonar en este equipo: la pista se
resuelve a AAC de YouTube Music (Innertube) y suena en AVPlayer, con lo que
iOS 27 concede primacía al framework y el clip 3:4 (`_3x4v12a/b`) se expande
en el Lock también online. Orden expresa del usuario (texto Gemini #3).
DJ y Connect externo quedan fuera siempre; la copia local descargada sigue
mandando sobre el streaming. Preferencia en Dispositivos
(`sp_ios_native_online`, ON por defecto; OFF vuelve al SDK).

- **Swift `playOnlineStream`** (LocalPlayer): token `stream:<gen>` generado
  por JS en `currentFile`; resuelve con `resolveBestOnlineAudio` (YTM primero
  con cabeceras de navegador, hasta 3 candidatos, duración ±25 s contra
  Spotify, caché de URL 45 min), `AVURLAsset` con cabeceras, observers
  reutilizados, reconstrucción tras media-services con URL+headers guardados.
  Sin espejo JSON para streams (la cola la lleva JS; `advanceNativeIfNeeded`
  y next/prev nativos de stream vuelven a JS). `prefetchOnlineStream` precarga
  la siguiente (URL cacheada + portada).
- **JS**: `playTrackSmart` (tras local-primero), `playContext` y Liked entran
  en streaming capturando la cola del contexto (`fetchContextTracks`:
  playlist `/items`, álbum `/tracks` + portada del álbum). `onState`
  convierte a streaming al instante cualquier pista que el SDK de ESTE equipo
  ponga en marcha (una vez por pista, con memoria de fallos de 10 min). Cola
  JS con bolsa de aleatorio + historial para prev, repeat propio
  (`__streamRepeat`), avance al fin y salto al error (máx. 3, luego para;
  sin reanudar el SDK). Guards: tokens nunca se guardan como
  `sp_local_resume`, nunca se adoptan como fichero, nunca publican espejo y
  `playLocalFile` los rechaza.
- **Descargas**: colas acotadas search(4)/download(3),
  `parseDurationMs` robusto (approxDurationMs → lengthSeconds → videoDetails),
  cabeceras YTM reales en `searchMusic`.
- **Hybrid v12**: Vision fuera del `analysisLock` global (solo caché);
  salientObject pesa 0.4 en la puerta de cobertura cuando hay críticas
  (el literal 0.72 de Gemini no existía: pesos reales 1.55·conf/1.10·conf).
- **ArtworkVideo**: `layers()` no escribe ambiental dentro de un `_12b` si se
  bloquea a mitad (devuelve nil); `unifiedTall` disuelve con motion blur
  horizontal las columnas de letras con detalle superior; `ambientTall` mide
  la luminancia del recorte superior real (antes leía el borde inferior).
- **NowPlayingModel**: preview sin imagen lanza error (no PNG transparente);
  portada base cacheada por id; `cost:` en setObject.
- **WebShell**: proxy débil de mensajes (sin ciclo), fondo negro + sin gestos
  hacia atrás, `refreshDownloadsCache` fuera de main, `seekToEnd()` throwing
  y `safeName` sin ocultos.
- **LocalServer**: Host obligatorio (adiós bypass HTTP/1.0), 204 a favicon,
  `seekToEnd()` throwing.
- **MusApp**: los 8 barridos históricos → uno consolidado v22 en utility
  (+ limpieza de `mus-chunk-*.tmp`).
- **LocalPlayer B1/B2/B3/B5**: `resolvedFullBleedNow` con chequeo O(1) en
  disco del `_b`; `setMediaInfo` conserva imagen/decisión si es el mismo
  álbum; `failedNotified` en fallo inmediato de `play()`; el timer de 2 s ya
  no reinicia el servidor local en background (la republicación se conserva).

Pendiente en dispositivo: online bloqueado 3–5 min con 3:4 (el objetivo),
avance fin→siguiente en streaming, next/prev/seek de Lock en streaming,
pausa al bloquear sin corte, DJ intacto (sigue SDK), Connect externo intacto,
caída a SDK con el toggle OFF. Limitación conocida: si el WebContent está
dormido al terminar un tema stream, el avance depende del callback de fin
(sin espejo nativo); al volver a primer plano se reconcilia por localState.

## §37 Lock sin «Spotify Embedded»: desarme web + JS diferido + commit atómico + precalentamiento (Texto 12)

Síntoma: al tocar controles en el Lock se perdía el extendido 3:4 y aparecía
«Spotify Embedded» como título, en online y offline. Causa: WebContent y el
nativo competían por NowPlaying/MediaRemote. Parche de Gemini verificado con
2 agentes (contextos exactos casi todos; símbolos nuevos creados) e integrado
con adaptaciones:

- **JS**: `clearWebMediaSession`/`disarmWebMediaForNative`/`rearmWebMediaForSdk`.
  Al entrar en local/streaming se pausa el guardián, todo audio/video del DOM
  (salvo `localAudio`), se pausa el SDK y se anulan metadata/handlers web;
  `pushMedia` en `localMode` no publica sesión web (solo nativo) y acepta
  `force` para reaplicar en online SDK; `registerMediaSessionHandlers` y los
  `setPositionState` de tick/visibility se silencian en local. **No** se
  blankea el iframe ni se hace disconnect(): el iframe es del SDK (sin handle
  nuestro; blankearlo destruye el reproductor) — verificado Texto 12.
  El rearm es solo de handlers (inocuo en los 11 call-sites de stopLocalAudio).
- **WebShell**: en offline bloqueado no se despierta WebContent — `onEnded`/
  `onError` van a `pending*` hasta `didBecomeActive` (los streams no se
  difieren: JS avanza su cola), `onTallReady` solo en foreground sin nativo,
  y `push()` guarda sin evaluar en background para telemetría, offline y
  localState nativo (`replayPending` lo reenvía al desbloquear). Tras un
  comando remoto online exitoso, `reassertTopSession(true,true)` con debounce
  de 220 ms para pisar el pulso del iframe de la misma pista.
- **LocalPlayer**: `deferPublish` (commit único en playMirror/fallbacks/
  playOnlineStream/setMediaInfo: nada de publicar metadatos desnudos a mitad
  de transición); `syncModel27` en gate reutiliza también `tjURL` y
  `fullBleed` de la última foto buena (`lastGoodFullBleed`); centro clásico
  conserva los clips animados de la última foto buena durante el hueco de
  carga y, si bloqueado falta el .mp4, sirve el `_tall12` estático en disco;
  `scheduleRemoteReassert` (220 ms) tras todo comando del Lock;
  `requestPrimary27(force)` intenta también bloqueado; no se codifica .mp4
  en background (`ensureAnimatedClips`/`generateClipsDetached`, el tall
  estático sí se escribe siempre); `preheatNeighborsInForeground` genera en
  artQueue los clips de N+1/N−1 (espejo offline y vecinos online §36).
- **NowPlayingModel**: sin clip animado pero con `_tall12` en disco, la
  portada base es el tall estático (id `-ts` cacheado aparte).

Pendiente en dispositivo: offline bloqueado (play/pause/next/prev/scrubber
sin perder 3:4 ni ver «Spotify Embedded»), streaming online bloqueado, salto
a pista sin .mp4 (debe caer a tall estático sin colgar), y vuelta a DJ /
Connect externo con el SDK reconectando limpio.

## §38 Controles online por espejo/shared y fin del envenenamiento 3:4→1:1 (Texto 14)

Diagnóstico confirmado en código (2 agentes): (A) streaming — next/prev/fin
dependían de JS con WebContent suspendido (espejo vacío a propósito en §36);
SDK en iOS 27 — shared() sin targets cuando currentFile="" y handlers web
anulados en §37 no siempre re-registrados. (B) 3:4→1:1 — Vision en background
devolvía false y envenenaba resolvedCache (sufijo _a sin fichero mientras _b
sí existe), AnimatedArtwork [.square] solo cacheado por SpringBoard, mismo
álbum recargando portada en cada pista, y N+2 sin clip bloqueado.

- **Espejo nativo para streams**: `MirrorTrack` extensible (q/id/lf opcionales;
  el JSON offline no cambia) + `hist` en el espejo. JS publica hasta 40
  adelante/20 atrás en `enterStreamMode` (`publishStreamMirror`, con lf =
  copia local vía findLocalHit). Swift resuelve next/prev de stream por espejo
  (`playMirror` reproduce online 100% en Swift o local si lf existe) y el fin
  de pista bloqueado avanza solo (el observer ya suprimía onEnded si avanzó:
  sin doble conductor; en foreground sigue mandando JS). Al desbloquear,
  `localSyncTick` adopta el token `stream:m.<id>` (índice real en JS +
  republica espejo) igual que adopta ficheros offline.
- **Online SDK**: targets también en `MPRemoteCommandCenter.shared()` en
  iOS 27 (guardados con `webOnlyOn27`: se ignoran con pista nativa, donde
  `NowPlayingModel.commands` manda) + dedupe JS de 180 ms entre MediaSession
  y shared() + re-registro de handlers web en pushMedia al salir de
  `localMode` (`__msHandlersCleared`).
- **Disco manda**: `existingTallClip` (b→fullBleed, a→ambiental) es la fuente
  de verdad en syncModel27 (sufijo y tjURL), en resolveFullBleedAsync (con
  guarda: nunca Vision en background) y en el early-return de
  ensureAnimatedClips. Nunca se publica AnimatedArtwork solo [.square].
  setMediaInfo no recarga la portada si es el mismo álbum y ya hay imagen.
  Precalentamiento hasta 3 portadas distintas adelante (+N−1) según térmica.

Pendiente en dispositivo (+ debugRing: 5 toques carátula → Dispositivos):
online streaming y SDK bloqueados (play/pause/next/prev/seek responden),
avance de fin bloqueado en streaming sin despertar JS, álbum offline sin
caídas a 1:1 (mismo álbum y salto rápido N+2), DJ/Connect intactos.

## §39 Controles online: sin filtro shared, espejo que sobrevive al arranque y cola hidratada (Texto 15)

Diagnóstico (5 causas acopladas, verificado con 2 agentes sobre 597f5c9):
el filtro `webOnlyOn27` de §38 descartaba toques entregados al centro
compartido en streaming; durante la resolución Innertube, `pushLocalState`
emitía "none" (currentItem nil) y el item anterior seguía sonando hasta
adjuntar el nuevo; la primacía/carga corría antes de fijar `currentFile`;
la cola stream podía quedarse en 1 pista (conversión onState) y next/fin
morían ahí; y al volver a SDK los handlers web podían no re-registrarse.

- **Centros de comandos**: sin `shouldIgnore` — sesión del framework y
  `shared()` registran los mismos targets con `.isEnabled = true`, todo
  delega en `handleRemoteCommand` (el toggle se convierte a play/pause
  nativo o `togglePlayPause` a JS) y hay dedupe Swift de 180 ms en la
  cabeza de `handleRemoteCommand` (log `cmd-dedupe=`), además del dedupe
  JS de §38.
- **Arranque de stream**: `streamRequestID` descarta resoluciones obsoletas;
  `isResolvingStream` hace que `pushLocalState` emita el token (nunca
  "none") y que `resume()` durante la resolución mantenga la intención;
  `resetPlayerPreservingMirror()` pausa/vacía el AVPlayer sin tocar el
  espejo; se reclama sesión, se configuran comandos, `pushLocalState` +
  `publish` + primacía al arrancar y `configureRemoteCommands` al adjuntar
  el item respetando `userWantsPlaying` (pausa durante la resolución ya
  no arranca sola). `stop()` invalida la resolución en vuelo.
- **JS**: el espejo se publica tras `playOnlineStreamNative` (con bolsa de
  aleatorio en `buildStreamAheadBehind`); `__localLaunching` vive hasta que
  `localSyncTick` confirma el token (timeout 12 s); si la cola queda en
  ≤1 pista, `ensureStreamQueueFromContext` la hidrata desde el contexto
  (`fetchContextTracks`) o desde `/me/player/queue`, y reintenta next/fin.
  Rearm con guardián al volver a SDK; shuffle/repeat online republican el
  espejo al instante.
- Sin cambio: `execMediaCommand` ya intentaba el evaluate también
  bloqueado (verificado); no hay `localState()` síncrono en Swift (JS lee
  la caché de push), por eso la guarda va solo en `pushLocalState`.

Pendiente en dispositivo (+ debugRing): playlist online desbloqueada y
bloqueada (pause/play/next/prev/seek/fin; `cmd=next … res=false lista=39`
nunca lista=0), doble next rápido bloqueado (N+2 sin quedarse en N+1),
online SDK/DJ sin doble salto, regresión offline intacta.

## §40 Online que sobrevive al bloqueo: bgTask al resolver, primacía reafirmada y SDK directo (Texto 17)

Gemini acotó 5 causas con el paquete de d908c43; verificado con 2 agentes
(el 2B de Gemini era redundante: pauseSpotifyFirst ya tenía race de 700 ms):

- **Suspensión al saltar de pista bloqueado**: `playOnlineStream` abre una
  `UIBackgroundTask` (25 s) para resolver+adjuntar, y el reset mantiene el
  keepAlive sonando durante el hueco (antes: cero audio = congelación). Si la
  resolución falla bloqueado, salta sola a la siguiente del espejo (errStreak
  <3) en vez de morir. Al sonar de verdad (hook en el timeObserver .playing)
  se sueltan bgTask/keepAlive y se reafirma sesión+primacía.
- **Primacía que no se perdía**: `requestPrimary27(force)` con petición en
  vuelo deja `pendingPrimaryForce` y se reintenta al terminar la anterior.
- **setMediaInfo deja de pisar el stream**: en `stream:` se ignora entero (el
  estado ya viene de playOnlineStream/playMirror) y `markPlaying` desde JS
  solo aplica en modo web.
- **Cola completa siempre**: Liked Songs desbloqueado en playTrackSmart,
  listas >100 ya no se descartan (cola = pista + lista), la auto-conversión
  captura `/me/player/queue` ANTES de pausar Spotify, la hidratación cubre
  colección (`fetchPaged('/me/tracks')`) y la última vista
  (`window.__lastViewTracks` desde renderPlaylist/renderLiked).
- **Camino SDK usable bloqueado**: `spotifyControl` ya no mata el keepalive
  si nunca hubo local, y con el SDK de este equipo activo controla directo
  por socket (`sdkPlayer.pause/resume/nextTrack/previousTrack/seek`,
  con wantPlay efectivo y guarda DJ), cayendo a REST solo si rechaza.

Pendiente en dispositivo: playlist online (incl. Spotify/Liked) bloqueada
con pause→play→next×2→prev y fin de tema; debugRing con los nuevos
marcadores `stream-start lista=… bg=true`, `stream-ready`, `stream-err`,
`cmd-dedupe` si algo falla; regresión offline.

## §41 Bucle de sesión roto, local-primero dentro de la playlist y pausa limpia (Texto 19)

El volcado del iPhone (22:45:37→41) confirmó streaming activo pero con
`keep=2→0` y `cs=false` 1 s después, rescates YT invadiendo y el debugRing
inundado. Verificado con 2 agentes sobre a334f16; integrado adaptado:

- **Bucle infinito §40 roto**: el hook de .playing disparaba cada 0,5 s
  porque `setKeepAlive(false)` en background solo programa apagado a 600 s.
  Ahora manda `streamTransitionActive` (una sola vez vía
  `endStreamTransition`) y `didEnterBackground` no enciende keepAlive con
  nativo pausado sin transición.
- **Local-primero sin romper la playlist**: una copia descargada dentro de
  una playlist online suena como `.m4a` pero con `currentFile="stream:…"`
  (prefijo interno `__local__:` en la query), conservando cola y espejo;
  `playStreamAt` ya no vacía `__streamQueue` ni sale a `playLocalFile`, y
  `playTrackSmart` no cortocircuita a local si hay contexto+streaming.
  `playMirror`/`advanceNativeIfNeeded` conservan el token (repeat-track en
  stream bloqueado incluido; hist con lf).
- **Next rápido y pausa sólidos**: colas separadas play(4)/prefetch(1) con
  debounce de 1,2 s y cancelación real (search propaga shouldCancel hasta
  httpPost; poll de semáforo 150 ms); `pause()` apaga transición+reassert;
  `resume()` relanza la resolución si el item cayó; `play(fileName:)` limpia
  estado de stream al salir de él.
- **Rescates YT fuera de localMode**: guarda en `playYouTubeInstead` y en
  sus disparadores (poll detectores, sdkWatch, playback_error) con recheck
  tras await — nada de descargas ni toasts falsos durante streaming.
- **3:4 y cabos offline**: `resolveFullBleedAsync` devuelve si lanzó trabajo
  (loadArtwork/willEnterForeground no codifican antes de la decisión);
  `pruneArtworkCache` agrupa por hash protegiendo álbumes `alb-*` offline
  (solo purga offline si sigue >200 MB); `framework27` dedupado (30 s o
  cambio de firma) con `tall=`/`sq=`/`anim=`; media-services reconstruye
  streams con copia local desde disco.

Pendiente en dispositivo: playlist online mixta bloqueada (next×3 rápido →
pause → play → prev, siempre dentro de la playlist), offline con fin de
pista en álbum, y debugRing ya sin spam (`stream-start/stream-local/
stream-ready`, `framework27 … tall=… anim=…` legible).

## §42 Primacía sin robo clásico, dedupe play/pause unificado y preheat amplio (Texto 21)

La captura (1:1 + 0:00 + ❚❚ tras 1-2 saltos online bloqueado) y el código de
f1214e8 confirman tres cosas (verificado con agente): el toggle se traducía
a play/pause ANTES del dedupe (la 2ª entrega leía isPlayingNow ya volteado y
rebotaba), `claimAudioSession` activaba la sesión clásica
`MPNowPlayingSession` en cada claim nativo (en la ventana 0:00 SpringBoard
mostraba la tarjeta clásica 1:1), y el preheat de arranque corría antes de
que JS publicara el espejo (aunque `setNextLocal` ya precalienta al llegar).

- **Dedupe unificado 350 ms** para el grupo play/pause/toggle: el toggle ya
  no se traduce en el target; `handleRemoteCommand` traduce a
  `effectiveCmd` DESPUÉS de ambos dedupes (180 ms por string + 350 ms por
  grupo), así la doble entrega sesión+shared no rebota pause→play.
  `pause()` además cierra la transición en todo modo nativo.
- **La clásica ya no roba el Lock**: con iOS 27 + npModel + pista nativa,
  `claimAudioSession` no llama a `becomeActiveIfPossible` de la sesión
  clásica (queda el setActive de AVAudioSession). Y `playOnlineStream`
  pide primacía force una sola vez por pista al sonar de verdad
  (stream-ready), sin depender del tick.
- **Preheat**: ventana por térmica — 6 adelante en streaming con teléfono
  fresco, 3 en fair/local, 1 en serio/crítico/low-power.

Pendiente del iPhone: confirmar si en 0:00 sonaba o estaba muda y cómo
reaccionaba Pausa; si reaparece 1:1, el log ya trae `cmd-dedupe`,
`primaria=`, `tall=` por pista para cerrar el último cabo.

## §43 Descargas que guardan, 3:4 online que promueve y Lock de sesión larga fiel (Texto 22)

Verificado con 2 agentes sobre 59bdc38. Confirmado: el timeout de
`Innertube.request` ya era por deadline (105 s; el poll de 0,15 s no lo
acortó), WebM ya se filtraba por cliente y `track.headers` ya viajaba por
chunk; lo roto era el poll de 2 s del chunk, la lista asíncrona con carrera
frente al `doneName` de JS, `saveFile` con `true` fijo, el gate sin timeout
y la codificación de la pista actual bloqueada por `isBackgrounded`.

- **Descarga/guardado**: poll del chunk a 150 ms; reintento 403 con
  `&range=` también en la URL; guarda de tamaño >0 antes del move atómico;
  errores de descarga al debugRing como `dl-err`. La lista de descargas se
  refresca síncrona al terminar (sin carrera con JS). `saveFile` devuelve
  el resultado real por reply (límite jpg 5 MiB, log `save-err`), y
  `saveCoverForTrack` lo awaita de verdad. `storeDlMeta` purga claves
  `lrc:` y reintenta ante cuota llena.
- **3:4 online**: las portadas ya venían todas en 640 por `streamTrackCover`
  (verificado, sin cambio). Al terminar el clip vertical se invalida la
  firma, se publica y se pide primacía (una vez); banderas por pista en el
  timeObserver (`primaryPromotedFile`/`animPromotedHash`) promueven la
  tarjeta al sonar y al aparecer el tall sin bucles. La pista actual puede
  codificar bloqueada (`allowBackground` en makeClips, salvo térmica
  crítica); los vecinos siguen bloqueados en prefetch.
- **Sesión larga en 2.º plano**: `setNextLocal`/`setMediaInfo` de JS se
  ignoran con audio nativo en background (Swift manda); al volver a
  foreground se hace `pushLocalState` inmediato. Gate de `syncModel27`
  con timeout de 1,5 s (el título nuevo nunca queda pegado tras la foto
  vieja) y `loadArtwork` con timeout de 10 s + publish en fallo de red.
  Firma web de dedupe con currentFile/artwork/tall. Espejo stream a 80
  pistas. `resume()` con pausa >8 min o item failed relanza el stream
  con URL fresca desde el segundo actual.

Pendiente en dispositivo: descargar 2 canciones (aparecen con portada,
sobreviven a reabrir, suenan en modo avión); playlist online Play→2 s→
bloquear→Siguiente×3 en 3:4 con controles sanos; sesiones largas
bloqueadas con título/portada/barra fieles a lo que suena.

## §44 Auditoría completa: render real en background, sin carreras al desbloquear y disco mandando (Texto 23)

Gemini auditó el snapshot entero (14 bugs); verificado por lectura directa
del repo (los agentes se interrumpieron; cada bloque se contrastó con el
código real antes de tocarlo). Hallazgo central confirmado: `render()` de
`ArtworkVideoMaker` ignoraba `allowBackground` (abortaba siempre en
background) y `makeClips` disparaba `onTallDone` aunque no escribiera
nada — el fix de §43 para la pista actual era inoperante.

- **ArtworkVideoMaker reescrito**: `render` devuelve Bool real y respeta
  `allowBackground`; `onTallDone` solo si el tall se escribió; escritura
  atómica con `replaceItemAt` (fallback remove+move); el JPEG tall se
  genera desde el mismo Layers; marca `.nv` para `_a` provisionales sin
  Vision (se reevalúa al despertar y se retira el `_a` al llegar el `_b`).
- **WebShell sin carreras**: el timeout del shim resuelve `''` en vez de
  colgar la Promise; `push()` se aplica inline si ya está en main y
  `didBecomeActive` fuerza `forcePushLocalState()` antes de replay+foreground;
  reintentos de fin con identidad de fichero; `webView` opcional en los
  evaluate calientes; `saveFile` decodifica/escribe en cola utility y
  responde en main (sin bloquear la UI con hasta 5 MiB).
- **LocalPlayer**: `gateHash` (el gate vencido publica título real con
  artID `-pending` sin envenenar lastGood); fallo de ítem bloqueado avanza
  por espejo o libera con `onError` (sin rescate falso); fin de stream sin
  espejo mantiene bgTask para que JS avance; `startedAt` no corre en vacío
  al resolver; resets de promoción/pausa por pista; Prev fiable también en
  stream; repeat-context de un tema en stream; dedupe único de renders
  (`generatingHashes` compartido, nombre resuelto en foreground); disco
  manda en la ruta clásica `animatedArtwork`; mediaServices reconstruye
  con `pendingStartMs` (sin seek prematuro) y relanza el stream si no hay
  URL, o usa la copia local si la hay.
- **LocalServer/MusApp**: `bind()` con NSLock (sin carrera ok/signaled al
  vencer el timeout), `Cache-Control: no-cache` en `art-*` (un tall
  regenerado ya no queda congelado en WebKit), timeout idle de conexión
  30 s (auditoría propia), y limpieza de `.tmp-*.mp4` huérfanos al arrancar.

Auditoría propia adicional: 0 force-unwraps/`try!` en todo el shell Swift;
sin otros riesgos nuevos claros (JSON.parse de JS concentrado en rutas con
try/catch; el resto ya cubierto por §36–§43).

Pendiente en dispositivo: playlist online bloqueada (next/prev/pausa/fin
sin perder 3:4 ni soltar la sesión), desbloqueo tras horas en 2.º plano
con título/portada fieles, y descargas offline intactas.

## §45 Auditoría #2: carreras de estado, metadatos que sobreviven y búsqueda que acierta (Texto 24)

Segundo auditor sobre 59bdc38 (6 de sus hallazgos ya estaban en §44) + 8
nuevos, verificados por lectura directa del repo:

- **Carrera de datos en streams**: `streamRequestID`/`currentFile`/
  `prefetchRequestID` se espejan bajo `streamStateLock` (didSet + lecturas
  con lock en `cancelCheck`/`shouldCancel` de prefetch). Sin locks anidados.
- **Pool cooperativo libre**: `ensureAnimatedClips` deja `Task.detached`
  por `artQueue` serie (utility) con `defer` que siempre libera el
  `generatingHashes` en main. `makeClips` sigue recibiendo
  `allowBackground` explícito en ambas llamadas a `render` (§44).
- **Metadatos que sobreviven**: `hydrateDlMeta()` en lotes de 6 restaura
  `dlmeta:` desde el sidecar `.dlmeta.json` tras purga de localStorage
  (hook único en el primer `refreshDownloads()`); `deleteDownload` borra
  también el sidecar. Letras ya cacheadas se persisten a `.lrc` en disco
  (`ensureLyricsCached` con helper UTF-8 moderno).
- **Descarga con cancelación real**: puente `ytCancel` (shim + caso Swift
  sobre `cancelDownload` existente); ambos bucles JS cancelan al vencer
  el deadline sin respuesta antes del siguiente candidato.
- **Búsqueda que acierta**: ranking por score (cobertura de tokens
  título+autor, duración, penalizaciones) con orden estricto y desempate
  por índice, 5 candidatos; `params` de YTM sin codificar; la ruta usada
  (ytm ok / ytm fallback) queda en el debugRing; query JS con nombre
  limpio (sin feat/remaster en la búsqueda, sin penalizar «live» legítimo).
- **Servidor local**: 304 con ETag + `no-cache` (deja de reenviar el mp4
  entero en cada petición sin congelar regenerados); nombres con punto
  inicial recortados en `sanitize`/`sanitizeFileBase` con fallback común
  `track`; reemplazo atómico de descargados con `replaceItemAt`;
  decodificación `%` ya única en `safeName` (verificado, sin cambio).

Pendiente en dispositivo: salto rápido ×5 online sin calor ni atascos;
borrar localStorage y relanzar (metadatos restaurados); descargar una
canción ya escuchada online (letra en disco) y borrarla (sidecar limpio);
buscar un vivo y un remasterizado mirando `ytm ok/fallback` en el log.

## §46 Segunda auditoría externa: STARBOY con márgenes Vision, promoción por disco y cero carreras (Texto 25)

Segundo auditor independiente sobre 9c50646 (8 hallazgos nuevos; los de la
primera tanda ya estaban en §44/§45 y no se repitieron). Verificado por
lectura directa de cada bloque antes de tocarlo:

- **STARBOY (P0)**: `topDetailU > 40` era inalcanzable con tipografía limpia
  (real ~4–12): el fade quedaba en 230 px diluyendo el título y nunca se
  aplicaba el blur horizontal (rayas al reloj). Ahora manda la fracción de
  bordes (`edgeFrac > 0.025` o detalle > 12, en unifiedTall y ambientTall),
  `Decision` expone `topSafeFadeFrac`/`hasTopTextOrFace` desde las cajas
  Vision (el fade se acorta justo sobre el margen libre del título), una
  dilución cromática vertical hacia el color de esquinas mata la columna
  estirada, y las caras se filtran por confianza ≥ 0,40 con peso proporcional.
- **Atasco 1:1 (P0)**: `MusicContent.id` cambia a `-anim` al aparecer el
  clip (SpringBoard reevalúa el layout); `artQueue` pasa a `OperationQueue`
  serie con prioridades (actual `.veryHigh`, vecinos `.low`, poda
  `.veryLow`) vía `enqueueArt`; `animPromotedHash` corre también offline;
  la ruta clásica solo publica `1x1` si hay `3x4`.
- **Carreras**: `streamRequestID`/`currentFile`/`prefetchRequestID` se
  espejan bajo `NSLock` (didSet cortos) y los cancelCheck leen el espejo;
  `mediaServicesWereLost` ya no reconstruye con el demonio caído (solo
  snapshot; reconstruye Reset, con relanzamiento si no hay URL/copia);
  `markPlaying` no arranca el reloj resolviendo; `elapsedNow` respeta
  `pendingStartMs`; `waitingTicks` se resetea en playing/paused.
- **Red**: rango también en la query sin re-escapar firmas y un 200 con
  `&range=` ya no trunca ni termina la descarga en 1 MB; temporales de
  chunk limpiados también en fallo de red; `streamCache` se invalida ante
  fallo de stream (cambio WiFi↔5G) y poda expirados al insertar;
  `ensureVisitorData` propaga cancelación en la búsqueda general.
- **WebKit/servidor**: callbacks del scheme handler siempre en main
  (sin lock, sin llamadas desde global); `pendingCache` no hereda
  `dl:`/`search:` viejos tras reload y acota `dl:` a 24; `fire()` para
  llamadas sin retorno en el shim; puerto 8787 también en el fallback;
  timeout de cabeceras cancelable en la cola del servidor; ETag con
  milisegundos + 304; sin Content-Length en 204/304; `.nv` conservados
  en el barrido v22 y limpiados con su grupo en la poda.
- **Gate sin envenenar**: al vencer por hash cambiado, el artID es
  `-pending` y no se actualiza lastGood; un fallo de red deja latch
  (`artworkFailedHash`) para publicar el título real al instante.

Pendiente en dispositivo: STARBOY tras regenerar portadas (título nítido,
sin rayas al reloj); salto N+2 bloqueado expandiendo; WiFi→5G a mitad de
stream; log con `ytm ok/fallback` en búsquedas.

## §47 Auditoría completa del <script> (Texto 25 + bloque medio): carreras, OAuth y controles finos

Con el bloque medio entregado, Gemini cerró la auditoría JS sobre e484573;
verificado bloque a bloque contra el repo e integrado (lo ya presente en
§40–§46 no se duplicó):

- **Carreras de arranque**: `__localLaunching` vive hasta confirmación del
  token o timeout de 8 s (enterLocalMode ya no lo limpia síncrono);
  `enterStreamMode` sin doble seek y con `__localEnteredAt` fresco; la
  intercepción onState revalida identidad tras los awaits y ajusta la
  posición por el tiempo transcurrido.
- **Sesión/OAuth**: `logoutSpotify` reinicia `__sdkInitStarted`, para el
  audio local, cierra panel/home y limpia página/tokenRefresh/flags
  (helper `clearPageCache`); `forceRelogin` comparte la limpieza;
  `spotifyLogin` no deja `__loginInFlight` colgado (Tizen/cancel/sha256 fail),
  decodificación de código/state a prueba de excepciones, intercambio con
  timeout y reintento posible, CSRF también si `state` viene vacío.
- **Bloque medio**: el guardián no puede rearmarse ya dentro de `localMode`
  (promesas `play()` pendientes se re-pausan al resolver); `recoverLocal`
  re-chequea modo/sesión tras cada await, `status 0` ya no es éxito, sin
  play vacío ni offset en contexto artist, y `on404Retry` sin doble
  reconexión; transfers actualizan estado Connect al instante y en orden
  correcto (parar local → guardian → SDK); foreground sin despertar el
  guardián en pausa ni reconectar con el token caducado.
- **Controles**: play/pause en localMode sin título ya no caen al vacío;
  Prev reinicia una sola vez (posición local actualizada); seek saneado
  en todos los caminos; fast-path SDK exige `hasTitle`, usa `seekMs`
  saneado y conserva `on404Retry` en su fallback; confirmación tardía
  única y cancelada al entrar en nativo o cerrar sesión.
- **Poll/UI/letras**: `pollPlayer` en local respeta sesión y backoff 429;
  `playBody` no pisa `localMode` y usa duración del track; Aleatorio de
  playlist usa `playContext(..., {shuffle:true})` en ambos caminos;
  `heroFocal` aplica su caché; `loadLyrics` no pisa mensajes ajenos;
  `fetchOneLrc` respeta el cortacircuitos 429; cola visible también en
  local (stream y descargas) sin consultar a Spotify; volumen por clic
  proporcional; Escape cierra lo superior; `vividTV` a prueba de colores
  no-hex; `@keyframes fadeIn` único; hash sin literales BigInt (parsea en
  Tizen viejo); `__tallReady` no-op (el tall lo sirve Swift desde disco).

Pendiente en dispositivo: login/logout completos sin SDK muerto, controles
del Lock online/offline repetidos con el guardián ya mudo, Aleatorio de
playlist en streaming, y cola visible en local. Si Gemini entrega el
archivo completo parcheado, se reconcilia contra esta §47 antes de
sustituir nada.

## §48 — Modo Connect Nativo (Alexa con 3:4 y Lock instantáneo) + Smart Crop v13

Base `a0eac8f` (§47) + árbol v13 sin commitear hasta este punto. Dos auditorías
externas (Capa 1 JS + Capa 2 Swift) verificadas contra el repo y adaptadas a
§44–§47 (sin repetir lo ya presente):

- **Origen `remoteConnect` en Swift (`LocalPlayer`)**: `connectActive` +
  `ownsNowPlaying27` (fichero local/stream **o** Connect). `claimAudioSession`
  no toca la sesión web con Connect pero reclama `becomeActive` clásico solo
  sin `npModel`; `publish()` sincroniza el modelo 27 con Connect y publica
  también por el centro clásico; `requestPrimary27`/`refreshElapsed`/
  `scheduleRemoteReassert` tratan Connect como fuente nativa.
- **Poller nativo**: burst tras entrar/comandar (450 ms → 3,6 s), poll al fin
  de pista, cola N+1/N+2 precargada (`fetchConnectQueue`), token por puente
  `setSpotifyAuth` con refresco a demanda (`onNeedSpotifyToken`), descarte de
  fotos anteriores a un comando (`connectCommandSeq`), 401/429 con backoff,
  3×204 = fin de Connect, y cesión limpia si la reproducción vuelve al SDK
  local (`movedLocal`). Payload crudo a JS vía `JSONSerialization` (el
  paquete lo intercalaba sin escapar y rompía `JSON.parse`).
- **Keepalive silencioso solo mientras Alexa suena** (`keepAlivePlayer` en
  `.playback`, ya pre-arrancado); en pausa, ventana de cortesía de 120 s.
  Interrupciones, quitarse los AirPods y `mediaServices` **nunca** pausan a
  Alexa: solo ceden/recuperan el looper. `setMediaInfo` ignorado en Connect;
  `clearMedia` conserva la tarjeta en background; `stop()` no mata el
  estado Connect cuando JS transfiere fuera.
- **Capa 1 JS**: estado Connect canónico (`enterConnectNative`/`exitConnectNative`/
  `__connectNativeState`); `pollPlayer` entrega el mando a Swift al detectar
  dispositivo externo y programa el poll al fin de pista; `expectTrack` ya no
  secuestra Alexa a YouTube a los 2,5 s (bug extra del auditor), igual que
  `isExternalConnectActive()` ya no exige `localDeviceId` (bug extra en frío);
  `recoverLocal`/`on404` enjaulados; `devIdSnap` nunca apunta al teléfono si
  manda un externo; `spotifyControl` rutea el transporte directo a Swift,
  errores REST ≥300 visibles y sin ciclar `keepalive.wav` al pausar;
  foreground sincroniza foto+token sin despertar el guardián web. Enlaces de
  salida: `enterLocalMode`/`enterStreamMode`/DJ/`transferLocal` salen de
  Connect limpio; `logoutSpotify` sale con tarjeta limpia.
- **Smart Crop v13** (árbol previo, mismo commit): motor Hybrid v13 local
  (márgenes Vision, `trimmedContent` en `normalized`, dither anti-banding) y
  sufijos `tall13`/`3x4v13` en Shell; `disco manda` invalida v12.

Pendiente en dispositivo: transferir online→Alexa (Lock 3:4, `connect-enter`,
`framework27 file=conn:... tall=true`), bloqueo >2 min con cambio de tema por
voz, transporte desde el Lock bloqueado (`connect-cmd ... -> 204/200` sin
404 ni secuestro), llamada/Reel o AirPods fuera sin pausar Alexa, vuelta a
«esta pantalla»/offline sin residuos, y STARBOY con `reason=` de v13 tras
«Regenerar portadas».

## §49 — Un solo poller Connect, tolerancia a item:null/204 y UI optimista (sin compilar aún)

Sobre `fb18e00` (§48). Auditoría externa de 6 fallos verificada contra el repo;
aplicada **sin compilar** (pendiente `./scripts/sync-web.sh` + verify + CI):

- **Doble poller**: con Connect Nativo, `pollPlayer()` queda vigilante (solo
  respalda si Swift lleva >18 s sin latido `__connectLastStateTs`) y el poll
  principal pide `additional_types=track,episode`; sin `item` nunca se llama
  a `onState` (ni en `pollPlayer` ni en `__connectNativeState`). Adiós 429.
- **Swift**: `additional_types=track,episode` también en `pollConnectNow`;
  `item:null` reintenta (1,4 s ×3, luego 4,5 s) sin vaciar UI; `204` tolerante
  (pausa reflejada a los 3, fin de Connect recién a los 12, 429 logueado
  `connect-429`); cada foto a JS lleva `ts` y se serializa con
  `JSONSerialization` (adaptación: el paquete intercalaba crudo sin escapar).
- **Caché/token**: `ended`/`movedLocal` ya no quedan en
  `pendingCache["connectState"]` (se limpia al entrar/salir y en JS vía
  `__bridgePush('connectState','')`); el refresco usa
  `window.__refreshSpotifyTokenForNative` (la versión anterior buscaba
  `window.spotifyToken`, que puede no ser global); fotos con `ts` >15 s o
  anteriores a la última aplicada se descartan en JS.
- **Sincronía app↔Swift**: `connectPoke()` (burst limpio tras elegir pista/
  playlist/shuffle/volumen desde la app) disparado por tap en `spotifyApi`
  para toda mutación `/me/player*` 2xx y al transferir a un externo;
  `enterConnectMode` con el mismo dispositivo ya no pisa el estado de Swift
  y limpia `localState` (push "none") al entrar. `play` desde el Lock sin
  `device_id` primero (403 en Echo activa; el reintento 404 ya existía).
- **UI optimista**: `spotifyControl` en Connect actualiza al instante con
  `resync()` (adaptación: `now()` usa `base/at` globales, no `M.at`, y no
  existe `render()` en este index), `posDirty`, `setPlay()` y `pending` 6 s.
- **No duplicado**: el reintento `device_id` de `playBody` (404/403 + descarga
  de externo) ya existía verificado; se conserva tal cual.

Pendiente al compilar: `sync-web.sh`, `verify.sh all`, CI `xcode-27`, IPA.

## §50 — Online local destrabado: fuera el secuestro Connect en pausa, reintento de stream y watchdog (sin compilar aún)

Sobre §49 (árbol sin compilar). Auditoría externa verificada contra el repo:

- **Poll/sec secuestro**: `pollPlayer()` ya solo entra en Connect con el
  externo **sonando** (`isExt && r.json.is_playing`); un Alexa en pausa ya no
  pausa el SDK ni borra el `AVPlayerItem`. `isExternalConnectActive()` jamás
  devuelve `true` en `localMode`/activo local/preferencia local, exige
  `M.playing` y baja la ventana `__lastDeviceId` a 45 s (sin la rama por
  `currentDeviceName` viejo): ya no bloquea `recoverLocal`/`on404`/
  `playTrackSmart` ni deja `devIdSnap=''` pegado. Al arrancar nativo
  (`playOnlineStreamNative`/`playLocalFileNative`), WebShell limpia
  `connectState` y avisa con `window.__exitConnectFromNative()`: Swift y JS
  salen de Connect a la vez. `exitConnectMode(..., stopKeepAlive:false)` al
  entrar en local/stream: sin doble pausa/play del looper contra
  `resetPlayerPreservingMirror`.
- **Stream robusto**: `retryCurrentStreamOnce` (un reintento por token:
  invalida caché Innertube y re-resuelve desde la posición actual) enganchado
  en `item.status == .failed`, `AVPlayerItemFailedToPlayToEndTime` y watchdog
  de arranque (10 s sin `.readyToPlay` desde el attach; si el reintento ya se
  usó, `onError` «stream colgado al iniciar»). Solo si `userWantsPlaying`.
- **Fuera el corte por altavoz**: el rescate de `timeObserver` ya no aborta
  por `routeIsSpeakerOnly()` (desenchufar auriculares ya lo gestiona
  `routeChangeNotification`); rescata directo con claim+play.
- **Sesión**: `claimAudioSession(force:)` reconfigura a
  `.playback/.default/[]` si WebKit dejó mode/opciones propios (solo force +
  fuente nativa); `play`/`playOnlineStream`/`resume` limpian
  `interruptionActive` colgada antes de reclamar.

Pendiente (orden del usuario: no compilar hasta los siguientes fixes):
`sync-web.sh`, `verify.sh all`, commit/push, CI e IPA de §49+§50 juntos.
Paquete para el auditor en `~/Descargas/mus-auditoria-online-local.md`
(Innertube completo vía `Downloads.swift` + funciones online-local); falta
su volcado `debugRing` desde el iPhone.

## §51 — Smart Crop v13b: portada intacta en ambiental + verificación del recorte (sin compilar aún)

Sobre §50 (árbol sin compilar). Paquete externo verificado contra el repo
(`SMART-CROP-V13(1).md`, `ArtworkHybridV12(2).swift`,
`ArtworkComposer-unifiedTall.swift`):

- **Composición**: `unifiedTall` nuevo — en ambiental la portada se dibuja
  una sola vez, opaca y sin máscara/fundido/oscurecido (ningún píxel suyo se
  toca aunque Vision falle). La extensión superior sale de la fila superior
  real (costura idéntica), el desenfoque horizontal crece con la distancia
  (`boxBlurRow` en CPU con σ = 1.3·d o 2.4·d si hay detalle arriba), se mezcla
  con el campo lejano (promedio 6 % superior) y se lava a esquinas; el
  oscurecido del reloj vive solo en la extensión y el dither triangular se
  aplica al cuantizar. Sin CoreImage en la ruta principal (solo queda en la
  rama de lienzo casi lleno, sobre el fondo, nunca sobre la portada).
- **Motor**: `ArtworkHybridV12.swift` reemplazado (misma API `Decision`/
  `analyze`, `revision = 13`): análisis global a 1024 px y **verificación del
  recorte** — antes de aceptar un full-bleed, OCR `.accurate` + caras solo
  sobre las franjas que se cortarían (+10 % de solape), hasta 3 rondas; si ya
  no cabe → ambiental con `reason=verify-cut`. Se omite con térmica
  seria/crítica. Se mantienen umbral relativo, lisas, marcos, letterbox,
  texto menor, caras diminutas y centrado óptico de v13.
- **Integración**: `normalized` ya envolvía `trimmedContent` y
  `normalizedForDecision` delega en él (paso 3 de la guía ya cumplido);
  `sed tall12→tall13 / 3x4v12→3x4v13` ejecutado (sin restos; el repo ya
  estaba en 13 desde §48). Ojo: v13b comparte sufijos `tall13` con la v13
  anterior — en un iPhone que ya hubiera generado tall13 viejos manda el
  botón «Regenerar portadas» una vez tras instalar.

Pendiente (orden del usuario: no compilar hasta los siguientes fixes):
`sync-web.sh`, `verify.sh all`, commit/push, CI e IPA de §49+§50+§51 juntos.
Prueba esperada: STARBOY `critical-region-cut` con título nítido, retrato
centrado `safe-joint-window`, polaroid `framed-cover`, y ninguna letra/cara
del borde superior difuminada en ambiental.

## §52 — Innertube blindado (IOS + sonda 403 + HLS + expire) y online local sin carreras

Sobre §51. Auditoría externa sobre `Downloads.swift` + funciones online de
`index.html` (verificada símbolo a símbolo contra el repo):

- **Innertube**: tercer cliente `IOS` (20.10.4) entre `VISIONOS` y `TVHTML5`,
  con cooldown por cliente (403/LOGIN_REQUIRED) y ordenación sanos→enfriados.
  `request/httpGet/httpPost` con `timeoutSec/deadlineSec` configurables
  (streaming usa 10/20-22 s, no los 30/105 de descargas; firmas compatibles
  con `DownloadManager`). `searchMusic` corrige el parseo de runs (fuera
  `"Song"`/`"12M plays"` como autor/duración; duración real vía
  `parseDurationText`) y sube `clientVersion` WEB_REMIX; respaldo de búsqueda
  general ahora `WEB` primero y `VISIONOS` solo si viene vacío, con soporte
  `videoWithContextRenderer` en `collectVideos`.
- **Resolución de stream**: `resolveAudio` elige por `audioIsDefault` y
  rechazo de DRC/dobladas (`xtags drc=1`), sonda de 2 bytes anti-403
  (`stream-probe-403` + cooldown 300 s) y respaldo `hlsManifestUrl`
  (`stream-hls-ok`) solo en streaming. Caché de stream consciente de
  `expire=` (no sirve URLs a <120 s de caducar) y tolerancia de duración
  ±60 s con fallback (`stream-dur-fallback`) en vez de descarte duro a los 25 s.
- **Online local sin pisadas**: `localSyncTick` ya no hace `resync` con el
  `localState` viejo mientras hay lanzamiento en curso;
  `enterStreamMode` limpia la caché `localState`, pausa Spotify sin esperar
  (fire-and-forget, 700 ms fuera del arranque) e hidrata la cola en segundo
  plano; `playTrackSmart`/`playContext` no bloquean tras `await` (750 ms de
  carrera + guarda `__transportGen`) y no ejecutan `activateSdk()` en Connect.
- **Connect sin interferencias al elegir en la app**: `playBody` prueba sin
  `device_id` primero con Alexa activa (sin 403 de Echo) y avisa con
  `pokeConnectNative()` en vez de 3×`pollPlayer`; `stopLocalAudio()` ya no
  re-arma la MediaSession web en Connect ni para el nativo si no había local;
  `pollPlayer` refresca `__connectLastStateTs` también desde JS y el rescate
  por 204 exige >8000 ms (antes: 1 ms). `onState` acota a 1500 ms los fetch de
  contexto/cola y revalida `isExternalConnectActive()` tras los awaits.
  `spotifyControl` local con `resync()` optimista; `__localNativeError`
  limpia `__localLaunching` al fallar el token en curso.

Verificación en dispositivo (§52): 4 arranques online seguidos <2 s sin
parpadeo a pausa/minuto viejo (`ytm ok`, `stream-probe-403`→IOS/HLS si toca),
play/pause con altavoz sin corte a los 2 s, y en Alexa elegir pista tras >1 min
sin robo al iPhone ni rearme web (Lock 3:4 <1 s vía poke).

## §53 — Cascada IOS/sonda/cooldown rota, watchdog por reloj real y descargas que se guardan y aparecen

Sobre `78b5410` (§52). Auditoría sobre el código compilado exacto (paquete
`mus-auditoria-stream-descargas.md`); 5 bugs encadenados verificados:

- **Innertube**: fuera el cliente `IOS` (403 sin PO Token en directo y en
  segmentos HLS); clientes `VISIONOS-101` (num 101, RealityDevice17,1,
  visionOS 26.5), `VISIONOS-6` y dos `TVHTML5`, con cooldown por `key`.
  `probePlayable` nuevo: sonda con cabecera `Range: bytes=0-1023` (respaldo
  `?range=` solo si 400/403) y, para HLS, verificación de la playlist hija de
  audio (`#EXTM3U` + hija 200/206) para descartar falsos 200 con segmentos
  403. Cooldown solo por 403 explícito (nunca por timeout -1). `resolveAudio`
  en 2 pasadas: audio directo verificable primero en todos los clientes; HLS
  solo como respaldo ya verificado. `visitorData` con TTL 1800 s +
  `invalidateVisitorData()`; `searchMusic` sin visitorData mezclado;
  `musicItemEntry` con respaldo `playlistItemData.videoId`.
- **Descargas**: `DownloadManager.download` verifica la URL (`verifyDirectURL:
  true`, timeouts 20/45), tolerancia alineada a 35 s, reintento único ante
  403/410 invalidando visitorData, y `onChanged()` **antes** de `done:` para
  que JS lea la lista nueva. `search()` con timeouts 12/22 y log `yt-search-err`.
- **LocalPlayer**: el `addPeriodicTimeObserver` deja de disparar con el player
  parado; la salud se mueve a `checkPlayerTick(fromWallTimer:)` disparada
  también por un `Timer` de reloj real de 0,5 s y por KVO `item.status`
  (`observeItemStatus`, con desmuteo). Añade log `stream-item-failed http=`,
  rescate `waiting-stall` a los 16 ticks y `stream-ready … mime=`.
  `claimAudioSession` ya no traga errores ni marca `lastClaimAt` al fallar
  (`audio-session-err` en debugRing).
- **WebShell**: `onStatus` traza también `dl-ok`. Adaptación: el `push()`
  actual **sí** cachea siempre `dl:`/`search:` y los replaya al volver (no
  había descarte que revertir); se aplicó solo el tope de crecimiento de
  `pendingCache` (>80 → poda `dl:`/`search:` hasta 60).
- **index**: `refreshDownloads` ya no marca `__dlMetaHydrated` en frío
  (hidrata por fichero con `__dlMetaChecked`); `hydrateDlMeta` re-renderiza
  Descargas si restaura; `storeDlMeta` es async y espera al sidecar real
  (la definición compilada era síncrona); `downloadAudioFor` espera
  `storeDlMeta`, recupera del disco si el IPC se perdió al bloquear y
  re-renderiza al acabar; `renderDownloads` ordena por `ord` y deja
  «Descargado suelto» al final.

Verificación en dispositivo (§53): streaming <3 s con `stream-ok
VISIONOS-101 direct` (o 6/TVHTML5) + `stream-ready … mime=audio/mp4`;
descarga de playlist con progreso visible y cabecera por playlist en orden;
si algo rechaza, `stream-probe-fail`/`yt-playability`/`dl-err` dicen el HTTP.

## §54 — Smart Crop v13c + auditoría de descargas: la tarea de fondo ya no cancela al bloquear

Sobre `fbd5beb` (§53). **Sin compilar** (orden del usuario: compilar tras los
siguientes fixes). Incluye v13c (motor con detector de trazos finos, camino
`quiet-strips` sin Vision, `DecisionStore` persistente, alfa aplanado sobre
color medio; composición con borde superior clasificado: rampa extrapolada,
textura con blur rápido, alto contraste disuelto en ~14 px) integrada igual
que v13b, más el manejo de `decision.provisional`: `resolvedDecision` expone
la provisionalidad y `makeClips` escribe la marca `.nv` también en ese caso
(la maquinaria §44 la re-evalúa al despertar; nunca se congela una ambiental
provisional como final). El snippet de Now Playing de la guía no se aplicó:
el nuestro ya cumple (animID estable por hash+variante, preview y clip de la
misma composición, `artworkID` por hash); y no se quita el mp4 (la doc no
confirma paridad 3:4 sin vídeo).

**Auditoría de «no se guardan las descargas»** (código leído de punta a punta;
sin volcado del iPhone, orden por evidencia):

1. **La tarea de fondo mataba la descarga al bloquear**: el handler de
   expiración de `beginBackgroundTask` llamaba a `cancelDownload(id:)`. Con la
   pantalla bloqueada cada tramo es corto; una playlist moría en el primer
   track lento (y la red de recuperación JS la daba por fallida). Ahora el
   handler **renueva** (pide otro tramo y termina el anterior) en vez de
   cancelar; la cancelación solo llega por `ytCancel` explícito o por los
   deadlines internos (600 s por fichero).
2. **Stall de 30 s por track si se perdía el reply de `saveFile`**: el shim
   `call()` resolvía a los 30 s; con el trabajo WebContent suspendido el
   `evaluateJavaScript` de respuesta se pierde y cada `storeDlMeta`/
   `saveCoverForTrack` esperaba el timeout entero. Timeout del shim a 10 s.
3. **`known[]` vacío en frío**: `listDownloads()` solo leía la caché JS; si el
   primer escaneo aún no había llegado, la playlist se re-descargaba entera.
   El shim ahora dispara el refresco nativo al leer.
4. **Desalineo de sanitizado**: JS cortaba a 110 caracteres y Swift a 120 →
   `known[]`/recuperación por disco fallaban en títulos largos (re-descarga
   perpetua). JS alineado a 120.
5. **Deadline de espera JS corto**: 240 s por candidato frente a cadenas
   resolve+sonda+descarga de §52/§53 → subido a 420 s (la recuperación por
   disco al timeout se conserva).

Descartado tras leer el código: `push()` **sí** cachea siempre `dl:`/`search:`
y los replaya al volver (no hay pérdida al bloquear); `LocalServer` sirve
`.dlmeta.json` sin whitelist de extensión; la tolerancia de duración ya está
alineada (35 s descarga / 30 s resolución); `Innertube.download` maneja
200-sin-rango, 416 y tamaños correctamente.

Pendiente: compilar (§54 completo) cuando el usuario lo ordene; en dispositivo,
descargar una playlist **con la pantalla bloqueada** y confirmar en
`debugRing` las líneas `dl-ok` por tema.

## §55 — Auditoría pre-compilación (§54): sello de la renovación de fondo y throttle de escaneo

Revisión completa de los diffs §49–§54 antes de compilar, sin tocar calidad:

- **Bug real cazado**: la renovación de la tarea de fondo (§54) podía crear una
  tarea nueva **huérfana** si la expiración llegaba justo tras terminar la
  operación (nadie la cerraba). `BGBox` gana marca `done` (lock): el handler
  de expiración no renueva si la operación ya acabó, y el `defer` la marca
  antes de cerrar. Handler y cierre van serializados en main.
- **Optimización segura**: el shim `listDownloads` dispara un escaneo del
  directorio en cada llamada JS (renderizados frecuentes); throttle de 5 s en
  el shim (la lectura sigue devolviendo la caché al instante).
- **Verificado sin cambios**: símbolos externos del motor v13c intactos
  (`analyze`, `Decision`, `trimmedContent`, `revision`); la extracción
  `checkPlayerTick` + timer de reloj real + KVO en `init` quedó limpia;
  `claimAudioSession` no actualiza `lastClaimAt` al fallar y loguea el error;
  los callers de `Innertube.search/resolveAudio` siguen compatibles por los
  parámetros con valor por defecto; `storeDlMeta` async no rechaza nunca
  (los llamantes sin await son inofensivos).

## §56 — Auditoría completa (4 frentes) y cierre: un solo consumidor de fallos, Connect con época e idle real, generaciones JS, puente sin pérdidas

Sobre `ba61448`. Cuatro auditorías en paralelo; cada hallazgo verificado
contra el código antes de tocarlo (descartados los falsos positivos: el
`push()` sí cachea `dl:`/`search:` siempre).

- **LocalPlayer**: el handler `AVPlayerItemFailedToPlayToEndTime` ya no
  compite con `checkPlayerTick` (guardas de identidad del item +
  `failedNotified` compartido, y el avance nativo solo en background: un solo
  conductor por fallo). Connect pausado en background **sí llega a idle**
  (deadline absoluto de 120 s desde la pausa; los polls ya no lo re-arman).
  Época Connect: polls de una sesión anterior se descartan al completar sin
  tocar estado ni el flag. El watchdog de arranque se re-arma en `resume()`
  si el item sigue sin `ready`. Foreground ya no hace `play()` sobre items
  `.failed` (fantasma playing). El token de reintento solo se libera tras
  5 s sonando de verdad (ciclo ready→stall acotado). `claimAudioSession`
  reintenta como mucho cada 10 s también tras fallo (force sigue inmediato).
- **Artwork**: la marca `.nv` ya no se borra antes de regenerar (el `_a`
  provisional se borra y se rehace con la decisión final, también si la final
  también es `a`); fallos transitorios de Vision/raster son `provisional`
  (nunca se congelan); la caché de sesión no guarda provisionales y el disco
  (`_b`) manda sobre ella; `ensureTallJpeg` pre-chequea disco antes de repetir
  Vision y usa la marca `.nv` del clip para el JPEG `a`; no se memoizan capas
  con térmica/ahorro; la clave de preview de Now Playing incluye firma
  (tamaño+fecha) del JPEG; **el veto Y del detector de trazos estaba
  invertido** para fuentes portrait (se cortaba el borde contrario) —
  corregido; la clave de decisión persistente incluye dimensiones fuente.
- **Downloads**: una respuesta 200 en modo query-range ya no anexa ni
  trunca en silencio (reinicia/trunca y termina con su total; un 206 vacío
  es error); `visitorData` con generación (una invalidación durante un fetch
  ya no resucita el dato viejo); `resolveAudio` con tope total de tiempo y
  sonda de hasta 3 formatos por cliente (cooldown solo si todos dan 403).
- **WebShell**: fin/error pendientes solo se limpian (y solo se descartan
  comandos de avance) con entrega **confirmada** (handler obligatorio con
  throw; replay también desde `didFinish`); `debugRing` tras lock (se mutaba
  desde colas concurrentes); replay con snapshot; el timestamp de pulsación
  del Lock se captura una vez (el TTL ya no se reinicia al despertar).
- **index**: el eco pausado del SDK ya no reclama el dispositivo local en
  Connect (ni alimenta la intercepción local, que además exige `m.playing`);
  `playBody` solo para lo local que sonaba **al entrar** (snapshot de
  generación); la hidratación de cola revalida token/gen antes de asignar y
  limpia su caché en `finally`; `recoverLocal` invalidable por generación
  (transferencias y plays locales/DJ la suben); `playLocalFile`/DJ suben
  `__transportGen`; `enterStreamMode` espera la pausa acotada (400 ms) solo
  con SDK local activo y baja la flag de reanudación tras pausar; la
  auto-conversión en `onState` no resucita si pausaste/saltaste durante el
  fetch; el rescate YT revalida token/modo antes de sonar y las
  transferencias cancelan rescates en vuelo.

Pendiente medido (no aplicado, riesgo > beneficio sin dispositivo): canal de
croma en el camino rápido `quiet-strips` (texto isoluminante puede escapar;
el ambiental nunca toca la portada) y deadline absoluto único propagado por
Innertube (acotado en la práctica por el tope de `resolveAudio`).

## §57 — Auditoría de interfaz (6 frentes, sin compilar): foco, estados honestos y notas con dueño

Sobre `ad05a0c` (§56 compilado). Seis auditorías UI en paralelo (Inicio,
Biblioteca/cola, reproductor/letras, Dispositivos, Descargas, overlays/
sistema), cada hallazgo verificado contra el código antes de tocarlo.
**Sin compilar** (orden del usuario).

- **Inicio**: la carga parcial ya no se disfraza de éxito (ok por sección,
  nota «datos anteriores» y botón Reconectar visibles; `at` avanza con
  cualquier sección fresca); una carga en vuelo ya no resucita la caché de la
  cuenta anterior tras logout (generación `__homeGen` + reset de reintentos);
  esqueleto sin sección de descargas ni Reconectar fantasma; el foco de
  tarjeta sobrevive a la reconstrucción; forzar carga durante un vuelo ya no
  se pierde (`__homePendingForce`); carátula sin hueco vacío cuando no hay
  portada (+error de imagen cae al placeholder); saludo/fecha se refrescan en
  el tick y el chip no dice «Sonando en: Aquí» sin dispositivo.
- **Biblioteca/cola**: al terminar una descarga se re-renderiza la vista
  actual (badges ✓ y conteos al momento) y la estantería de Inicio; las notas
  de progreso solo escriben si la vista de origen sigue viva (dueño capturado);
  filas de cola local con `data-file` (los badges ▶/SONANDO pueden moverse) y
  foco restaurado; Recientes numera sin huecos y fija su propia
  `__lastViewTracks`; los episodios ya no entran en las listas de descarga de
  Me gusta (que además ahora muestra ✓); la fila SONANDO de la cola SDK
  reanuda en vez de ser botón muerto; los conteos de playlist usan
  `tracks.total` (no el tope de 250 cargadas).
- **Reproductor/letras**: el handler de play captura el estado **antes** de
  `run('toggle')` (sin doble-flip en local/Connect); al cambiar de tema las
  letras anteriores se limpian al instante y la lectura local lleva timeout
  de 4 s; `pending`/`__seekPending` se limpian cuando la API rechaza; el
  volumen se re-sincroniza tras cada poll y un PUT fallido re-lee el real;
  el check de favoritos en vuelo ya no pisa un toggle del usuario (y el éxito
  lo re-afirma); la clave de tema incluye el `id` (un remaster ya no hereda
  portada/letras/fav del original; los locales sin id conservan su clave); el
  modo solo elegido por el usuario sobrevive al cambio de tema.
- **Dispositivos**: fuera el falso «ESTE EQUIPO» a cualquier TV/STB de la
  cuenta (solo match por modelo); «SONANDO» solo con reproducción real
  (`is_playing` de la última foto), si no «ACTIVO»/«Pausado en…» en badges,
  `devLine` y botón local (visible para reanudar en pausa); el panel se
  re-renderiza cuando cambia la firma de dispositivos (sin pisar foco a cada
  poll); logout limpia `devLine`; la calidad mostrada es la efectiva
  («forzado» si aplica); la telemetría ya no pisa el estado de Spotify ni
  reescribe el meta fuera de su cambio; DJ solo se marca en éxito (rollback
  + toast si falla); diagnóstico sin «sin Widevine» en iOS y con
  `sdkReady=false` al desregistrar; el último error de login se ve en la
  pantalla de conexión.
- **Descargas (UI)**: la hidratación marca solo tras fetch OK (un intento
  fallido se reintenta) y re-renderiza la vista actual + Inicio al restaurar;
  `refreshLocalBadges` conserva el badge ♪ tras el ▶ (restaurar en vez de
  borrar) y se refresca también desde el tick local; los ▶ iniciales solo
  aparecen sonando de verdad; `storeDlMeta` conserva el grupo `pl` previo si
  se re-descarga sin grupo; shuffle/repeat de stream ya no heredan los de
  descargas (fuga `localShuffle`/`localRep`); el toast distingue nuevos de
  «ya estaban».
- **Overlays/sistema**: el teclado ya no atrapa el D-pad (las flechas pasan
  aunque el IME siga marcado; blur limpia la marca); el toast queda sobre el
  overlay de login (z-index) y el aviso rojo sobrevive en lite/TV; el dbg se
  ve sobre panel/home (z 65); Back/Escape cierran en el mismo orden
  (dbg → IME → login → panel → home); sin resultados de búsqueda el foco cae
  a un control visible; los handlers MediaSession se registran también fuera
  de iOS (la tarjeta de sistema deja de ser decorativa en web/Chrome).

Pendiente (sin compilar, a la orden): sync-web + verify + commit §57 + CI.

## §58 — Smart Crop v15 (motor): escalera por tipo de portada y presupuesto térmico, sin compilar aún

Sobre §57 (sin compilar). Paquete externo verificado contra los llamantes
reales; `analyze`/`Decision` compatibles (parámetros nuevos con default:
`shouldCancel`, `stats`).

- **Motor v15** (`ArtworkHybridV12.swift`, `revision = 15`): escalera
  quiet-strips sin Vision → recorte seguro → **recorte centrado en la cara
  dominante** (secundarias <40 % de su área pueden quedar enteras o quitadas
  limpias, nunca partidas; dúo/banda parejos siguen críticos → ambiental) →
  ambiental. Fuente <420 px → `low-resolution` (portada entera, más nítida).
  Vision por etapas: A (caras/texto .fast/personas/animales a 1024) siempre;
  B (saliency neuronal a 512) solo sin cara dominante; la verificación de
  franjas se omite con térmica `.fair` o franjas casi en calma; con
  serious/critical o Low Power, ambiental provisional. Un solo análisis
  pesado a la vez (lock interno). `decision.stats` trae ms por etapa y ya se
  imprime en los logs `smart15 …`/`seamdec …`.
- **Cancelación cableada**: `resolvedDecision(..., shouldCancel:)` reenvía a
  `analyze`; la ruta async de `LocalPlayer` pasa chequeo por hash de pista
  (aborta entre etapas si la pista ya no es la actual; resultado provisional
  y descartado aguas abajo). Los demás llamantes no pasan cancel → nil.
- **Sufijos a 15**: `tall13→tall15`, `3x4v13→3x4v15` en todo `ios/Shell`
  (nombres de clip/JPEG, marcas `.nv` y `keepSuffixes` en MusApp) + sondeo JS
  `tallSuffix` a `15a/15b`. «Disco manda» ya no sirve nada de v13/v14.
- **No aplicado, por falta del fichero**: el composer de la **v14** (disolución
  STARBOY hacia la moda de la portada completa y `d == 0` sin dither) no venía
  en este paquete; el árbol conserva el composer v13c (bordes clasificados).
  Tampoco la idea de bajar fps/duración del clip (guía: sin probar; verificar
  en dispositivo antes de tocar el pipeline de vídeo que ya funciona).

Pendiente (sin compilar, a la orden): sync-web + verify + commit §54–§58 +
CI. Al medir: `seamdec smart15 … reason=… stats=struct=… vision=…`.

## §59 — Composer v14 pegado (motor v15 + composer v14), sin compilar aún

Sobre §58. Fichero adjunto verificado (referencias idénticas a las del árbol:
`isBackgrounded`, `ci/ciSoft`, `srgb`, `bitmapInfo`, `aspectFill`).

- `unifiedTall` entera sustituida por la del fichero + su `boxBlurRow`
  (reemplazando también el viejo: exactamente una declaración de cada una).
- **Disolución STARBOY**: con detalle arriba y portada «gráfica»
  (`graphicTop`), la extensión se disuelve en ~12 px al **color de fondo**
  (moda de la portada completa vía histograma, exigida también en la fila
  superior ≥3 % y con cobertura ≥35 %): sin `far`, sin esquinas, sin
  pendiente. Fotos/texturas siguen el camino v13c (borde clasificado).
- **Costura exacta**: la fila `d = 0` ya no lleva dither → coincide byte a
  byte con la fila dibujada de la portada.

Pendiente (sin compilar, a la orden): sync-web + verify + commit §57–§59 +
CI. Al probar en iPhone: STARBOY (título nítido, sin letra subida por la
banda) y una portada con texto pegado al borde, con `smart15 … stats=` en el log.

## §60 — Re-auditoría completa pre-compilación (6 frentes) y cierre de regresiones

Sobre §59 (sin compilar). Seis auditorías en paralelo sobre el árbol
completo; cada hallazgo verificado contra el código antes de tocarlo.
Lo aplicado (todo acotado, sin tocar lo verificado que aguantó):

- **LocalPlayer**: `connectPausedSince` se limpia al salir/entrar en Connect
  (una sesión pausada reentrar ya no nace "caducada"); la pausa ya no borra
  el ancla de reproducción sostenida (el token de reintento sí se libera
  tras 5 s sonando aunque haya pausa intermedia); el throttle de claim ya no
  se envenena tras un fallo transitorio; época también al cambiar de
  dispositivo y guardas de época en `sendConnectAPI`/`fetchConnectQueue`;
  `shouldCancel` lee un snapshot con lock en vez de estado mutable desde
  `artQueue`; el item restaurado tras media-reset vuelve a observar KVO.
- **Motor v15 (regresiones al sustituir)**: reaplicados sobre el motor nuevo
  los arreglos de §56 que este paquete revertía — `provisional: true` en
  fallos transitorios, dimensiones fuente en `contentKey`, flip Y del veto —
  más dos nuevos del motor: el test de calma de la verificación usa la
  ventana espejada correcta, y tras `heavyLock` se re-chequea caché antes de
  repetir Vision; `shouldCancel` se sondea entre performs de `runVision` y
  por sonda en `verifyCutStrips` (con recheck tras la verificación).
- **Descargas/puente**: un 200 parcial en modo query-range ya no trunca ni
  se da por bueno (solo reinicia si su total iguala el esperado; si no,
  anexa y sigue); el tope de `resolveAudio` se chequea también dentro de la
  sonda y de la pasada HLS; un `visitorData` invalidado a mitad de fetch ya
  no se devuelve tal cual (cache fresco o un reintento). La entrega de
  fin/error usa patrón obligatorio en los 4 sitios (inmediatas y reintentos),
  el flush a +1.2 s no salta comandos con entrega aún pendiente, y el
  descarte de comandos de avance ocurre en el primer éxito confirmado.
  `flushDebugRing` compara secuencia monótona (con el anillo lleno ya no se
  congela).
- **JS**: la hidratación de cola ya no se veta a sí misma en modo stream
  (el bug era mío de §57: `localMode` siempre true ahí); los fallbacks
  nativos de `playContext` bajan `__musDJ`; `pending` solo se limpia en la
  rama de error de pausa (con llaves, no:before incondicional); la fila
  SONANDO de la cola solo reanuda el SDK local si es el activo (si no,
  `spotifyControl('play')`); `goLocalDJ` revalida su generación tras el
  await; las claves de letras leen/escriben dual (con id y legacy) en
  `loadLyrics`/`ensureLyricsCached`/badges ♪; Inicio deriva `ok` solo de
  intentos reales con status por sección, y su guarda de generación ya no
  pisa la carga de una sesión posterior; el refresco de dispositivos
  actualiza badges **en sitio** (sin reconstruir ni robar foco) con firma
  sembrada al abrir; el foco de Inicio se captura de `focusEl` (el sistema
  de nav es por clase, no `activeElement`); los re-renders post-descarga/
  hidratación solo ocurren si la vista actual es de descargas; la portada de
  Inicio rota no se re-muestra cada tick; MediaSession se registra también
  en web/Tizen pero no donde hay notifier nativo (Android).

Pendiente consciente: canal de croma en `quiet-strips` (límite documentado) y
log `stats` del motor para calibrar con portadas reales.

## §61 — Módulos nuevos sin cablear: LiquidGlassDock + LyricsService (sin compilar aún)

Sobre `7d7c4d5` (§60 compilado). Paquete externo con dos módulos
independientes, añadidos tal cual a `ios/Shell/` (XcodeGen los recoge por
glob; deployment iOS 17 y las APIs nuevas van tras `if #available(iOS 26)`):

- **`LiquidGlassDock.swift`**: dock flotante con `.glassEffect()` real en
  iOS 26 y `.ultraThinMaterial` en 17–25: cápsula de pestañas
  Inicio/Biblioteca/Descargas + botón circular de Buscar + mini-reproductor
  flotante con progreso. `LiquidGlassDockHost` se ancla solo al borde
  inferior (tamaño intrínseco) para no robar gestos al WKWebView y expone
  `reservedBottomInsetPx` para CSS. **Sin cablear todavía**: espera el
  cableado en `WebShell` tras recibir los bloques actuales.
- **`LyricsService.swift`**: cascada LyricsPlus (multi-mirror, palabra/
  sílaba) → KuGou KRC (XOR+Compression-zlib, palabra) → LRCLIB (línea/plano),
  JSON unificado (`SyncedLyrics`) con caché en disco `lyr-<clave>.json` en
  `musDir` (compatible con el filtro de descargas). **Sin cablear todavía**:
  JS sigue con su pipeline actual (`fetchOneLrc`/`loadLyrics`).

Paquete para el auditor en `~/Descargas/mus-bloques-para-dock-lyrics.md`:
`viewDidLoad`, `bridgeShim` completo, `didReceive` completo y cableado de
callbacks de `WebShell.swift`; HTML/CSS de panel y reproductor, `syncTabs`,
`doSearch` (sin vistas de artista/álbum en el código actual), letras
(`fetchOneLrc`/`loadLyrics`/`parseLRC`/`showLyrics`/`setActive`/`tickLoop`)
y los ajustes tal cual viven hoy (filas de `renderDevices` + botones hub;
no hay pantalla de Ajustes dedicada).

## §62 — Cableado completo: LiquidGlassDock + LyricsService + MusicSources, karaoke y Búsqueda renovada (sin compilar aún)

Sobre §61. Paquete externo verificado contra los bloques reales; solo iOS
(`window.__musIOS` / `html.ios-dock`), cero cambios al motor de audio,
Innertube ni al trabajo IPC en segundo plano:

- **`MusicSources.swift`** (nuevo, glob de XcodeGen): config persistente
  en UserDefaults (prioridad Innertube±fallback/Subsonic primero, instancias
  Piped/Invidious, credenciales Subsonic con token MD5 por sal y CryptoKit),
  resolución Navidrome/Subsonic (FLAC/ALAC/AAC nativos) y respaldo
  Piped/Invidious por videoId. `AudioTechInspector` lee códec/bitrate/
  muestreo/bits/canales/lossless reales vía AVURLAsset+CoreMedia.
- **`LyricsService`**: timeout por mirror LyricsPlus 5.5→3.5 s.
- **`WebShell`**: props del dock (host, servicio, caché de arte, tarea e
  inset); montaje del dock en `viewDidLoad` **oculto** hasta que JS
  sincronice; `LyricsService.debugLog`/`MusicSources.debugLog` al anillo y
  push inicial de `musicSources`; `call(m,a,t)` con timeout opcional (10 s
  por defecto intactos); métodos `syncDock/fetchLyrics(18s)/getMusicSources/
  setMusicSources/audioTechInfo`; casos `syncDock/fetchLyrics/
  setMusicSources`; `audioTech` actualizado en local (inspección async en
  detached), stream online (ficha Innertube) y Connect (etiqueta del
  dispositivo), y limpio en `clearMedia`. Helpers `updateDockFromJS`/
  `loadDockArtwork` (caché NSCache + disco directo para rutas locales).
- **`index.html` — Dock**: CSS aislado `html.ios-dock` (espaciado inferior
  `--mus-dock-h`, panel a pantalla completa, sin columna lateral de Inicio);
  puente JS `syncNativeDock` (firma deduplicada, progreso por bucket,
  guardas `document.hidden`), `__musDockTab`/`__musDockAction`; enganches en
  `setPanelOpen`, `setHomeOpen` y `tickLoop` (~1/s con panel/home abierto).
  Tabs de panel: Inicio cierra panel y abre home; Biblioteca/Descargas
  re-renderizan su vista; Buscar abre la vista nueva.
- **Karaoke**: `loadLyrics` consulta primero el agregador nativo (caché
  `lyr-*.json`), luego `.lrc` local y la cascada LRCLIB actual intacta;
  respuestas v2 (`{v:2, synced}`) en memoria con la misma clave estricta
  (incl. id) y fallback dual; `showLyrics` crea spans por palabra (fondo
  `isBg`, traducción `.l-tr`, badge de nivel/fuente); `setActive` marca
  done/cur y limpia spans laterales; `tickLoop` suma `updateKaraokeWords` +
  RAF dedicado (se para en pausa/oculto/home/panel/lite). Las guardas
  `k !== key` existentes se conservan en todos los awaits.
- **Búsqueda**: `openSearchView` (input + recientes en chips),
  `doSearch(q, filter)` compatible con llamadas viejas (caché por término,
  chips Todo/Canciones/Artistas/Álbumes/Playlists), `renderArtist`
  (top tracks + álbumes/sencillos dedupados) y `renderAlbum` (pistas
  enriquecidas con el álbum; contexto como **string** `album.uri` — el
  objeto del paquete rompía a `playTrackSmart`, corregido), `goBackInPanel`,
  y casos nuevos en `renderLibView` (`search_home`/`artist`/`album`).
- **Dispositivos**: ficha «Fuente de audio/Formato real» desde
  `audioTechInfo`, «Letras activas» desde `karaokeMeta`, selector de fuentes
  (cicla prioridad) y conectar/desconectar Navidrome/Subsonic, y botón
  «Recargar letras (karaoke)» con fuerza nativa. Nota: en iOS el `prompt()`
  de WKWebView sin UIDelegate puede no mostrarse; si no aparece, conectar
  Subsonic requerirá un campo de texto en la próxima pasada.

## §63 — DJ Offline (doble AVPlayer + crossfade) + fallback de descargas por fuentes

- **`ios/Shell/OfflineDJ.swift`** (nuevo): análisis ligero de descargadas a
  8 kHz mono con `AVAssetReader` + `vDSP_rmsqv` (~35 ms/canción, máx. 24 en
  el arranque y el resto en 2º plano); caché `dj-profiles-v1.json` invalidada
  por tamaño/mtime; perfiles con energía, intro/outro reales y ReplayGain
  ligero ≤ 1.0; sets por **Flow** (olas de energía), **Fiesta**, **Chill** y
  **Todo** con regla anti-racha de artista (2-3 recientes). `buildMirrorTrack`
  lee el sidecar `.dlmeta.json` (título/artista/portada/dur/spid) y cae al
  nombre de fichero `Artista - Título`.
- **`LocalPlayer` — motor DJ**: `player` principal intacto (Lock 3:4, espejo,
  observadores); segundo `AVPlayer` (`djFadeOutPlayer`) con pre-roll 2.2 s
  antes del trigger y **crossfade de potencia constante** (cos/sin) mientras
  `player` entra en la pista nueva desde `introStartMs` con su ganancia.
  `djActive` bloquea `setNextLocal` (Swift gobierna la cola y rellena «olas»
  al quedar ≤ 2), `play()` externo o un stream detiene el DJ conservando la
  reproducción, y pausa/reanudar/seek/next/prev cancelan o congelan la mezcla.
  Estado por `onDJState` → caché `djState` del shim.
- **`WebShell`**: métodos `djState/startOfflineDJ/updateOfflineDJ/stopOfflineDJ/
  djNext/djPrev` + casos; `OfflineDJ.debugLog` al anillo.
- **`Downloads` + `MusicSources`**: si Innertube falla en la descarga y la
  prioridad no es `innertubeOnly`, respaldo Piped/Invidious
  (`resolveFallbackByVideoIdSync` + `downloadResolved` con cancelación) a
  `.m4a` atómico. Sin tocar sonda/cooldowns §52–§60. Queda fuera, como
  pedía el paquete del auditor, el streaming directo en
  `resolveBestOnlineAudio` (faltan las 6 líneas de `struct AudioTrack`).
- **`index.html`**: tarjeta DJ Offline en `renderDownloads()` (vibra Flow/
  Fiesta/Chill/Todo + cruce 4/6/8/12 s, persistidos en `mus_dj_mode/fade`),
  píldora flotante «Mezclando → …» fuera de panel/Inicio, interceptación
  capture de `#next/#prev` registrada antes del `onclick` clásico,
  `advanceAfterLocalEnded` delega en `djNext` (sin doble salto: el avance
  nativo ya suprime el `onEnded` a JS), `playLocalFile` sale del DJ,
  `localSyncTick` sincroniza el estado, y `playDJ()` sin conexión o sin
  login arranca el DJ Offline si hay ≥ 2 descargadas. Fila «DJ Offline» en
  Biblioteca bajo la del DJ de Spotify.

## §64 — Auditoría streaming online + login/descargas (2 agentes, fixes compilados)

Síntomas reportados en dispositivo tras §63: sin streaming online nativo y
playlists que no descargan por «login». Hallazgos verificados y corregidos:

- **Dock Biblioteca (regresión §61)**: la pestaña Library del Dock llamaba a
  `renderLib()` inexistente y caía en el click no-op de `tabLib` con
  `panelTab==='lib'` → panel vacío, sin playlists ni botón de descarga.
  Ahora abre directo (`renderLibHome`) con la guarda `isLogged()` de
  `openPanel`.
- **Token**: cooldown también para `force` (re-presentar un refresh consumido
  por un intento abortado disparaba `invalid_grant` y borraba la sesión);
  un solo `invalid_grant` ya no borra (exige 2 consecutivos limpios);
  timeout del refresh 8 s → 15 s; `storeTokens` no pisa un refresh más
  nuevo que el presentado. Vistas de playlists/lista reintentan una vez
  ante status 0; relogin diferido también desde la rama local en pausa;
  `__sdkScopeFails` se resetea al `ready` del SDK; `__loginInFlight` con
  timeout de seguridad.
- **Descargas Swift**: el fallback Piped/Invidious de §63 era inalcanzable
  (`resolveAudio` lanzaba fuera del do/catch interno y el `LOGIN_REQUIRED`
  de YouTube llegaba crudo al toast). El bucle Innertube ahora captura el
  error y el respaldo corre antes de reportar; espera síncrona 30 s bajo
  lock y deadline 45 s en `downloadResolved`. JS: nota de progreso antes
  de la fase de letras y ventana de búsqueda nativa ~26 s.
- **Streaming**: el DJ Offline ya no se filtra al modo stream
  (`enterStreamMode` + `playOnlineStream` lo detienen; los botones DJ
  excluyen tokens `stream:`); `__connectNativeOn` atascado sale a los 3
  polling 204 seguidos; un dispositivo ajeno sin SDK local registrado ya
  no secuestra el tap explícito; la fila de ajustes se renombra a
  «Streaming online nativo (audio + Lock 3:4)» (el flag gobierna el audio,
  no solo la portada); fallback de duración siempre por mínima diferencia
  (sin cota 60 s) y deadline global de resolución ~35 s + watchdog Swift
  de 35 s que invalida la operación y avisa `onError`; retornos silenciosos
  de `playOnlineStream`/`playMirror` ahora notifican error; el hit de
  caché de stream se revalida por duración; con prioridad
  `subsonicFirst`, Navidrome/Subsonic resuelve primero también el
  streaming; la ficha `audioTech` online ya no es inventada (llega real
  al adjuntar el item) y el Dock se trae al frente sobre el webview.
- Omitido a propósito: limpiar `__musDJ` «pegajoso» por tap (rompería el
  aislamiento del DJ de Spotify, que nunca debe caer a streaming).

## §65 — Auditoría completa avance/aleatorio/DJ (3 agentes; SIN compilar, a la orden)

Síntomas: al acabar una canción no arranca la siguiente (hay que pulsar
siguiente), el aleatorio reproduce y luego «repite todo», y el DJ de
Spotify online no funciona bien. Fixes aplicados (verificados con
`node --check` en los 3 scripts y balance de llaves Swift; **sin
sync-web ni compilación todavía** — las copias `ios/web` y Android siguen
en §64 hasta la orden):

- **Avance fin de tema**: el `ended`/`error` de una pista ya avanzada por
  Swift con el espejo agotado se adopta desde la cola real
  (`adoptEndedFile`/`streamMirrorIndex`) en vez de descartarse por la
  guarda de identidad; eliminada la guarda de 15 s que tragaba el único
  aviso de fin en stream fg; la entrega bg de stream en WebShell registra
  el pendiente ANTES de evaluar + watchdog de 2 s (si el callback nunca
  llega, queda para foreground); `setNextLocal` ya no descarta espejos
  frescos bloqueado (solo cursor rancio); callbacks de hidratación con
  guarda token/gen (ni doble salto ni matar el next manual); el fin de
  cola de una interceptación local salta al siguiente tema en Spotify en
  vez de reanudar el mismo; observer de fin con guarda de identidad del
  item; `__localEndFired` se resetea antes de la guarda de puente en
  `enterStreamMode`, el espejo se publica síncrono y el flag de resume se
  limpia tras la guarda de generación; el tick limpia `__localLaunching`
  cuando Swift ya avanzó a otra pista (`__localLaunchingPrev`).
- **Aleatorio/repetir**: UNA bolsa de shuffle manda — el espejo de Swift
  sale de `ensureStreamBag()` (antes se re-barajaba en cada publicación);
  la adopción tras avance bloqueado consume el prefijo publicado en bolsa
  e historial (stream y local), así que al desbloquear ya no se repite lo
  sonado dormido; la bolsa solo se rellena con repeat=context (con
  repeat-off el shuffle termina; antes reciclaba siempre — stream y
  local); la semilla nueva excluye el historial; tokens de espejo por
  posición `stream:m.<idx>.<id>` (los duplicados ya no colisionan);
  repeat-context con 1 pista repite (JS y espejo); preferencia
  stream de shuffle/repeat persistida (`sp_streamshuffle/sp_streamrepeat`)
  en vez de heredarse del SDK en cada cola.
- **DJ de Spotify online**: `__musDJ` síncrono al arrancar (sin ventana de
  secuestro) con re-chequeo de generación dentro del PUT; tap con DJ
  pausado reanuda en vez de no-op; latch de sesión (un ctx ajeno transitorio
  ya no baja el flag; solo acciones no-DJ explícitas o 2 polls externos
  confirmados); `recoverLocal` re-emite el contexto DJ aunque el segmento
  no traiga ctx; watchdog de segmento congelado en poll (resume → next →
  reinicio); sin dead-end en `playback_error` sin `localDeviceId`;
  `activateSdkRace()` en resume/autoplay/toggles (antes podían colgar sin
  timeout); arranque en frío con `waitReady(10000)`, re-chequeo de
  dispositivo y reintento del PUT ante 403/404; desde local/stream se
  detiene lo local y el DJ Offline antes del PUT; el desvío a DJ Offline
  solo es por falta de red (sin sesión va al login).
- **DJ Offline**: `djNext` con lista vacía ya no se pierde (marca pendiente
  y avanza al rellenar la cola); el botón next del Lock con espejo agotado
  ya no se traga: delega en JS.

## §66 — Auditoría completa de 4 frentes (SIN compilar, a la orden)

~50 defectos verificados y corregidos sobre el árbol §65 (sin sync-web:
las copias siguen en §64). Verificado sin compilar: `node --check` en los
3 scripts (cazó y se corrigió una llave de más + una regex mal escapada) y
balance de llaves en los 11 Swift tocados (Downloads -2 preexistente).

- **UI/paneles/foco**: Enter del buscador del panel ya envía (data-nav en
  input/botón); data-nav en tarjetas, héroes, chips y tarjeta DJ (D-pad
  alcanza todo); cover del Dock desde `M.coverUrl` (mini-player por fin
  con portada); `homeLoading` no se fuga en re-login forzado y `ok` de
  Home no se inventa sin intentos; `__lastViewTracks` = lo mostrado
  (Home recientes, slice de búsqueda, limpieza en errores); timers de
  Devices/Queue guardados por pestaña; `fetchPaged` serializado (el
  `fetchStatus` global ya no se contamina entre llamadas); píldora DJ
  refrescada en `setHub`/`stopLocalAudio`; Back conserva el filtro;
  `goBackInPanel` unificado vía `renderLibView`; EME saltado en iOS;
  badge ACTIVO solo del último dispositivo; error visible en Artista;
  caché de búsqueda invalidada al cambiar de cuenta; recientes solo tras
  éxito; pestaña Buscar del Dock con guarda de login.
- **Transporte/Lock**: fuera los reintentos pre-programados §65 (duplicaba
  entregas de fin/error) + dedupe JS por token consumido (~30 s, con
  limpieza en repeat legítimo); interrupción `.began` pausa el crossfade;
  pausa del Lock durante interrupción ya no es pisada al terminar y el
  `!shouldResume` web avisa a JS; prev local sin historial delega en JS
  y el espejo local ahora publica `hist`; watchdog DJ con `resume()` +
  `devParam` + gates `localActive && !isExt && !localMode` y stage que no
  se reinicia con polls intermedios; `activateSdkRace` con resume tardío
  si la activación llega tras el timeout (y migrado el resume por
  interrupción; fuera el doble activate en spotifyControl); volumen
  nativo con puente `setNativeVolume` (multiplica ganancia/fades DJ,
  persistido `sp_vol`); seek durante resolución queda pendiente y se
  aplica al estar listo; tarea de fondo de stream renovable (40 s);
  dedupe play/pause por comando; reintento PUT del DJ con re-chequeo de
  generación.
- **DJ Offline**: `djNext` con cola vacía consume como next explícito
  aunque suene la última pista (y marca `userWantsPlaying`); el seek de
  intro de la entrante ya no cancela el crossfade (`seek(cancelDJMix:)`);
  el seek de respaldo del deck saliente no resucita tras cancelar/pausar;
  el resume del fade ya no inventa inicio si no había empezado; la cola
  de análisis «resto» va a una cola `.background` propia (no estrangula
  `prepareSet` interactivo).
- **Shell/red/Fuentes**: generación de página del puente (los replies
  tardíos ya no resuelven promesas de la página nueva); timeouts del shim
  a 60 s (letras/DJ) y 45 s (update DJ); LocalServer usa el puerto
  realmente enlazado (`boundPort`, origen y allowlist); la migración de
  origen reintenta `migrate.html` en vez de descartar la sesión a los 4 s;
  Subsonic sin `songs[0]` sin filtrar; `downloadResolved` con deadline de
  300 s y validación de contenido (magic bytes) antes de aceptar; probe
  por `streamTask` (ya no descarga el fichero entero); single-flight de
  visitorData y de `resolveBestOnlineAudio` por query; cap del fallback
  laxo restaurado a 90 s; `sanitizeFileBase` JS con tope de 180 bytes
  UTF-8 como Swift; lock reentrante en el scheme handler; comandos del
  modelo siempre en main; token Connect vacío por el throttle común.
- **Artwork/letras**: las cadenas RAF del karaoke ya no se multiplican por
  línea ni corren en modo solo; la caché bare `{s}` ya no bloquea subir a
  palabra (se consulta el nativo y el v2 se persiste); persistencia de
  letras también desde la clave sin-id; `parseLRC` parsea tags `<...>`
  a palabras (ya no se muestran crudos); cascada Swift por mejor nivel
  (mirrors LyricsPlus sin retorno temprano, LRCLIB también tras `.line`,
  caché `< word` no corta ni se degrada al refrescar, KuGou sin tolerancia
  → nil); «Regenerar portadas» limpia `lastGood*` y purga previews;
  fallback clásico con el mismo gate que el modelo iOS 27 (+`failedHash`
  en misses locales); falta el `_tall15b.jpg` con mp4 presente →
  se regenera; análisis Smart Crop único compartido por nombre y
  composición (`givenDecision`, clave de memo con la decisión, provisionales
  no memoizados); recorte sin OCR por térmica → provisional sin persistir;
  `topSafeFadeFrac` consumido en el fade; bg no escribe `_a` provisional
  junto a un `_b` final (y borra el `_tall15a.jpg` huérfano); el barrido
  de migración conserva los `.nv` con su par; preheat solo salta clips
  finales completos; `refreshElapsed` actualiza centros clásicos en web;
  ficha técnica HLS correcta y también en streams con copia local.
  `refreshLocalBadges` se releyó y quedó como estaba (la lógica de
  restauración era correcta). Sin tocar a propósito: el barrido de
  single-flight cubre visitorData+stream; el resto de la cola de análisis
  DJ sigue sin chunking (solo cola separada).

## §67 — Auditoría completa de 4 frentes (SIN compilar, a la orden)

~90 defectos nuevos/verificados sobre el árbol §65+§66, corregidos sin
compilar ni sincronizar (copias en §64). Verificado: `node --check` en los
3 scripts y balance de llaves en los 11 Swift (Downloads -2 preexistente).

- **Núcleo JS (26)**: watchdog DJ por tiempo (≥5 s entre muestras, stage
  se reinicia al avanzar, ciego si el SDK está fresco); el 204 desarma el
  latch DJ; `sdkWatch`/`player_state_changed` con guarda Connect/externo;
  `getOAuthToken` espaciado 1/3/7 s más allá del cooldown; `recoverLocal`
  comparte su promesa (`__recoverP`), snapshot de `transportGen` + guarda
  DJ simétrica; `playDJ` distingue cancelado (null) de fallo (false) con
  re-chequeos de generación en resume/waitReady/fallback; adopción
  post-play de `playBody` con generación; `expectTrack` se limpia con
  estado SDK coincidente y el rescate del poll se salta con SDK fresco;
  toggle SDK como absoluto con `activateSdkRace`; slots de interceptores
  liberados al abortar/parar (y webm no marca slot); `__localInterceptId`
  no se borra en toggle/advance de la misma cola; `streamMirrorIndex`
  estricto con el id; late-resume solo si este equipo sigue siendo el
  destino; duración nativa adoptada sin meta o estable 2 ticks;
  detector de-salto con confirmación en 2º poll; gate de 5 s al poll en
  modo local; marca de agua Connect separada del fallback; `findExternalDevice`
  no borra en fallos; `__pendingSkip` limpiado en toggle/stop; seek
  central saneado (finito + clamp); `on404Retry` devuelve el resultado;
  `not_ready` siempre limpia el registro; sello `__spAuthPushAt` solo al
  empujar; volumen sin puente en local ya no toca dispositivos ajenos y
  el fallback web sí mueve `localAudio.volume`; `bootHomeDone` solo con
  item; `account_error` throttled.
- **WebShell/puente (16)**: generación por CAPTURA en cada reply
  (`reply(id:value:gen:)`, descarte en Swift si la época no coincide —
  el diccionario §66 colisionaba por reuso de ids) y el JS acepta
  mientras `__bridgeGen` no se sembró; OAuth entregado solo tras éxito
  confirmado y también en foreground + `state` en el arranque + error
  notificado; `boundPort` thread-safe con aviso (origen se actualiza y
  recarga); replay sin `dl:`/`search:` efímeros; recuperación cancelable
  e intentos que solo se reinician tras 20 s estables; Dock oculto al
  cargar hasta el primer sync; barridos de MusApp sin tocar `.tmp-` en
  vuelo, chunks en el bloque síncrono, pares `.nv` correctos
  (mp4 o tall15a.jpg) y flag solo con listado OK; `clearCookies` en el
  shim; `hideKeyboard` con blur real; artwork del Dock se limpia y
  reintenta tras fallo; LocalServer con método (OPTIONS 204 / resto 405),
  cancelación a 120 s y ETag sub-segundo; scheme: `stop()` solo para
  tareas activas y `Cache-Control: no-cache` en el pump para `art-`;
  migración: el fallback final ya no marca migrado sin datos.
- **LocalPlayer (19)**: el deck saliente del crossfade respeta
  `userVolume`; `djFadeHadStarted` se reinicia por ciclo y la pausa es
  idempotente; época de sesión DJ en start/stop/update/replenish (sin
  resurrecciones ni clobbers) y update filtra por el fichero actual al
  completar; comando Connect pendiente si falta token/401 (flush en
  `setSpotifyAuth`); `startOfflineDJ` sale de Connect también en JS;
  watchdog de resolución con estado terminal consistente; looper
  recreado tras reset se reproduce; replenish sin duplicados;
  `item:null` de Connect acotado (6 reintentos → polls vacíos → ended) y
  guarda de seq antes de mutar estado; reset de mediaServices con
  volumen/ganancia DJ correctos y crossfade cancelado si estaba en curso;
  `cancelAllOperations` del streamQueue al llegar uno nuevo; backoff de
  60 s tras fallo de clips; play de Connect congela `baseElapsed`;
  cola Connect tolerante a nulls con reintento tras throttle; snapshot
  de interrupción para la primacía tras resume; `streamAttachAt` se
  refresca al reanudar; preroll sin fichero no deja deck viejo; preheat
  con predicado final en prev/online; regenerar recarga imagen si faltaba.
- **Motores (25)**: deadlock del single-flight de visitorData corregido
  (suelta la marca antes de reintentar; el waiter honra cancelación);
  `contentLength` parseado y usado como total inicial (un 200 con slice
  ya no se toma por completo); la decisión provisional por térmica ya no
  se persiste como `_b` final (captura de `skipText`, `rejected()`
  provisional, `store()` nunca persiste provisionales, `analyze` sin
  Vision → provisional); HLS tras los intentos con visitor fresco;
  deadline absoluto en `search()` y propagado a probes (watchdog que
  cancela el streamTask), cap de `resolveAudio` contra el presupuesto del
  llamante; HLS con lectura a 512 KB, decode lossy y exigencia `#EXTM3U`
  en la hija; probe directo rechaza HTML (`<` inicial); validación de
  contenido también en la ruta Innertube y en el fallback (magic bytes
  con scan de cajas, fail-closed, ADIF) + limpieza del tmp huérfano;
  cancelaciones con generación en nombres `.part`, gates de estado,
  re-check tras `downloadResolved`, y Subsonic con cancelación e
  intentado primero en descargas si `subsonicFirst`; en streaming,
  Subsonic va ANTES de la búsqueda de YouTube con deadline global
  compartido; letras: guardas anti-degradación también en early-returns,
  re-lectura de nivel dentro de `encodeAndCache`, clave con bucket de
  duración, nivel por mayoría de líneas (syllable vs word) con espacios
  normalizados, KuGou solo `.word` si hay palabras; DJ Offline: outro
  desde el 50 %, jitter preasignado por candidata, anti-racha también
  con artistas vacíos, caché negativa en sesión, `isFinite` antes de
  perfilar y guardas de generación en `saveCache`; artwork: alfa
  conservada en `normalized`, `fhEff` clampeado, clave de memo con
  offsets, `.fair` cuenta como degradado para memoizar, `farRadius`
  guiado por el detalle MEDIDO; `isQuiet` con canal de saturación.
  Verificado sin defecto tras relectura: los `defer` dentro del bucle de
  chunks de `download()` sí son por iteración en Swift (el ítem 14 del
  frente D no aplica); `refreshLocalBadges` ya restauraba bien.

## §68 — Tanda 1 de auditoría externa (sin compilar): LocalPlayer/WebShell/LocalServer/NowPlayingModel

22 fixes verificados contra el árbol §67 y aplicados con cuidado (sin
compilar ni sincronizar; balance de llaves OK en los 5 Swift tocados):

- **LocalPlayer**: el completion del seek del deck DJ corre en main y
  exige `readyToPlay` antes de `preroll` (crash ObjC); el crossfade arma
  `djIsMixing` y parámetros ANTES del seek del deck saliente (completion
  en main); Connect `item:null` ya no vacía el Lock entre reintentos
  (retorna con poll a 5 s hasta agotar los 12 vacíos); `enterConnectMode`
  detiene DJ/crossfade; prev local reinicia a 0 tras 3 s y usa
  `fallbackPrevByDir` sin espejo; marcador `.nv` del JPEG tall ya no es
  el del mp4, backoff de clips también si falta el 3:4,
  `generateClipsDetached` con `resolvedDecision` sin premiar
  provisionales, regen purga la caché clásica; fallos de stream unificados
  (limpia ítem, avanza en background con `errStreak<3`, cierra transición;
  el watchdog de 35 s también avanza); `advanceNativeIfNeeded(fromError:)`
  no repite la pista rota y `play()` no duplica `onError`; comando Connect
  pendiente con burst al llegar token y limpieza al salir; decodificación
  de portadas del preheat fuera del main (artQueue); reset de
  mediaServices con markPlaying/publish/primary/`streamAttachAt`,
  repetición con `trackId`, ficha técnica real del fichero local
  (`onLocalAudioTech`), `djFadeWaitSince` al reanudar sin fade empezado,
  `djPendingNextAtEmpty` limpiado en playMirror/next/prev/pause/seek y
  timers del DJ invalidados en `deinit`.
- **WebShell**: OAuth por único camino `dispatchPendingOAuth` (sin doble
  ejecución); `didFail` ignora cancelaciones `-999`/WebKit 102; terminal
  de Connect persistente hasta entrega confirmada (foreground y didFinish);
  `startOfflineDJ` con la limpieza previa de playLocal/playOnline;
  `audioTechGen` descarta inspecciones obsoletas (incrementa en plays,
  Connect, clearMedia y cambios de fichero del estado local);
  `WKURLSchemeTask` solo se toca en main (`runOnMainSync` en
  sendLocked/finishTask/failTask); desalojo de `pendingCache` ordenado por
  id numérico; parseo de URL local del Dock con `#` y rama musapp.
- **LocalServer**: el fallback intenta primero el puerto fijo 8787 (un
  efímero cambia el origen y borra localStorage); la cancelación idle de
  cada conexión vive en la cola del servidor y se anula al cerrar;
  `running` protegido con lock.
- **NowPlayingModel**: el id del tall estático incluye la firma del
  fichero; `previewData` lanza en error (sin PNG transparente cacheable)
  y usa `memoizedLayers`.
- **MusApp**: `Set(names)` para el barrido `.nv` (contains O(1)).

Pendiente tu tanda 2 (Downloads/MusicSources, Lyrics/OfflineDJ/Dock y
final de ArtworkVideo) cuando la pases.

## §69 — Parches de la tanda externa 04–06 aplicados (sin compilar)

Verificados uno a uno contra el árbol §67; los tres aplicados con adaptación
mínima (balance de llaves OK; Downloads conserva su -2 preexistente):

- **`MusicSources.downloadResolved`**: `headData` NO estaba declarado (la
  validación §67 lo usaba sin leerlo: error de compilación real). Declarado
  con lectura acotada de 32 bytes vía `FileHandle` justo antes del guard
  fail-closed ya existente.
- **`Downloads.syncProbeRequest`**: sustituido el probe por
  `URLSessionStreamTask` (§66, sin compilar nunca) por un
  `BoundedProbeDelegate` (`URLSessionDataDelegate`) que acota a
  `maxBytes`, cancela al llegar al tope o ante no-2xx y termina una sola
  vez; misma firma `(url, headers, rangeHeader, shouldCancel, finishBy,
  maxBytes) -> (Int, Data)`, con watchdog por `finishBy` y espera por
  rebanadas honrando `shouldCancel`. Solo APIs estándar de Foundation.
- **`ArtworkHybridV12.analyze`**: mapa de importancia calculado UNA sola
  vez (`baseImportance` crudo; `importance` es copia mutada con priors +
  smooth para energía/plano); `skipText` desacoplado en
  `thermalSkipText` (`.fair`) y `quietSkipText` (`isQuiet` relaxed): la
  marca provisional ahora es SOLO por térmica real — una zona quieta con
  térmica nominal ya sí persiste su decisión final en `DecisionStore`.

## §70 — Tanda externa 1 reconciliada con §68 (sin compilar)

Aplicados los parches de la tanda externa sobre el árbol §68, verificando
cada hunk: lo ya equivalente (§68) se conserva y solo se añaden los huecos
reales. Balance de llaves OK en los 5 Swift tocados.

- **WebShell**: `safeName` estricto (rechaza `/`, `\`, `\0` ANTES de
  `lastPathComponent`); migración con `JSON.parse(jsQuote(...))`;
  `dispatchPendingOAuth` acepta ruta `/`, no borra un código nuevo en
  vuelo y limpia la caché JS tras éxito; `recoverWebContent` revive el
  servidor local antes de recargar. (Ya estaban de §68: OAuth por único
  camino, guardas didFail -999/102, limpieza en `startOfflineDJ` y
  terminal de Connect persistente — conservados tal cual.)
- **LocalServer**: cache de cabeceras de 20 s cancelable por conexión en
  `self.queue` (sustituye al retenedor de 120 s en main de §68; la
  lectura de cabeceras es lo único que expira, el cuerpo sigue por
  chunks); cierres TCP limpios con `finalMessage/isComplete` en 416,
  HEAD, respuestas cortas y último chunk; el fallback intenta primero
  `NWListener(using:on: 8787)` antes que puerto efímero. (`running` ya
  estaba con lock desde §68, con su propio candado.)
- **MusApp**: el barrido asíncrono salta `.tmp-` en vuelo; `.onOpenURL`
  filtra `mus` antes de procesar/guardar.
- **NowPlayingModel**: `.seekToPosition` ignora no-finitos y clampa ≥0.
  (`previewData` ya lanzaba desde §68 en vez de devolver el PNG
  transparente: misma garantía, se conserva la versión throws.)
- **LocalPlayer**: `deinit` completo (watchdog de resolución, timeout de
  bg, debounce de prefetch, timer/observer del DJ y fin síncrono-asíncrono
  de la `streamBgTask`); watchdog cancelado también en `stop()` y al
  entrar en Connect; **híbrido** en `beginStreamBackgroundTask`: fin
  SINCRÓNICO de la tarea expirada dentro del handler (requisito de la API)
  + renovación si sigue resolviendo (patrón probado en descargas; se
  mantiene el timeout defensivo de 40 s porque el watchdog de resolución
  es de 35 s — el corte duro a 25 s de la tanda dejaría resolves
  bloqueados sin aserción de fondo); sin cola en fin natural,
  `advanceNativeIfNeeded` dispara el refill DJ pendiente; `onMainActorSync`
  (assumeIsolated en main) en los 3 sitios del modelo — con el `true`
  directo, `m.title`/`m.content` quedan al día antes de
  `requestPrimary27()` y no reordenan con `clearMedia()`; comandos del
  `MPRemoteCommandCenter` despachados en main (`dispatchRemoteCommand`,
  toggle incluido) y `seek` con `positionTime.isFinite` + clamp ≥0.
  (Ya estaban de §68 y se conservan: preroll en main con readyToPlay,
  `djIsMixing` antes del seek, `item:null` sin vaciar el Lock con retorno
  a 5 s, DJ apagado al entrar en Connect, prev con reinicio/fallbacks,
  flush del pending con burst y su limpieza al salir.)

## §71 — Auditoría externa de `index.html` (14 bugs, 10 parches; sin compilar)

Aplicados los 10 parches del auditor externo sobre el árbol §67 (verificado
con `node --check` en los 3 scripts; sin sync ni compilación). Las 4 partes
limpias se regeneraron en `~/Descargas/mus-index-partes/` (base64 → OMITIDO,
líneas intactas, concatenación verificada) + extracto 500–1789 pedido.

- **Shuffle (§65 L2/S3 roto en inicialización)**: con la bolsa en `null` se
  construye siempre (reshuffle/buildBag); el refill de bolsa agotada sigue
  exigiendo repeat=context. `pickNextInQueue` devuelve -1 con ≤1 tema o
  bolsa vacía. Hidratación de cola stream reinicia bolsa e historial.
  (Era el «shuffle no funciona / muere tras 1 canción» con repeat=off.)
- **`onState`**: fuera el `return` tras lanzar el IIFE de interceptación —
  `M = m` ya se asigna síncrono antes del await, la guarda de aborto deja
  de auto-dispararse. + slots de interceptores liberados al abortar.
- **Eventos tardíos**: `adoptEndedFile` rechaza si hay lanzamiento en curso
  a OTRO fichero, si es el prev del lanzamiento, tokens `stream:` que no
  son `stream:m.` y ficheros locales a <4 s de entrar en modo local;
  `__localNativeError` adopta antes de marcar consumido;
  `handleStreamError` no reintenta el mismo índice.
- **SDK**: guardas Connect/local/externo en `ready` (transfer + resume),
  re-chequeo dentro del `.then()` de `sdkWatch`, `not_ready` solo marca
  `__sdkWasLocalPlaying` si sonaba en este equipo, y guardas al inicio de
  `playback_error`/`autoplay_failed` (nada de POST next a Alexa por un
  error tardío del SDK pausado).
- **Repeat track**: llamada nativa con los 3 argumentos + `resync(0,true)`;
  en stream repite vía `playStreamAt` (con chequeo de copia local).
- **`spotifyControl` local**: `__pendingSkip` se limpia en la rama
  effLoc (alcanzable) y se elimina el bloque `toggle` muerto duplicado;
  prev/seek locales usan `resync(..., M.playing)` en vez de escribir
  `M.pos`/`M.t` a mano.
- **Tokens `stream:`**: nunca entran en `__dlHist` (playLocalFile y
  adoptNativeFile), la cola stream se limpia al salir de stream a local,
  `keepGroup` ya no borra `__resumeSpotifyAfterLocal`, y `pushMedia` no
  pasa tokens `stream:` a `enterLocalMode`.
- **`playLikedUris`**: valida `transportGen` tras el fetch; en externo no
  secuestra con la copia local suelta (va la lista por playBody); en local
  arranca por la primera pista con su copia vía espejo stream.
- **`forceRelogin`**: `exitConnectNative(true)` + limpieza de
  `__spAuthLastTok/__spAuthPushAt`, `__pendingSkip`, dispositivo y timers
  (espejo de logoutSpotify).
- **Varios**: `playOnlineTrack` local-first también en la primera pista;
  borrar descargas invalida bolsa y republica el espejo; badges de
  dispositivos se crean/remueven en vivo; foco de Home guardado; tarjetas
  de descargas con `meta.title/artist`; placeholder de Home cuando la
  portada está rota; toast DJ solo con respuesta real (null = abortado
  silencioso); `playYouTubeInstead` con `await` en `storeDlMeta` y
  `__ytPending` descartado si la sesión cambió.

## §72 — Auditoría externa de `index.html` líneas 500–1789 (10 bugs) + compilación §65–§72

Parches del auditor externo sobre el bloque inicial (letras/karaoke,
`norm`, `resync`, `seekTo`, DJ Offline, D-pad/Tizen), adaptados al árbol:

- **localStorage**: poda `pruneLrcStore` (19 claves v2 / 59 resto) antes de
  guardar; lo leído de localStorage entra también en `mem[ck]`;
  `matchTA` estricto para `pick1` (sin fallback a cualquier pista) y
  `plainLyrics` con match + guardado en memoria; nivel de karaoke
  detectado desde las palabras parseadas en las tres vías.
- **DJ Offline JS**: `run()` enruta next/prev al DJ (sustituye a los
  listeners capture, que se retiran); `startOfflineDJ` con generación
  propia y abortos tras cada await (detiene el nativo si el usuario eligió
  otra cosa), limpieza de stream/Connect al arrancar y
  `__localLaunchingPrev/__localEnteredAt`; renders de Descargas solo en
  la vista de descargas; al parar, bolsa invalidada y espejo republicado.
- **Karaoke**: el gradiente vive solo en `.kw.cur` (sin brillo en palabras
  futuras) y la sombra se fusiona ahí; `resync`/`setMode('lyr')` reactivan
  `updateKaraokeWords` + RAF; `parseLRC` conserva el texto previo al primer
  tag, no reutiliza palabras entre timestamps repetidos y cierra la
  última palabra contra la línea siguiente.
- **Tizen/teclado**: `registerKey` solo con strings (fuera los numéricos
  que Tizen rechaza; entran `MediaPlayPause`/`MediaTrackNext/Previous`);
  `MediaPlay` (415) y `MediaPause` (19 solo en Tizen) antes del mapa de
  direcciones; el guardia de `<input>` ya no exige `focusEl === target`
  (Escape/GoBack cierra lo abierto; tecleo y Enter siguen siendo del IME).
- **Varios**: `norm` suma `ageMs` solo si suena y clampa la posición;
  `setCover` no recrossfadea la misma URL ya visible y limpia `onload`
  tras el reintento fallido; `showLyrics` restaura la transición con `''`
  (no captura un `'none'` residual); `setActive` repinta la selección
  D-pad al avanzar; `seekTo` cancela el debounce anterior y el timer
  verifica clave/generación/modo antes de aplicar; `moveDir` invalida la
  caché de rects tras el scrollIntoView horizontal.

Verificación previa a compilar: `node --check` en los 3 scripts OK,
balance de llaves Swift OK (Downloads -2 preexistente), greps de cordura
(run() DJ, bolsas null-init, sin capture listeners, sin streamTask,
`headData` declarado). Partes limpias regeneradas en
`~/Descargas/mus-index-partes/` (4 partes + extracto 500–1789, §72).

## §73 — Descargas de letras: karaoke palabra por palabra primero (sin compilar)

`ensureLyricsCached` (la vía de descarga de audio, de letras y el
precalentado al reproducir local) ya no se conforma con el LRCLIB bare
`{s}` de `fetchOneLrc`: en iOS consulta primero el agregador nativo
(`NativeBridge.fetchLyrics`: LyricsPlus → KuGou → LRCLIB mejorado, con
timeout JS de 25 s) y, si trae líneas sincronizadas no planas:

- guarda el payload v2 en memoria y en `localStorage` (con
  `pruneLrcStore(19)`, ahora a nivel superior para compartir con
  `loadLyrics`);
- persiste a disco el `.lrc` MEJORADO generado por
  `syncedPayloadToLrcText`: timestamps `[mm:ss.cs]` por línea y tags
  `<mm:ss.cs>` por palabra, para que el fichero offline sea karaoke y
  no solo líneas.

Si en caché solo había un bare `{s}` sin palabras, se intenta la subida
de nivel antes de persistir y se devuelve `'new'`. Sin respuesta nativa
útil (o fuera de iOS), el flujo sigue exactamente como antes con
`fetchOneLrc`. Verificado con `node --check` (3 scripts OK). Sin compilar.

## §74 — Rediseño UI iOS v2 externo integrado (sin compilar, por orden del usuario)

Tanda del auditor externo sobre `mus-ios-interfaz-73/` (CSS + JS + Dock):
capa solo `html.ios`, sin tocar Lock Screen. Integrado en el árbol sobre
HEAD `09c80a3` junto a §73, **sin compilar, sin sync-web y sin commit**
hasta que el usuario lo ordene.

- **CSS**: `ios-ui-v2.css` pegado al final del `<style>` (tras el bloque
  DJ Offline). Reproductor vertical tipo Apple Music vía rejilla con
  `display:contents` en `#info/#cardSlot/#card`; Inicio con estantes en
  carrusel horizontal; panel a pantalla completa con título grande,
  segmentado solo en raíz/cola/dispositivos y chevron «atrás» en detalle;
  toast arriba bajo la isla; sin animaciones en bucle (fuera mesh,
  «respirar» y brillo diagonal en iOS). Adaptación: `margin-bottom:0`
  en `.row` para que el separador inset quede pegado a la fila.
- **JS**: `ios-ui-v2(1).js` (la versión con origen en el «atrás») como
  4.º `<script>` al final del `<body>`. Verificado contra el árbol real:
  `libStack[0]` es siempre `{type:'home'}`, `openPlaylistView/liked` son
  síncronas y solo las llaman las tarjetas de Inicio, y `panelClose` es
  `onclick`, así que envolverlas marcando `fromHome` y envolver
  `window.__closePanel` es correcto (cubre también el «atrás» nativo,
  segundo nivel incluido). Adaptaciones: barrido inicial de imágenes ya
  cargadas (si no, quedarían en `opacity:0` sin su `.ld`) y
  `aria-label` «Atrás»/«Cerrar» según la vista.
- **Bug cazado pre-integración**: el chevron cambiaba la semántica de
  `panelClose.click()`, que el Dock usa para cerrar del todo (pestaña
  Inicio y expandir mini-player). Nuevo `window.__musFullClosePanel()`
  (cierre completo) y esos dos call sites apuntan a él; el click del
  usuario en detalle sigue retrocediendo un nivel.
- **Swift**: `LiquidGlassDock.swift` externo verbatim (misma API
  pública, `WebShell` no cambia): spring de entrada/salida,
  `musSymbolSwap` (iOS 17+, protegido), etiquetas de accesibilidad,
  swipe en mini-player (arriba abre, izquierda siguiente) y transition
  en la carátula. Nuestro Dock no tenía la versión extendida, así que
  la sustitución completa es el diff mínimo revisado línea a línea.

Verificación estática: `node --check` OK en los 4 scripts, balance de
llaves CSS/Swift OK, copia `ios/web/index.html` intacta (sin sync).

Pendiente de probar en dispositivo al compilar: iPhone pequeño
(<700 px), horizontal (el reproductor mantiene el diseño anterior salvo
el encogido de portada en pausa), entrar/salir de letras y rotar
(`display:contents` en modo letras), salidas del panel sin X en
raíz/buscar/descargas (Dock Inicio y mini-player), doble disparo
botón+swipe en el mini-player (`simultaneousGesture`: si salta dos
veces, pasar a `.gesture` o quitar el `DragGesture`), y que el swipe
sobre botones no se coma los taps.

## §75 — Error de audio online + descargas: deadlock del probe y cascada de fallos (compilar)

Tres auditorías en paralelo (streaming JS, motor Swift, flujo de
descarga JS) convergieron en la causa raíz, verificada en el código:

- **DEADLOCK del probe (§69)**: `syncProbeRequest` consumía la única
  señal de `finish()` con `waitSlice` y después `waitResult()` esperaba
  otra señal que nunca llega. Toda terminación normal del probe colgaba
  el hilo para siempre; con 3 slots de cola, las descargas se agotaban
  y la resolución streaming moría a los 35 s del watchdog. Esto explica
  AMBOS síntomas (online y descargas). Fix: `waitResult` no espera si
  `finished` ya es true.
- **visitorData**: un waiter mas alla del primero nunca despertaba;
  ahora re-chequea el cache en cada slice de 0,5 s. Y el waiter de
  `streamInFlight` pasa de 45 s infinito a slices de 5 s con cancel,
  deadline 40 s.
- **probePlayable** exigia magia de audio (`looksAudioHead`) en la
  pasada directa Y en el fallback `?range=` (antes un 200 vacio/HTML
  pasaba); el fallback tambien se intenta ante timeout -1 y recibe
  `finishBy`. Duracion de descarga: puerta 35 s -> 90 s como el
  streaming. Chunk 200: reinicia siempre (anexar corrompia el fichero).
  Magia AIFF (FORM) en ambas tablas + extension wav/aiff en Subsonic.
  Temporales de `downloadResolved` con prefijo `.part-` (barrido).

JS streaming:
- `handleStreamError` sin salida: al agotar la cola ahora prueba el
  SDK (`playUris`), con guardas DJ/Connect y el corte de 10 min de
  `__streamFailIds` contra bucles. Watchdog JS de 20 s en
  `enterStreamMode` (error ya, no 35 s de silencio). Reset de
  `__streamErrSkips` al sonar bien (nunca se reseteaba: cortes
  prematuros). `playContext` con race de 1,5 s hacia el Web API.
  `is_playable`/`fbIds` se chequean ANTES de la rama nativa (antes
  inalcanzables), «siguiente» sin cola para en vez de no-op, y un error
  de espejo `stream:m.*` en background adopta el token en vez de
  tragarse el fallo.

JS descargas (§73 desacoplado):
- La letra ya NO se espera antes del audio por pista: se lanza en
  segundo plano (`lyrJobs`) y al final hay gracia de 3 s para el
  toast. Race nativo 25 s -> 12 s con centinela: si agoto la cascada,
  no se rehace LRCLIB en JS. Una v2 por lineas ya satisface la cache
  (antes reintentaba el upgrade quemando ~40 s por pista en cada
  descarga) y la poda v2 en esta ruta sube 19 -> 59.
- `saveCoverForTrack` con `timedRaw` 6 s + races en blob/FileReader
  (un fetch colgado dejaba `__dlRunning` puesto para siempre).
  try/catch por iteracion en `downloadAudioFor` (una excepcion ya no
  aborta la playlist) y guarda+catch en `downloadLyricsFor`. Deadline
  de descarga: una extension de 180 s si al despertar del bloqueo de
  pantalla sigue `working` (antes cancelaba). `__musFullClosePanel`
  no resetea la pila si hay descarga en curso.

UI (§74 afinado a peticion del usuario):
- Negro OLED puro (#000000) en Inicio y panel.
- Horizontal intacto: el encogido de portada en pausa y su transicion
  pasan a solo-vertical (en horizontal vuelve el comportamiento
  anterior, scale .96 y tarjeta).
- Letras en vertical mas grandes: clamp(30px, 8.8vw, 40px).
- Calor: fuera los backdrop-filter grandes en iOS (`#card`, `.hg`,
  `.nowcard` a none) y el velo `#coverbg` de blur 54 a blur 20.

Verificado pre-compilacion: `node --check` OK en los 4 scripts,
braces CSS equilibradas, delta de llaves Swift equilibrado (+16/+16).

## §76 — Dock 100% nativo (UITabBarController + UITabAccessory), LiquidGlassDock fuera

Sustitucion del Dock SwiftUI flotante (§61/§74) por el diseno de la IA
externa (`NativeTabDock.swift` + WebShell adaptado), auditado contra el
repo y corregido antes de compilar:

- **Arquitectura**: `WebShellView` devuelve `MusTabBarController`
  (UIKit) con UN solo WKWebView re-anclado entre slots de pestana sin
  recargar; `overrideUserInterfaceStyle = .dark`, `mode = .tabBar`
  (iOS 18+), barra oculta hasta que el JS confirma el estado
  (`syncDock`), teardown en dismantle. iOS 26: tab bar Liquid Glass
  del sistema + `UITabAccessory` mini-player; iOS 18-25: UITab
  clasico + capsula legacy sobre la barra; iOS <18: tab bar clasica.
  El mismo contrato JS (`__musDockTab`, `__musDockAction`, `syncDock`
  con `--mus-dock-h`) — WebShell solo cambia el montaje (diff quirurgico
  verificado linea a linea).
- **Bug seguro corregido**: `UISearchTab` + `automaticallyActivatesSearch`
  se usaban bajo `#available(iOS 18)`, pero son API de iOS 26 (error de
  compilacion con deployment target 17). `configureTabs` ahora separa:
  iOS 26 = 3 UITab + UISearchTab **sin** tocar `automaticallyActivatesSearch`
  (default: circulo de lupa separado; sin `searchController` nativo en
  el slot no abre buscador del sistema, manda la web), iOS 18-25 = 4
  UITab normales, <18 = items clasicos.
- **Seis disparos de apply() por tick**: `updateDockFromJS` asigna cada
  campo solo si cambio, y `apply()` reconcilia lo estructural
  (barra/pestana/mini-player) solo si cambio la firma
  visible|tab|hasTrack (el progreso/caratula se actualizan solos: el
  mini-player SwiftUI observa el estado). La receta CombineLatest3 +
  removeDuplicates del auditor no compila tal cual (tuplas no Equatable).
- **Altura del mini-player**: la fila pasa de `maxHeight: .infinity`
  (conflicto con `intrinsicContentSize`) a min 50 / ideal 52.
- **UITabAccessory cacheado**: una sola instancia creada en
  `buildMiniPlayer` y reusada en cada `setBottomAccessory` (antes se
  reenvolvia la misma vista en cada montaje: riesgo de blanco a mitad
  de animacion).
- **Rama `prev` en JS**: el swipe a la derecha del mini-player llamaba
  `dockAction("prev")` y `__musDockAction` no tenia esa rama (vibraba
  sin cambiar). Anadida (prev / homePrev).
- **Feedback swipe arriba**: al arrastrar vertical la fila sube hasta
  18pt bajo el dedo (antes `.zero` hasta soltar).
- **Limpieza**: linea `art-` Cache-Control duplicada en `pumpStream`
  eliminada (preexistente). `.symbolEffect(.replace.downUp)` ->
  `.replace` (seguro en iOS 17, como el de §74). `MusApp` ya envolvia
  con `.ignoresSafeArea()` (verificado).

Inset inferior: iOS 26 devuelve 0 en `reservedBottomInsetPx` confiando
en que UIKit mete tab bar + accesorio en el safe area del web; <26 la
capsula legacy suma 68. VERIFICAR en dispositivo que la ultima fila de
Inicio/Biblioteca no quede tapada y que tocar Buscar abre la busqueda
web (si iOS 26 abriera su campo nativo, volver a
`automaticallyActivatesSearch = false` ya dentro del guard de iOS 26).

Verificado pre-compilacion: node --check OK (4 scripts), llaves
equilibradas (NativeTabDock 128/128, WebShell 482/482), cero
referencias a LiquidGlassDockHost/dockHost.

## §77 — Siguen fallando online/descargas: segunda pasada completa (3 auditorias + sondas en vivo)

El deadlock de §75 era real pero no la unica causa. Segunda ronda de
auditorias (streaming JS, descarga end-to-end, Innertube) cruzada con
sondas HTTP en vivo desde el host de desarrollo (los clientes y la
busqueda YTM/visitorData responden bien desde datacenter; TVHTML5
esta muerto — UNPLAYABLE — y las instancias Piped/Invidious por
defecto tambien; VISIONOS responde con URLs planas). Fixes:

**Swift (Downloads/LocalPlayer/WebShell/NativeTabDock)**
- `ensureVisitorData` ya no lanza fuera del bucle: su fallo se guarda
  en `lastError`, invalida y reintenta en el siguiente intento sin
  probar ningun cliente muerto. Los waiters ademas salen si el holder
  solto el semaforo (fallo del primer fetch) en vez de colgar.
  `vd` y cada `httpPost` topados al `resolveCap` restante.
- Cliente **ANDROID_VR** (num 28, paridad con Android, vivo en sonda)
  tras los VISIONOS; TVHTML5 queda el ultimo.
- Streaming: presupuestos coherentes — busqueda 20s->12s dentro del
  deadline de 35s, que ademas ahora ES el deadline (sin sub-timeouts
  que se pasen). Cache online: `durOK` 25s->90s (la entrada laxa se
  cacheaba y el lector la rechazaba siempre: re-resolucion completa
  en cada play). Ultimo recurso de duracion: si ningun candidato baja
  de 90s se devuelve el reproducible con menor diferencia en vez de
  tirar una URL buena.
- Probe equivalente a AVPlayer en streaming (`headerRangeOnly`):
  el fallback `?range=` solo vale para descargas (su downloadTask si
  conmuta); AVPlayer pide Range por header o 403. En descargas, un
  200 sin magia ahora tambien prueba `?range=`.
- Guardas de stall menos destructivas: 10s->25s al attach y
  waiting-stall 16->24 ticks (no descartar un item que aun carga).
- `yt-playability` ahora loggea tambien el `reason`.
- **Estado `dl:` ya no se pierde bloqueado**: `replayPending` incluye
  `dl:`/`search:` (antes el terminal se evaluaba contra el WebContent
  suspendido, se perdia, y el JS cancelaba su propia descarga buena).
- Dock: `dockSelectTab` encola la pestana si aun no hay webview (flush
  en didFinish), `dockEvalJS` + `__musForeground()` al re-anclar el web
  a otro slot (§76), y `edgeHex` en el estado.

**JS**
- Watchdog streaming 20s->42s (pasaba por encima del presupuesto
  Swift de 35s y mataba resoluciones validas).
- El reset de `__streamErrSkips` de §75 se anulaba solo: Swift
  reporta `playing=true` durante la resolucion (pos 0) y el tick lo
  reseteaba cada 500ms -> el tope de 3 saltos nunca llegaba y el
  fallback SDK era inalcanzable en shuffle/repeat. Ahora solo resetea
  con progreso real (`nativePos > 1500`).
- Fallback SDK de `handleStreamError` con `expectTrack` +
  `activateSdk()` (si no arranca, el poll rescata en vez de silencio).
- Piped JS: `scoreItem` extrae el videoId de `url=/watch?v=...`
  (antes descartaba TODOS los items Piped). Letras con concurrencia
  maxima 2 en `downloadAudioFor`. Deadlines de descarga 420s->720s y
  rescate por disco tambien en `playYouTubeInstead`.

**Color del album en el tiempo** (peticion del usuario): `#fill` del
reproductor en degradado `--p1 -> --edge`, el tiempo actual (`#cur`)
en `--edge`, `#homeFill` igual, y el progreso del mini-player nativo
en el `--edge` que-syncDock manda al estado (`edgeHex` -> `edgeColor`).

Verificado pre-compilacion: node --check OK (4 scripts), llaves CSS y
Swift equilibradas (Downloads +6/+6 sobre §76).
Pendiente en dispositivo: si aun asi falla, el anillo de debug ya
discrimina (stream-resolve-timeout / stream-dur-* / yt-playability
<cliente> <status> <reason> / dl-err / 'Sin descargar: working').
Las instancias Piped/Invidious por defecto estan muertas hoy (sonda
en vivo): el rescate real es ANDROID_VR/VISIONOS; Piped JS solo
sirve con instancia propia (`sp_piped`).

## §78 — Optimizacion sin romper espacios + letras instantaneas + auditoria global por zonas

Cuatro auditorias (agente especial global iOS + letras + streaming +
descargas) sobre HEAD 722eaf4. Cambios, todos de bajo riesgo y con los
espacios/layout verificados intactos salvo la portada vertical:

**Letras con respuesta inmediata (la queja principal)**
- `loadLyrics` reordenado: lo local primero y al instante — bare de
  cache o `.lrc` de disco se MUESTRA enseguida (con las palabras de
  sus tags `<mm:ss>` si las trae) y el agregador nativo queda como
  MEJORA en segundo plano que reemplaza si llega algo mejor y sigue
  siendo la misma cancion. Antes, offline con disco, se esperaba la
  cascada de red entera (techo 42,5s/60s) antes de leer el fichero.
  El hit local se persiste tambien en localStorage (antes solo mem).
- Gate offline real (`navigator.onLine === false`): sin red no se
  pide nativo ni LRCLIB JS, nota inmediata (sin envenenar la cache
  negativa). Online el orden de calidad no cambia.
- Single-flight JS de letras (`nativeLyricsFlight`) compartido por
  `loadLyrics`, `fetchNativeKaraokeLyrics` y el precalentado: una
  sola cascada por cancion (antes podian correr 2-3 en paralelo).
  Race de descarga 12s->25s coherente con el nuevo deadline Swift.
- Swift `LyricsService`: deadline global 20s comprobado entre
  proveedores (KuGou/LRCLIB ya no se lanzan si LyricsPlus agoto el
  tiempo), y la cache se busca tambien sin sufijo `-d<seg>` (un dur
  presente/ausente entre llamadas ya no fuerza otra cascada).
- `saveFile` del `.lrc` ya no se espera en `ensureLyricsCached`
  (localStorage manda; el disco escribe detras, sin bloquear colas).

**Streaming/descargas (restos de las auditorias)**
- `search()` tambien protege su `visitorData` con reintento (el fix
  §77 solo cubria `resolveAudio`); waiter de visitor con deadline
  total; cooldown 300s en cualquier status no-OK y en throws del
  player; pasada HLS sin URLs duplicadas; Subsonic de streaming con
  cancelacion; `bestAny` ya no se cachea (la cache lo rechazaba
  siempre: re-resolucion en cada play).
- LocalPlayer: un fallo de RESOLUCION (catch y watchdog) reintenta
  una vez con `retryCurrentStreamOnce` antes de entregar error;
  stall en `.paused` tras ready escala a reintento/error a los ~20s
  (antes: silencio indefinido); sin reset de `errStreak` al adjuntar.
- Cache de streams por query+trackId (dos versiones mismo titulo ya
  no se devuelven la URL equivocada; el prefetch pasa el id por todos
  los caminos) y expulsion de las entradas mas proximas a expirar
  (antes `removeAll` al pasar de 40).
- WebShell: `deliverPendingEndedError` reintenta 2/6/15s si la
  entrega falla; la poda de `pendingCache` nunca expulsa terminales
  `dl:` done:/error:; el shim devuelve la promesa de
  `playOnlineStreamNative` y JS la encadena a `handleStreamError`;
  `deleteDownload` invalida el throttle de `listDownloads` (+refresco
  del miss-memo de intercepcion); la caratula del dock ya no se
  re-descarga cada 1-2s cuando la URL esta rota (se conserva la clave).
- JS: `recoverLocal` con races (getCurrentState 3s, activateSdkRace)
  — si el SDK cuelga al volver de segundo plano ya no queda
  bloqueado para siempre; `__sdkWatch` con guarda in-flight;
  rescate por disco con REINTENTOS en ambas rutas de descarga (el
  shim cachea el listado 5s: un solo `find` leia la lista vieja) y
  deadlines a 1500s coherentes con el peor caso Swift (~1470s);
  `playYouTubeInstead` con extension tras bloqueo y cancelacion si
  cambia el token a mitad de descarga; el mapa de errores se marca
  DESPUES de manejar (si el handler lanzaba, la reentrega se perdia);
  `expectTrack.fb` no se desarma si la pista del fallback llega
  pausada; `streamMirrorIndex` busca el id en otra posicion si el
  indice miente; filas de ajustes: instancia Piped propia (prompt,
  guarda `sp_piped` y la manda a `setMusicSources` — la maquinaria
  Swift ya existia; timeouts del cascada fallback 5s->3s).

**Optimizacion / no romperse con el tiempo**
- `findLocalHit` con indice unico (mapas spid/base construidos una
  vez por lista; antes: hasta ~300 escaneos con JSON.parse por
  descarga en cada cambio de pista, y re-escaneo por poll del SDK
  cuando no habia copia — ahora con memo de miss por cancion).
- Operaciones de arte obsoletas ya no renderizan clips (guarda de
  vigencia por hash) y el tall-JPEG entra en la cola serial de arte
  en vez de detached paralelo; `artFailAt` podado a 1h.
- Caches JS acotadas al escribir: `mem` de letras (helper unico
  `setLrcMem`, 7 sitios), `artMem`, `palCache`, `pageCache` (80),
  `__streamTracks` (32) y mapas consumed de fin/error (64).

**UI pedida por el usuario**
- Barra de progreso COMO ANTES: color del album que se difumina a
  blanco a lo largo — `#fill`/`#homeFill` en degradado `--edge -> #fff` y el
  mini-player con `LinearGradient` color->blanco sobre el relleno
  (sin --edge sigue el primario de siempre). El #cur sigue en --edge.
- Vertical sin letras: la portada ocupa el espacio vacio — `#cw` en
  solo se estira al alto de su fila (contenedor con alto definido:
  `100cqh` ya significa algo), tope de tamano 440->620px y aire
  meta/times 22->14px respetando safe-areas. Horizontal intacto.

Diferido a proposito (riesgo > beneficio ahora): mirrors de
LyricsPlus en paralelo con TaskGroup, HLS para DESCARGAR (remux),
prefetch de la letra de la siguiente pista; instancias Piped
publicas por defecto (las verificadas hoy estan muertas: el usuario
puede poner la suya en Ajustes).

Verificado pre-compilacion: node --check OK (4 scripts), llaves CSS
y Swift equilibradas (Downloads +9/+9 sobre §77).

## §79 — Bateria/calor sin perder calidad + DJ Offline muy mejorado + espacios de las capturas + Solo Spotify

Auditorias: agente especial global iOS + zonas bateria, DJ Offline e
interfaz (con las capturas del usuario como evidencia). Sin tocar
arquitecturas verificadas; cada cambio es local y reversible.

**Espacios (lo que se veia en las capturas)**
- El desborde horizontal del panel NO era el padding de la hoja
  (box-sizing global ya existia): era el scroll-x del cuerpo +
  botones que pierden `border-box` por `all:unset`. Fix iOS-only:
  `.sheet-body`/`.home-scroll` con `overflow-x:hidden`, botones
  (.tab/.mus-pill-btn/.mus-chip/.rowdel/.mus-card) con
  `box-sizing:border-box; width:auto`, boton Buscar del buscador
  oculto en iOS (el teclado ya envia), `.dlwrap` con alineacion
  centrada y `min-width:0`, `.rowdel` 44x44 centrado (fuera las
  columnas altisimas), tarjeta DJ con `min-width:0` en el info.
- La nota inferior del panel quedaba bajo el Dock flotante: en
  iOS 26 el safe area del web NO incluye tab bar + accesorio
  (confirmado en capturas). `reservedBottomInsetPx` iOS 26 pasa a
  128 con mini-player / 72 sin el; CSS con `max(env, var)` una sola
  vez en `.sheet` (levanta nota y cuerpo) y `#panelBody` solo con
  respiro de 18px. En <26 sin cambios de comportamiento.
- **Escuchar en solo-Spotify**: toggle nuevo «Solo dispositivos
  Spotify» (persistencia `sp_dev_only_spotify`, solo iOS, visible
  siempre para poder quitarlo). Activado (defecto en iOS) oculta
  streaming nativo, fuentes/Subsonic/Piped, recargar letras,
  diagnostico, regenerar portadas y volumen; quedan este equipo,
  renombrar, la lista de dispositivos y Desconectar Spotify.

**Bateria/calor (sin bajar calidad visible ni sonora)**
- Artwork: los encodes completos de clips ya solo corren en primer
  plano (en background se difieren, el tall estatico cubre el Lock;
  al desbloquear se completan); precalentamiento de vecinas 6/3 ->
  2/1 (nominal) y 3->2 (fair).
- Timers: `tickLoop` a 1000ms oculto y 500ms en pausa sin cambios;
  karaoke sin trabajo duplicado tickLoop/RAF, RAF a ~30fps y
  `--p` cuantizado a pasos del 2% (el gradiente se repinta la mitad,
  imperceptible); `pollPlayer` en local tras 60s de gracia espacia
  a 45s; `sdkWatch` no pregunta oculto; `musLowPower` 5s->30s;
  fecha de Inicio formateada solo al cambiar de dia.
- Swift: `pushLocalState` en primer plano a max 2/s si solo cambia
  la posicion (play/pausa/fichero siguen al instante);
  `publish()` local iOS 27 con la misma guarda por firma que la web;
  poll de Connect bloqueado sonando a 15s (solo con >=10s de tema;
  el Lock interpola solo).
- GPU: fuera la animacion del boot invisible, `will-change` del
  mesh en iOS, y `#coverbg.raw` sin blur CSS (el camino bueno ya
  usa imagen pre-difuminada en canvas).

**DJ Offline muy mejorado**
- Normalizacion de verdad: el gain se DERIVA del `rmsDb` ya medido
  (clamp 0.32..1.0, sin reanalizar), y los temas sin perfil usan la
  MEDIANA de la biblioteca en vez de 0.85 fijo. Al detener el DJ el
  volumen ya no salta en el tema actual.
- Fade efectivo por cancion: `effectiveCrossfadeSec` (min pedido,
  25% del tema, outro util) usado en el trigger y en la duracion
  real del cruce — canciones cortas con fade 12s ahora cruzan a ~6s
  en vez de corte duro. Nuevo chip «No» (sin cruce).
- El deck saliente debe estar listo para cruzar (margen 1.2s si no):
  fuera el corte seco + fade-in desde cero inaudible.
- Orden musical por modo con selector greedy unico: Fiesta sube en
  rampa al pico al 65% y baja suave (antes: pico inmediato y caida a
  lo flojo), Chill banda baja 0.32-0.50 (antes terminaba en lo mas
  fuerte), Todo elige el vecino de energia mas cercano (antes:
  shuffle puro), Flow conserva su onda con penalizacion a dos
  cortos (<30s) seguidos en todos los modos.
- Sin repeticiones hasta agotar: `djPlayedFiles` (se limpia al
  agotar el ciclo en el replenish) + el historial nativo se anota
  ANTES del guard de cola vacia (el tema acabado ya no puede ser el
  primero del bloque siguiente) + veto duro en cuanto queda algo
  fresco en `buildOrderedSet`.
- Analisis en segundo plano controlado: epoca + registro en vuelo
  (parar/rearrancar cancela; dos prepareSet ya no duplican
  decodificaciones), el resto solo sin Low Power ni calor serious,
  perfiles de ficheros borrados podados al preparar el set.
- UX: progreso real del cruce en `djStateJSON` (pildora con % y
  tarjeta viva sin re-render: «Mezclando -> titulo · %», y el
  subtitulo de Siguiente deja de quedar rancio), boton «Terminar
  cruce» (djSkipMix nativo, solo visible mezclando), guard anti
  doble-tap al arrancar.

**Resto de auditorias (global/streaming)**
- El play principal JS por fin pasa el `trackId`: play y prefetch
  comparten cache y single-flight (misma clave) — antes resolvian
  dos veces la misma cancion. Watchdog JS 42s->80s para no matar el
  reintento unico de Swift a mitad.
- `dlHitIndex` ya no queda rancio tras hidratar metas (la firma era
  solo nombres) y el memo de miss solo se limpia si cambia la lista;
  `__dlMetaChecked` se marca solo tras guardar la meta.
- `recoverLocal`: una segunda intencion (force Lock o nueva
  generacion) se encadena tras la recuperacion en curso en vez de
  perderse; `__sdkWatch` con token monotone (single-flight sin
  carreras de limpieza).
- Entrega de fin/error: los reintentos 2/6/15s se REARMAN al llegar
  un terminal nuevo o al entregar bien el inicial.
- Arte del dock: un fallo ya no condena la portada de ese tema (ni
  re-descarga cada 1-2s): reintento unico a los 30s.
- `artFailAt` solo se marca si el encode llego a intentarse (las
  ops saltadas por hash ya no bloquean 60s la portada buena);
  cache `lyr-*.json` podada (>300 ficheros y >30MB, los mas viejos);
  `heroFocalCache`/`favTryAt` acotados.

Diferido a proposito: mirrors LyricsPlus en paralelo y beatmatch
del DJ (necesitan analisis nuevo y prueba en dispositivo), HLS
para descargar, boosts de gain >1 por AVPlayer (el volumen de
AVPlayer no pasa de 1; haria falta AVAudioMix), tall-JPEG en la
cola serial (enqueueArt no admite closures async, §78.1).

Verificado pre-compilacion: node --check OK (4 scripts), llaves
CSS/Swift equilibradas.

## §80 — Ajustes propio (nivel grafico incluido) + restos de streaming/descargas

Auditorias post-§79 (streaming y descargas). Nota de proceso: el lote
§79 se aplico tres veces por error y hubo que rehacer los Swift en
una pasada (§79.1-§79.3); §80 se ha aplicado en pasadas separadas por
fichero para que no vuelva a pasar.

**Ajustes organizado (nuevo)**
- Vista «Ajustes de la app» propia dentro de Escuchar en (fila siempre
  visible en iOS, tambien con Solo-Spotify activado; vuelve con
  «Escuchar en» al abrir el panel): Nivel grafico (preferencia +
  efectivo ahora, cicla con el mismo `cycleQuality`), Streaming
  online nativo, Fuentes de musica, Navidrome/Subsonic, Instancia
  Piped propia, Recargar letras, Regenerar portadas y Volumen.
  Con Solo-Spotify DESACTIVADO esas filas siguen inline en Escuchar
  en como hasta ahora (duplicacion deliberada de bajo riesgo).

**Streaming (restos)**
- El `trackId` por fin llega en el play principal: el handler de
  `playOnlineStreamNative` no pasaba `s(8)` — play y prefetch
  resolvian la misma cancion dos veces con claves distintas. Y el
  play ya no cancela el prefetch en curso (puede ser esta pista).
- Pausar durante la resolucion se respeta: ni reintentos ni error
  si el usuario pauso (Swift + JS); al reanudar se re-resuelve.
- El error duplicado `stream:m.*` ya no se adopta antes del chequeo
  de duplicado (adoptar un token viejo dejaba el tick sordo y la
  pista siguiente muda).
- Deadline unico desde que llega el play (`waitBegan+35`), waiter de
  vuelo topado a ese deadline, suelo de `resolveCap` real con
  `deadlineDate`; watchdog JS 80s->110s.
- Stream que sobrevive a la recarga del WebContent: persistencia
  `sp_stream_resume` (token/ctx/ventana de cola) al entrar y
  readquisicion en boot/foreground si el estado nativo sigue siendo
  ese token (antes JS despertaba en modo SDK con el audio sonando
  en Swift por duplicado).
- Duplicados con el mismo id: `playTrackSmart` acepta indice de
  ocurrencia desde las filas (playlist/recientes/populares/album/
  me gusta), validado por id antes de usarlo.
- Entrega fin/error: el contador de reintentos se rearma al fijar un
  pendiente nuevo y al limpiar en los handlers de play.

**Descargas (restos)**
- Subsonic primero DE VERDAD en descargas cuando es la prioridad
  elegida (antes Innertube siempre iba delante y el servidor LAN
  nunca se probaba si Innertube tardaba).
- Fallback Piped/Invidious por candidatos: se prueba cada instancia
  hasta que una descarga valida (antes la primera URL muerta mataba
  el fallback) y el error del fallback ya no queda tapado por el de
  Innertube.
- Deadline de descarga nativo deslizable (se renueva con cada chunk
  con progreso; 600s ya no anula descargas lentas sanas) y el de
  `downloadResolved` 300s->600s. Backoff de 1s entre intentos.
  `working` ya no se emite si el token de la operacion nacio muerto
  (ids reutilizados tras recarga).
- `timed()` ahora cubre tambien la lectura del cuerpo (antes un
  servidor que goteaba el cuerpo colgaba la descarga para siempre
  con `__dlRunning` puesto).
- El rescate YouTube encolado ya no se pierde al cambiar de token.
- `hydrateDlMeta` marca los 404 como comprobados (antes re-escaneaba
  en cada refresh para siempre).
- Dedup real de caratulas por sesion (el chequeo contra la lista de
  descargas nunca veia los .jpg: se re-descargaba la misma portada
  por pista del album).
- `ensureLyricsCached` con single-flight en todas las plataformas.
- Costes con bibliotecas grandes: la firma del indice hit se reusa
  la de `refreshDownloads` (sin re-join por llamada), el indice
  guarda la meta por nombre para `localQueueNames`, y
  `renderDownloads` parsea las metas UNA vez en un mapa para
  ordenar y pintar (antes: parse por comparacion y por fila).

Diferido a proposito (alcance iOS): fixes nativos de Android
(ytCancel con executor, deadline/206 del chunk Java, allowlist
.lrc/.json en saveFile/servidor local, exclusiones .part- en su
listado, alineacion de sanitize) — JS compartido si se beneficia
(timed, hydrate, dedupe, single-flight, deadlines). Resumen de
reanudacion tras corte de red: no implementado (re-resolver y
anexar de otra URL arriesga corrupcion; el deadline deslizable y
el backoff cubren el caso lento, no el corte).

Verificado pre-compilacion: node --check OK (4 scripts), llaves
CSS/Swift equilibradas.

## §81 — Fuera el karaoke (letras normales sincronizadas) + DJ con opciones + inclinacion 3D + EQ de auriculares

**Karaoke retirado (a peticion del usuario: gastaba recursos y se
desfasaba).** Fase A segura: las dos fuentes de `words` dejan de
producirlo (`buildLinesFromSynced` y `parseLRC` ponen `words: null`)
asi que nunca se construyen spans .kw, nunca arranca el RAF de
palabras y el nivel pasa a ser siempre `line`. La sincronia por
linea queda intacta (mismos t/s, mismo setActive/place/click-seek).
El `.lrc` descargado ahora se escribe solo con lineas `[mm:ss]`
texto (sin tags por palabra), tambien en la ruta «had» (que tenia
un bug preexistente: con cache v2 escribia el JSON crudo dentro del
.lrc) y en el fallback LRCLIB (tags fuera). Los .lrc ya descargados
con tags siguen valiendo: parseLRC limpia los tags del texto.
Las funciones del karaoke quedan muertas pero inocuas (Fase B de
borrado completo queda para cuando se verifique en dispositivo).
Textos visibles renombrados: «Recargar letras (sincronizadas)».

**DJ Offline: opciones seleccionables de verdad.**
- BUG principal corregido: con el DJ apagado, tocar Vibra/Cruce no
  seleccionaba nada (syncOfflineDJState revertia desde la cache
  nativa y Swift perdia el modo en reposo). Ahora las prefs solo se
  sobrescriben desde nativo con sesion activa, `updateOfflineDJ`
  guarda modo/fade/opciones tambien en reposo, y la config siempre
  llega al nativo.
- Nuevas opciones en la tarjeta: **Nivelar volumen** (normaliza por
  ganancia derivada SIN reanalizar; en No, volumen original 1.0;
  se aplica al momento si no hay mezcla en curso) y **Saltar silencio
  al empezar** (aplica al siguiente tema). Ambas persisten y viajan
  como argumentos centinela en start/update; estado en djStateJSON.
- Fade efectivo coherente: el trigger usa la duracion del PERFIL
  decodificado (no la meta, que miente) y la duracion real del fade
  es el efectivo por cancion (no el pedido a secas).
- Sin saltos en vivo: un fichero corrupto en primer plano ya no mata
  la sesion DJ (JS deriva a djNext en vez de parar y seguir con la
  cola de descargas); el deck saliente no suena si el usuario pauso
  justo al dispararse el cruce; el preroll fallido se puede
  reintentar en el siguiente tick.
- Sin repeticiones al cambiar de vibra en caliente (evita todo lo
  sonado, no solo los ultimos 8) y al reponer cola; al detener se
  limpia la cola/contador/sonados y el volumen solo se toca si
  habia sesion.
- Puerta >=2 sobre ficheros REALMENTE reproducibles en iOS (las
  listas JS cuentan webm/ogg), tambien en Swift (tracks.count >= 2).
- UX: siguientes 3 titulos en el subtitulo (tambien en vivo, sin
  re-render), titulo/boton de la tarjeta se refrescan en vivo,
  texto de pausa en pildora y tarjeta, la pildora en mezcla ya no
  lleva artista (el % no se corta), tarjeta visible aunque queden
  <2 descargadas si el DJ sigue activo, Terminar cruce se oculta al
  instante al tocarlo, analisis con epoca leida bajo lock y marcas
  en vuelo registradas al programar el lote del resto.
Descartado a proposito: pausa entre canciones (exige maquina de
estados nueva), cambiar el motor de orden (ya cubierto por vibra),
enhebrar mas posicionales al puente.

**Inclinacion 3D de la portada (estilo Seaglass/Onda, CoreMotion)**
- Servicio nativo de movimiento (CMMotionManager 20Hz, baseline al
  activar, topes +-14 grados, empuje solo si cambia >0.5 grados o
  cada 250ms, se para solo sin la app activa) que publica `tilt`
  por el puente; JS lo aplica a variables CSS del contenedor de la
  portada (perspectiva + rotateX/Y) y al brillo que cruza la caratula.
- Solo en vertical sin letras (solo), con toggle en Ajustes
  (defecto ON, respeta prefers-reduced-motion). Se apaga al salir
  de solo/oculto para no gastar bateria.

**Dock nativo mas animado**: `tabBarMinimizeBehavior = .onScrollDown`
(iOS 26) en vez de .never: la tab bar se minimiza al desplazar.

**Ecualizador de auriculares (investigacion + perfiles)**
- iOS no permite EQ por app sobre AVPlayer (sin reescribir el motor
  de audio con AVAudioEngine, que rompe Lock/metadatos/primacia).
  Lo que SI existe: Soundcore y QCY guardan el EQ EN los auriculares
  desde su app y persiste entre dispositivos. Nueva vista en Ajustes
  «Ecualizador de auriculares» con perfiles por modelo listos para
  aplicar alli (copiar al tocar): QCY H3S con los valores de la
  comunidad (32:-5 64:-4 125:-3 250:-2 500:-2 1k:-3 2k:+1 4k:+1
  8k:+3 16k:+4) y Soundcore P20i/R50i (tus 20i) con un punto de
  partida calido de graves + preset Bass Booster de su app.

**Resto de auditorias (streaming/descargas/bateria)**
- playOnlineStream pasa el trackId al handler (compartia cache con
  el prefetch); el play ya no cancela el prefetch en curso.
- Pausar durante la resolucion se respeta en Swift (retry/watchdog/
  catch) y en JS (handleStreamError no salta); el error duplicado
  stream:m.* se detecta ANTES de adoptar el token.
- Subsonic primero de verdad en descargas cuando es la prioridad;
  fallback Piped/Invidious por candidatos (prueba cada instancia
  hasta descargar valida y el error visible es el del fallback);
  deadline de descarga nativo deslizable con progreso + backoff
  entre intentos; `working` no se emite con token muerto.
- `timed()` cubre la lectura del cuerpo (sin cuelgues eternos);
  el rescate YT encolado no se pierde por cambio de token; hydrate
  marca los 404 como comprobados; dedupe de caratulas por sesion;
  `ensureLyricsCached` single-flight en todas las plataformas.
- Costes con bibliotecas grandes: firma del indice hit reusada,
  metas por nombre en el indice (localQueueNames sin re-parsear) y
  mapa unico de metas en renderDownloads.
- Bateria extra: maxAhead=0 con calor serio/critico/low-power
  (tampoco previas), cola Connect precarga max 2, existencia de
  clips comprobada antes de la decision Vision en el detached.
- Diferido: mirrors de LyricsPlus en paralelo, boost de ganancia
  >1 (AVPlayer no pasa de 1), fixes nativos Android (executor/
  ytCancel, chunk 206, allowlist .lrc/.json, .part en listados,
  sanitize) — los fixes JS compartidos si les aplican.

Verificado pre-compilacion: node --check OK (4 scripts), llaves
CSS/Swift equilibradas.
