# mus — Spotify en Fire TV / Android 8+

Panel de reproducción (carátula, letras sincronizadas LRCLIB, controles por
mando D-pad) derivado de `phonebox-hub-final.html`, sin dependencia de
PhoneBox: habla directo con la **Spotify Web API** (OAuth PKCE) y reproduce
**en el equipo donde está instalado**.

## Cómo suena “en este equipo” (dos vías, en este orden)

1. **Web Playback SDK dentro del WebView** — la página se registra como
   dispositivo «PhoneBox Hub» y el audio sale del propio equipo. Requiere
   Widevine/EME.
2. **App oficial de Spotify de ese equipo** — si el WebView no tiene EME, el
   panel detecta la app de Spotify instalada en el mismo equipo
   (`GET /me/player/devices`) y transfiere la reproducción ahí con
   `PUT /me/player`. El panel sigue en primer plano mostrando letras.

Al pulsar **≡** (en el reproductor) o **Explorar música** (en el inicio) se
abre la vista **Inicio**: a la izquierda «Seguir escuchando» y «Tus playlists»
para elegir, a la derecha lo que está sonando con sus controles, y abajo el
dispositivo actual («Cambiar» abre el selector). **Atrás** cierra vistas en
orden (detalle → panel → Inicio) sin salir de la app.

**Calidad gráfica** (botón «Gráficos» en Inicio e inicio; persistente):
*Automático* detecta por GPU/núcleos/memoria; *Bajo* = ligero sin efectos;
*Medio* = blur solo en superficies grandes, sin animaciones pesadas;
*Alto* = blur completo + animaciones; *Máximo* = extras (rebote en paneles,
carátula que respira) solo si la GPU aguanta — en TVs, Alto/Máximo nunca
activan el blur a pantalla completa ni el mesh animado.

> Probado en un Fire TV (AFTSS, Android 9, Amazon WebView Chromium 138):
> contexto seguro y `crypto.subtle` OK, pero **EME/Widevine no expuesto**
> (`NotSupportedError`) → en ese equipo manda la vía 2 (la app oficial de
> Spotify TV ya está instalada). En un móvil con WebView/Chrome actualizado
> la vía 1 suele funcionar; en PC con Chrome también.

En ambos casos: botón «Reproducir en esta pantalla / en «Equipo»» en el hub, y
el botón play del reproductor arranca la reproducción en este equipo si no
hay nada sonando en ningún sitio.

---

### Local en Android (WebView) y en Tizen (futuro)

- **WebView**: el SDK local necesita EME/Widevine. Android WebView lo niega si
  la app no concede `RESOURCE_PROTECTED_MEDIA_ID` en
  `WebChromeClient.onPermissionRequest` — ya concedido en esta APK (con eso el
  dispositivo «mus» se registra y suena local en Fire TV y en tablets donde el
  CDM responda a L3). El diagnóstico de *Escuchar en* muestra versión de
  Chrome/WebView, resultado EME y estado del reproductor.
- **Chrome (web)**: si un WebView no expone EME, abrir la versión web en
  Chrome puede dar Widevine (ver «Abrir mus en Chrome» en *Escuchar en*;
  requiere publicar la URL y guardarla en `sp_web_url`).
- **Samsung Tizen 6.0+**: su WebEngine (Chromium) sí expone EME con Widevine
  Modular L1 (v16.3 en Tizen 6.0). Una app web Tizen (`.wgt` con `config.xml`,
  privilegios `drmplay`/`tv.audio`, instalada en modo desarrollador) ejecutando
  este mismo HTML debería registrar «mus» como dispositivo local sin cambios
  de código (la cruceta ya mapea flechas/Enter/teclas multimedia). No hay
  ningún ajuste en el dashboard de Spotify que active el EME: es del cliente.

---

## Registros desde cero (solo tú puedes hacerlos, son tus cuentas)

Necesitas: **cuenta de Spotify con Premium activo** (la dueña de la app).

### 1. (Opcional pero recomendado) Publicar la web — Cloudflare Pages, gratis

La APK lleva el HTML dentro, pero publicar la misma página te sirve para
probar en PC/móvil y como vía de login alternativa.

1. Crea cuenta en <https://pages.cloudflare.com> (puedes entrar con Google).
2. *Workers & Pages → Create application → Pages → Upload assets*.
3. Arrastra **solo `index.html`** (el de la raíz de este proyecto) y pon de
   nombre de proyecto `phonebox-hub`.
4. Te dará una URL tipo `https://phonebox-hub.pages.dev` (si está ocupado,
   Cloudflare te da otro subdominio). **Anota la URL exacta.**

### 2. Spotify Developer Dashboard

1. Entra en <https://developer.spotify.com/dashboard> con la cuenta Premium.
2. *Create app*: nombre `mus`, descripción cualquiera, y en
   **Redirect URIs** añade estas tres (exactas, con barra final):

   ```
   https://<tu-subdominio>.pages.dev/
   http://127.0.0.1:8080/
   http://127.0.0.1:8766/callback
   phoneboxhub://callback
   mus://callback
   ```

3. En *APIs used*: marca **Web API** (y **Web Playback SDK** si aparece).
4. *Save*, abre la app y copia el **Client ID**.
5. *Settings → User Management*: añade tu propio correo si Spotify te lo pide
   y el de cualquier otra persona que vaya a usarlo (máx. 5 en Development
   Mode).
6. El **Client ID** ya está integrado en `index.html` (`const SP = …`); es un
   identificador público. El Client Secret **no** se usa (flujo PKCE) y no
   debe compartirse. Si algún día lo regeneras, sustituye ese valor.

### 3. Primera conexión

1. Instala la APK (abajo) o abre la URL de Cloudflare / `http://127.0.0.1:8080/`.
2. Pulsa **Conectar Spotify** → login y aceptar permisos.
3. Vuelve solo a la app (en la APK el login ocurre dentro del WebView).
4. **La primera vez en cada equipo**: si no aparece el botón
   «Reproducir en…», abre una vez la app oficial de Spotify en ese equipo y
   dale a play a algo; después el panel ya puede transferir ahí.

> Sin Premium activo en la cuenta dueña, Spotify bloquea la app. En plan
> familiar, la cuenta debe tener la invitación aceptada y domicilio verificado.

---

## Compilar e instalar la APK

Requisitos: JDK 17+ (en este PC: `~/development/jdk-21.0.12+8`, porque el
Java del sistema es solo JRE sin `javac`), Android SDK.

```bash
cd android
JAVA_HOME=$HOME/development/jdk-21.0.12+8 ./gradlew :app:assembleDebug
# APK en app/build/outputs/apk/debug/app-debug.apk  (minSdk 25 = Android 7.1,
# cubre Android 8 y Fire OS 6; targetSdk 34)

adb install -r app/build/outputs/apk/debug/app-debug.apk
```

En Fire TV sin ADB: *Configuración → Mi Fire TV → Opciones de desarrollador →
Aplicaciones de fuentes desconocidas*, y envía la APK con cualquier programa
de “send files to TV” o `adb connect <ip-del-firetv>:5555` + `adb install`.

La tarea Gradle `syncWeb` copia `../index.html` a `assets/` antes de
empaquetar: **edita siempre el `index.html` de la raíz**, no el de assets.

## Orden del proyecto

La raíz solo tiene código fuente y artefactos finales ignorados por git:

```text
index.html                 # ÚNICA fuente web (raíz manda)
android/                   # APK Fire TV/Android (WebView + Java)
ios/                       # Shell Swift + WKWebView (IPA por CI)
tizen/                     # Samsung Tizen .wgt (local y host HTTPS)
.github/workflows/         # Build iOS en macOS
scripts/
  sync-web.sh              # copia raíz -> android/assets e ios/web, verifica hash
  verify.sh [all|android|tizen|ios-web]
```

Después de editar `index.html`:

```bash
./scripts/sync-web.sh
./scripts/verify.sh          # JS + Android + Tizen (sin instalar nada)
```

Los `.apk`/`.wgt` de la raíz son salidas regenerables; no se versionan.

## Probar en PC (desarrollo)

```bash
cd phonebox-spotify-app        # la carpeta con index.html
python3 -m http.server 8080 --bind 127.0.0.1
# abre http://127.0.0.1:8080/  →  Conectar Spotify
```

En Chrome de escritorio el Web Playback SDK registra «mus» como
dispositivo y suena en el PC.

## Solución de problemas

| Síntoma | Causa probable | Solución |
|---|---|---|
| `INVALID_CLIENT: Invalid redirect URI` | La URI no coincide carácter a carácter | Registra la URI exacta usada (incluida la barra final); en local usa `http://127.0.0.1:8080/`, nunca `localhost` |
| 403 al conectar | Cuenta sin Premium o fuera de la lista (máx. 5) | Premium activo en la cuenta dueña; *Settings → User Management* |
| Playlists dan 403 en la app | Tu token se creó antes de pedir permiso de playlists | *Desconectar Spotify* (en el inicio o en la pestaña «Escuchar en») y vuelve a conectarte aceptando todos los permisos |
| Controles responden 404 | No hay sesión Connect activa | Abre la app oficial de Spotify en este equipo (o en otro) y reproduce algo una vez |
| No aparece «Reproducir en esta pantalla» | WebView sin Widevine/EME (probado: Fire TV AFTSS) | Se usa la app oficial de Spotify del equipo; en móvil actualiza Chrome/WebView |
| 429 | Rate limit de Spotify | El panel ya respeta `Retry-After`; no bajes el polling de 3 s |
| ❤ no coincide con “Me gusta” | Cambio de rutas de biblioteca | Se usa `/me/library` con respaldo a `/me/tracks` si Spotify devuelve 404 |
| Canción sin letras | LRCLIB no la tiene sincronizada | Se muestran letras planas si existen |

## Notas

- El favorito se sincroniza con «Me gusta» (`spotify:track:{id}`).
- La paleta de color sale de la carátula (`i.scdn.co`, CORS abierto) muestreada
  en canvas; si falla, queda la paleta por hash de pista.
- **Descarga de audio (experimental)**: «Descargar audio (YouTube)» en una
  playlist resuelve cada tema a un vídeo de YouTube (búsqueda vía Piped y
  cliente Innertube nativo en Java: VISIONOS → ANDROID_VR → TVHTML5, con
  visitorData de `sw.js_data`) y guarda el audio en `Música/mus/`. Se lista en
  *Descargado en este equipo* y se reproduce desde la propia app, con la letra
  cacheada si la descargaste antes. Es frágil por diseño (YouTube cambia y
  bloquea clientes) y el audio es de YouTube, no de Spotify.
- Las métricas de PC del hub original quedan ocultas en este modo (reloj +
  estado de Spotify). Clima con Open-Meteo queda como mejora futura.
- **BitChord** (github.com/kushagrasinghx/BitChord) fue revisado el
  2026-12-07: es un cliente de YouTube Music; su “integración Spotify”
  importa metadatos de playlists públicas y reproduce audio de YouTube, sin
  Web API ni reproducción Premium. No es reutilizable como motor aquí y su
  licencia GPLv3 aconseja no copiar código. No se copió nada.
