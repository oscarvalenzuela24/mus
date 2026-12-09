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
bloqueo. Experimento en curso: **pre-arrancar el looper en `init`** (al lanzar
la app, antes de que exista audio del SDK) para que bloquear no arranque nada
nuevo; el heartbeat de 2 s solo reintenta en segundo plano.

Alternativas si esta no es la causa, en orden:

1. La primacía iOS 27 (`MediaSession` sin player real) consigue que el sistema
   suspenda la sesión de WebKit al bloquear → probar a no reclamar
   SystemPrimary mientras suena el SDK web.
2. El WebContent se suspende pese al looper → revisar `keepAlivePlayer.timeControlStatus`
   en el debug (`Now Playing iOS` en el panel de diagnóstico).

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
