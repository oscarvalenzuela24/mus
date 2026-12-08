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

## Qué probar primero (en este orden)

1. mus abre a pantalla completa y navega con el mando (Return 101, Back 10009).
2. Pulsas conectar: ¿abre Spotify o da error de redirect?
3. *Escuchar en* → diagnóstico: `Contexto seguro`, `Widevine (audio)`,
   `Reproductor local: listo/no listo`, `Último error SDK`.
4. Conecta o suena algo: si el SDK registra (`listo`), hay audio en la TV.
