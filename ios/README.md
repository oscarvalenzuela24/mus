# mus para iOS — plan y andamiaje

La UI y la lógica de mus ya son web (`../index.html`, el mismo archivo que sirve la APK
de Android). La versión iOS reutiliza ese archivo dentro de un shell nativo mínimo
(**WKWebView + Swift**), cambiando solo la capa nativa:

| Pieza Android | Equivalente iOS |
|---|---|
| WebView + WebChromeClient (Widevine) | WKWebView + handler de scheme `musapp://` |
| Puente `NativeBridge` (22 métodos) | Shim JS inyectado en document-start + `WKScriptMessageHandler` (mismos nombres) |
| `MediaPlayer` local | `AVPlayer` (`Shell/LocalPlayer.swift`) |
| `MediaNotifier` (MediaSession) | `MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` |
| Login en el mismo WebView | `ASWebAuthenticationSession` (callback `mus://callback`) |
| `Innertube.java` (descargas) | **Pendiente de portar** a Swift/URLSession (`Shell/Downloads.swift`) |
| Notificación con seekbar | Lock Screen del sistema (iOS la dibuja sola) |

## Portada animada en Lock Screen (iOS 26+)

El análisis que trajiste es correcto en lo esencial, con estas precisiones (doc oficial
de Apple, “Providing animated artwork for media items”):

- `MPMediaItemAnimatedArtwork` (iOS 26+) se publica en `MPNowPlayingInfoCenter` con las
  claves `MPNowPlayingInfoProperty1x1AnimatedArtwork` y/o `…3x4AnimatedArtwork`;
  consulta `supportedAnimatedArtworkKeys` porque el sistema ignora las no soportadas.
- No es un GIF: es un **vídeo local** (file URL) + imagen estática de preview (idealmente
  el primer frame). El sistema puede volver a la estática en bajo consumo, Reduce Motion,
  datos reducidos o estrés térmico.
- Sin sesión de audio local activa (AVPlayer + AVAudioSession `.playback`) no hay
  Lock Screen que valga: el truco funciona de lleno con las **canciones descargadas**.
  El SDK de Spotify dentro de WKWebView en iOS tiene limitaciones conocidas de
  autoplay/segundo plano (hay que construir el `Spotify.Player` tras un gesto del
  usuario y puede pausar al bloquear) — para esas pistas, Connect a otro dispositivo
  o la copia local descargada.

### Generar el clip de arte animado

Las portadas de Spotify son JPG estáticos. `Shell/ArtworkVideo.swift` genera el clip
(5 s en bucle, zoom Ken Burns que va y vuelve sin salto) la primera vez que una
portada suena, y lo cachea por hash estable de la URL de la portada:

- 1:1: zoom-out/zoom-in suave (Ken Burns) sobre la portada cuadrada.
- 3:4: recorte vertical centrado con el mismo movimiento.
- Guardar como `<base>_art1x1.mp4` / `<base>_art3x4.mp4` en `Documents/mus/`
  (mismo sitio que el audio y la portada `.jpg` que ya descarga mus).
- `artworkID` estable por álbum (p. ej. hash de la URL de portada) para que el sistema
  no re-descargue el vídeo en cada cambio de pista.
- El JS debe pasar el nombre base del fichero a `setMediaInfo` cuando suena un local
  (hoy Android no lo necesita; en iOS sí para localizar el clip).

## Login

- Añadir `mus://callback` como redirect URI adicional en el dashboard de Spotify
  (el JS ya lo usa si `window.__musIOS` existe; en Android no cambia nada).
- El código vuelve por `ASWebAuthenticationSession` y se recarga la app con
  `musapp://app/index.html?code=…` (el `bootSpotify` ya lee el código de la URL
  antes que del puente).

## Qué queda por hacer (en orden)

1. **Xcode en un Mac** (aquí no se puede compilar IPA): el repo ya trae
   `project.yml` para XcodeGen — en el Mac:
   `brew install xcodegen && cd ios && xcodegen generate && open Mus.xcodeproj`
   (alternativa sin XcodeGen: proyecto App nuevo y arrastrar `Shell/` + `web/`).
   Después: Signing → tu equipo (cuenta gratuita = caduca a los 7 días;
   cuenta Developer = permanente), y Run en el iPhone.
   El `Info.plist` ya declara `UIBackgroundModes: audio` vía el `project.yml`.
2. Portar `Innertube.java` → Swift (resolve + descarga con Range y verificación).
3. `ArtworkVideoMaker`: generar los clips 1:1/3:4 al descargar; pasar la base a
   `setMediaInfo`.
4. Ajuste en el JS para iOS: construir el `Spotify.Player` tras gesto del usuario
   (requisito de autoplay en Safari/WKWebView) y probar el registro en un iPhone real.
5. Probar en iPhone con iOS 26: Lock Screen expandida con arte animado en una
   canción descargada.

## Sincronizar el web

Como en Android, `web/index.html` es una copia: tras editar `../index.html` hay que
copiarla aquí (y a `../android/app/src/main/assets/index.html`).
