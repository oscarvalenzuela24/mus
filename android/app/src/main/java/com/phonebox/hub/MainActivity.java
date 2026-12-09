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
import android.webkit.ConsoleMessage;
import android.webkit.JavascriptInterface;
import android.webkit.PermissionRequest;
import android.webkit.RenderProcessGoneDetail;
import android.webkit.WebResourceError;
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
    private volatile String currentUrl = "";
    private volatile boolean tvImeOpen = false;
    private volatile boolean panelOpenNative = false;
    private boolean backLatch = false;
    private volatile boolean fullscreenOn = true;
    private PowerManager.WakeLock wakeLock;
    private WifiManager.WifiLock wifiLock;
    private PowerManager.WakeLock dlWakeLock;
    private MediaNotifier notifier;
    private android.media.MediaPlayer localPlayer;
    private String localFileName = "";
    private boolean localPrepared = false;
    private android.media.AudioManager audioManager;
    private android.media.AudioManager.OnAudioFocusChangeListener focusListener;
    private android.media.AudioFocusRequest focusRequest;
    private boolean pausedByFocusLoss = false;
    private boolean duckedByFocus = false;
    private volatile String localStateCache = "none";
    private long lastWebRecoveryAt = 0;
    private final ConcurrentHashMap<Integer, String> dlStatus = new ConcurrentHashMap<>();
    private final ConcurrentHashMap<Integer, String> searchResults = new ConcurrentHashMap<>();
    private int searchSeq = 0;
    private int dlWakeCount = 0;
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
        // OJO: las tablets Fire (KF*) son AMAZON pero NO son TV.
        return model.startsWith("AFT") || model.contains("BRAVIA") || model.contains("TV");
    }

    /** El puente nativo solo debe responder en la pagina de la app, nunca en
     *  paginas externas cargadas en el mismo WebView (login, enlaces). */
    private boolean isAppOrigin() {
        try {
            String h = Uri.parse(currentUrl == null ? "" : currentUrl).getHost();
            return ASSET_HOST.equals(h);
        } catch (Exception e) {
            return false;
        }
    }

    /** Estado del player local para el JS. SOLO hilo UI (callbacks del MediaPlayer). */
    private String buildLocalState() {
        try {
            if (localPlayer == null || !localPrepared) return "none";
            return (localPlayer.isPlaying() ? "true" : "false") + "|" + localPlayer.getCurrentPosition() + "|" + localPlayer.getDuration() + "|" + localFileName;
        } catch (Exception e) {
            return "none";
        }
    }

    private void refreshLocalStateCache() {
        localStateCache = buildLocalState();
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
                @Override public void run() {
                    try {
                        Uri au = Uri.parse(u == null ? "" : u);
                        if (!"https".equals(au.getScheme()) || !"accounts.spotify.com".equals(au.getHost())
                                || au.getPath() == null || !au.getPath().startsWith("/authorize")) return;
                        if (webView != null) webView.loadUrl(u);
                    } catch (Exception ignored) {}
                }
            });
        }

        @JavascriptInterface
        public void setPanelOpen(boolean open) {
            if (!isAppOrigin()) return;
            panelOpenNative = open;
        }

        @JavascriptInterface
        public void setFullscreen(final boolean fs) {
            if (!isAppOrigin()) return;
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
            if (!isAppOrigin()) return;
            if (notifier != null) notifier.update(title, artist, coverUrl, durMs, playing == 1, posMs, colorHex);
        }

        @JavascriptInterface
        public void clearMedia() {
            if (!isAppOrigin()) return;
            if (notifier != null) notifier.clear();
        }

        @JavascriptInterface
        public boolean showKeyboard() {
            if (!isAppOrigin()) return false;
            final boolean[] out = {false};
            final java.util.concurrent.CountDownLatch latch = new java.util.concurrent.CountDownLatch(1);
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (webView != null) webView.requestFocus();
                        InputMethodManager imm = (InputMethodManager) getSystemService(INPUT_METHOD_SERVICE);
                        out[0] = imm != null && webView != null && imm.showSoftInput(webView, InputMethodManager.SHOW_FORCED);
                    } catch (Exception e) {
                        out[0] = false;
                    }
                    latch.countDown();
                }
            });
            try { latch.await(500, java.util.concurrent.TimeUnit.MILLISECONDS); } catch (Exception ignored) {}
            return out[0];
        }

        @JavascriptInterface
        public void openExternal(final String url) {
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        Uri eu = Uri.parse(url == null ? "" : url);
                        String es = eu.getScheme();
                        if (!"https".equals(es) && !"market".equals(es)) return;
                        Intent i = new Intent(Intent.ACTION_VIEW, eu);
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
                    if (imm != null && webView != null) imm.hideSoftInputFromWindow(webView.getWindowToken(), 0);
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
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (on) {
                            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
                            if (wakeLock == null && pm != null) {
                                wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mus:playback");
                                wakeLock.setReferenceCounted(false);
                            }
                            if (wakeLock != null) {
                                // Renovar la expiración: el JS llama setKeepAwake seguido,
                                // si solo adquiriéramos una vez, a las 4 h el lock caduca en silencio.
                                try { if (wakeLock.isHeld()) wakeLock.release(); } catch (Exception ignored) {}
                                wakeLock.acquire(4 * 60 * 60 * 1000L);
                            }
                            getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
                            try {
                                WifiManager wm = (WifiManager) getApplicationContext().getSystemService(WIFI_SERVICE);
                                if (wifiLock == null && wm != null) {
                                    wifiLock = wm.createWifiLock(WifiManager.WIFI_MODE_FULL, "mus:wifi");
                                    wifiLock.setReferenceCounted(false);
                                }
                                if (wifiLock != null && !wifiLock.isHeld()) wifiLock.acquire(); /* WifiLock no tiene acquire(timeout); se libera en setKeepAwake(false) */
                            } catch (Exception ignored) {
                            }
                        } else {
                            if (wakeLock != null && wakeLock.isHeld()) wakeLock.release();
                            getWindow().clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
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
            if (!isAppOrigin()) return -1;
            final int id;
            synchronized (dlStatus) {
                id = ++dlSeq;
                if (dlStatus.size() > 100) {
                    java.util.Iterator<java.util.Map.Entry<Integer, String>> it = dlStatus.entrySet().iterator();
                    while (it.hasNext()) {
                        java.util.Map.Entry<Integer, String> e = it.next();
                        if (e.getValue().startsWith("done:") || e.getValue().startsWith("error:")) it.remove();
                    }
                }
            }
            dlStatus.put(id, "working");
            final String safeBase = sanitizeBase(baseName);
            new Thread(new Runnable() {
                @Override public void run() {
                    File out = null;
                    File part = null;
                    try {
                        // Que la pantalla no duerma la CPU a mitad de descarga (tablets Android 8); contador para descargas en paralelo
                        try {
                            PowerManager pm = (PowerManager) getSystemService(POWER_SERVICE);
                            synchronized (dlStatus) {
                                if (dlWakeCount == 0 && pm != null) {
                                    dlWakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "mus:download");
                                    dlWakeLock.setReferenceCounted(false);
                                    dlWakeLock.acquire(10 * 60 * 1000L);
                                }
                                dlWakeCount++;
                            }
                        } catch (Exception ignored) {
                        }
                        Innertube.AudioTrack t = Innertube.resolveAudio(videoId);
                        String ext = Innertube.extForMime(t.mime);
                        out = new File(musDir(), safeBase + ext);
                        part = new File(musDir(), safeBase + ".part-" + id + ext);
                        Innertube.download(t, part);
                        if (!part.renameTo(out)) {
                            if (out.exists()) out.delete();
                            if (!part.renameTo(out)) throw new java.io.IOException("rename download fallido");
                        }
                        dlStatus.put(id, "done:" + out.getName());
                    } catch (Exception e) {
                        try { if (part != null && part.exists()) part.delete(); } catch (Exception ignored) {}
                        String m = e.getMessage() == null ? String.valueOf(e) : e.getMessage();
                        if (m.length() > 180) m = m.substring(0, 180);
                        dlStatus.put(id, "error:" + m);
                    } finally {
                        try {
                            synchronized (dlStatus) {
                                dlWakeCount--;
                                if (dlWakeCount <= 0) {
                                    dlWakeCount = 0;
                                    if (dlWakeLock != null && dlWakeLock.isHeld()) dlWakeLock.release();
                                }
                            }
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
            if (!isAppOrigin()) return "[]";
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

        /** Búsqueda Innertube asíncrona (respaldo si Piped cae); resultado con ytSearchResult(id). */
        @JavascriptInterface
        public int ytSearchAsync(final String query) {
            if (!isAppOrigin()) return -1;
            final int id;
            synchronized (searchResults) { id = ++searchSeq; }
            new Thread(new Runnable() {
                @Override public void run() {
                    try {
                        searchResults.put(id, Innertube.search(query));
                    } catch (Exception e) {
                        searchResults.put(id, "[]");
                    }
                }
            }).start();
            return id;
        }

        @JavascriptInterface
        public String ytSearchResult(int id) {
            String s = searchResults.remove(id);
            return s == null ? "" : s;
        }

        @JavascriptInterface
        public boolean deleteDownload(String filename) {
            try {
                if (filename == null || filename.contains("/") || filename.contains("..")) return false;
                File f = new File(musDir(), filename);
                if (!new File(musDir().getCanonicalPath()).equals(f.getCanonicalFile().getParentFile())) return false;
                return f.exists() && f.delete();
            } catch (Exception e) {
                return false;
            }
        }

        /** Guarda un archivo (carátula) en Música/mus desde base64. */
        @JavascriptInterface
        public boolean saveFile(String filename, String base64) {
            if (!isAppOrigin()) return false;
            java.io.FileOutputStream fos = null;
            File tmp = null;
            try {
                if (filename == null || base64 == null || filename.contains("/") || filename.contains("\\") || filename.contains("..")) return false;
                String low = filename.toLowerCase(java.util.Locale.US);
                if (!(low.endsWith(".jpg") || low.endsWith(".jpeg"))) return false;
                if (base64.length() > 3000000) return false;
                File f = new File(musDir(), filename);
                if (!new File(musDir().getCanonicalPath()).equals(f.getCanonicalFile().getParentFile())) return false;
                byte[] data = android.util.Base64.decode(base64, android.util.Base64.DEFAULT);
                tmp = new File(musDir(), filename + ".part-save");
                fos = new java.io.FileOutputStream(tmp);
                fos.write(data);
                fos.close();
                fos = null;
                if (!tmp.renameTo(f)) {
                    if (f.exists()) f.delete();
                    if (!tmp.renameTo(f)) return false;
                }
                return true;
            } catch (Exception e) {
                return false;
            } finally {
                try { if (fos != null) fos.close(); } catch (Exception ignored) {}
                try { if (tmp != null && tmp.exists()) tmp.delete(); } catch (Exception ignored) {}
            }
        }

        /** Reproducción local con MediaPlayer nativo (fiable en Android 8, sin depender del stack de media del WebView). */
        @JavascriptInterface
        public boolean playLocalFileNative(final String filename) {
            if (!isAppOrigin()) return false;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (localPlayer != null && filename.equals(localFileName)) {
                            if (localPrepared) { try { if (!localPlayer.isPlaying()) localPlayer.start(); } catch (Exception ignored) {} }
                            return;
                        }
                        File f = new File(musDir(), filename == null ? "" : filename);
                        if (filename == null || filename.contains("/") || filename.contains("\\") || filename.contains("..")
                                || !new File(musDir().getCanonicalPath()).equals(f.getCanonicalFile().getParentFile())
                                || !f.isFile()) {
                            if (webView != null) webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('no-existe')", null);
                            return;
                        }
                        if (!f.exists()) {
                            webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('no-existe')", null);
                            return;
                        }
                        if (localPlayer != null) {
                            try { localPlayer.release(); } catch (Exception ignored) {}
                            localPlayer = null;
                            localPrepared = false;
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
                                if (mp != localPlayer) return;
                                localPrepared = true;
                                mp.start();
                                refreshLocalStateCache();
                                webView.evaluateJavascript("window.__localNativeReady && window.__localNativeReady(" + mp.getDuration() + ")", null);
                            }
                        });
                        localPlayer.setOnCompletionListener(new android.media.MediaPlayer.OnCompletionListener() {
                            @Override public void onCompletion(android.media.MediaPlayer mp) {
                                if (mp != localPlayer) return;
                                refreshLocalStateCache();
                                webView.evaluateJavascript("window.__localNativeEnded && window.__localNativeEnded()", null);
                            }
                        });
                        localPlayer.setOnErrorListener(new android.media.MediaPlayer.OnErrorListener() {
                            @Override public boolean onError(android.media.MediaPlayer mp, int what, int extra) {
                                if (mp != localPlayer) return true;
                                pausedByFocusLoss = false;
                                duckedByFocus = false;
                                localPrepared = false;
                                try { mp.release(); } catch (Exception ignored) {}
                                if (localPlayer == mp) { localPlayer = null; localFileName = ""; }
                                localStateCache = "none";
                                webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('native-" + what + "-" + extra + "')", null);
                                return true;
                            }
                        });
                        localPlayer.prepareAsync();
                    } catch (Exception e) {
                        localPrepared = false;
                        try { if (localPlayer != null) { localPlayer.release(); localPlayer = null; } } catch (Exception ignored) {}
                        localFileName = "";
                        webView.evaluateJavascript("window.__localNativeError && window.__localNativeError('prepare')", null);
                    }
                }
            });
            return true;
        }

        @JavascriptInterface
        public void pauseLocalNative() {
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    pausedByFocusLoss = false;
                    try { if (localPlayer != null && localPlayer.isPlaying()) localPlayer.pause(); } catch (Exception ignored) {}
                    refreshLocalStateCache();
                }
            });
        }

        @JavascriptInterface
        public void resumeLocalNative() {
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try { if (localPlayer != null && localPrepared && !localPlayer.isPlaying()) localPlayer.start(); } catch (Exception ignored) {}
                    refreshLocalStateCache();
                }
            });
        }

        @JavascriptInterface
        public void seekLocalNative(final int ms) {
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try { if (localPlayer != null) localPlayer.seekTo(ms); } catch (Exception ignored) {}
                }
            });
        }

        @JavascriptInterface
        public void stopLocalNative() {
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    try {
                        if (localPlayer != null) { localPlayer.release(); localPlayer = null; }
                        localPrepared = false;
                        pausedByFocusLoss = false;
                        duckedByFocus = false;
                        localFileName = "";
                        localStateCache = "none";
                        if (audioManager != null) {
                            if (Build.VERSION.SDK_INT >= 26 && focusRequest != null) audioManager.abandonAudioFocusRequest(focusRequest);
                            else if (focusListener != null) audioManager.abandonAudioFocus(focusListener);
                        }
                    } catch (Exception ignored) {}
                }
            });
        }

        /** "playing|posMs|durMs|file" para sincronizar el modo música (lyrics/progreso). */
        @JavascriptInterface
        public String localState() {
            if (!isAppOrigin()) return "none";
            runOnUiThread(new Runnable() {
                @Override public void run() { refreshLocalStateCache(); }
            });
            return localStateCache;
        }

        /** Tras el login, el historial ya no debe poder volver a la página de autorización. */
        @JavascriptInterface
        public void clearHistory() {
            if (!isAppOrigin()) return;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    if (webView != null) webView.clearHistory();
                }
            });
        }

        @JavascriptInterface
        public String consumeCode() {
            if (!isAppOrigin()) return "";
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

        // Sin FLAG_KEEP_SCREEN_ON permanente: lo activa setKeepAwake() solo reproduciendo.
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

        if ((getApplicationInfo().flags & android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
            WebView.setWebContentsDebuggingEnabled(true);
        }
        webView.addJavascriptInterface(new Bridge(), "NativeBridge");
        webView.setWebChromeClient(new WebChromeClient() {
            @Override
            public boolean onConsoleMessage(ConsoleMessage msg) {
                if ((getApplicationInfo().flags & android.content.pm.ApplicationInfo.FLAG_DEBUGGABLE) != 0) {
                    try { Log.d("mus-web", msg.message() + " (" + msg.sourceId() + ":" + msg.lineNumber() + ")"); } catch (Exception ignored) {}
                }
                return true;
            }
            // CLAVE para el local: sin conceder RESOURCE_PROTECTED_MEDIA_ID, el WebView
            // deniega requestMediaKeySystemAccess en silencio (Widevine -> NotSupportedError)
            // y el Spotify Web Playback SDK nunca registra el dispositivo local.
            @Override
            public void onPermissionRequest(PermissionRequest request) {
                try {
                    Uri origin = request.getOrigin();
                    if (origin != null && ASSET_HOST.equals(origin.getHost())) {
                        request.grant(new String[]{PermissionRequest.RESOURCE_PROTECTED_MEDIA_ID});
                    } else {
                        request.deny();
                    }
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
                try { if (!ASSET_HOST.equals(Uri.parse(url == null ? "" : url).getHost())) panelOpenNative = false; } catch (Exception ignored) {}
                // El puente NO se retira en la página de login: en WebViews viejos (Android 8)
                // la reinyección en onPageStarted llega tarde para el script de arranque y
                // el login dejaba de llegar a tiempo (error 400 / sin conectar). El puente se
                // registra una vez al crear el WebView; el único origen externo que se carga
                // aquí es accounts.spotify.com (confiable).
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
            public boolean onRenderProcessGone(WebView view, RenderProcessGoneDetail detail) {
                long now = System.currentTimeMillis();
                boolean quickRepeat = now - lastWebRecoveryAt < 30000;
                lastWebRecoveryAt = now;
                try { view.destroy(); } catch (Exception ignored) {}
                if (webView == view) webView = null;
                if (quickRepeat) {
                    // Segundo crash seguido: recrear igualmente (con respiro), nunca dejar WebView zombie.
                    new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(new Runnable() {
                        @Override public void run() { recreate(); }
                    }, 4000);
                } else {
                    recreate();
                }
                return true;
            }

            @Override
            public void onReceivedError(WebView view, WebResourceRequest request, WebResourceError error) {
                super.onReceivedError(view, request, error);
                try {
                    if (request != null && request.isForMainFrame() && ASSET_HOST.equals(request.getUrl().getHost())) {
                        long now = System.currentTimeMillis();
                        if (now - lastWebRecoveryAt >= 10000) {
                            lastWebRecoveryAt = now;
                            view.postDelayed(new Runnable() {
                                @Override public void run() { if (webView != null) webView.loadUrl(ASSET_URL); }
                            }, 800);
                        }
                    }
                } catch (Exception ignored) {}
            }

            @Override
            public boolean shouldOverrideUrlLoading(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                if (REDIRECT_SCHEME.equals(uri.getScheme())) {
                    handleOAuthUri(uri);
                    return true;
                }
                String scheme = uri.getScheme();
                if ("http".equals(scheme) || "https".equals(scheme)) {
                    String host = uri.getHost();
                    boolean okHost = ASSET_HOST.equals(host) || (host != null && (host.equals("accounts.spotify.com") || host.endsWith(".spotify.com")));
                    if (!okHost) {
                        try {
                            Intent ext = new Intent(Intent.ACTION_VIEW, uri);
                            ext.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                            startActivity(ext);
                        } catch (Exception ignored) {}
                        return true;
                    }
                }
                return false;
            }

            @Override
            public WebResourceResponse shouldInterceptRequest(WebView view, WebResourceRequest request) {
                Uri uri = request.getUrl();
                if (!ASSET_HOST.equals(uri.getHost())) return null;
                String p = uri.getPath();
                if (p != null && p.startsWith("/local/")) return serveLocalFile(uri, request.getRequestHeaders());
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
            hdrs.put("X-Content-Type-Options", "nosniff");
            if (path.equals("index.html")) {
                hdrs.put("Content-Security-Policy",
                        "default-src 'self' data: blob: https: http://192.168.3.193:*; "
                        + "script-src 'self' 'unsafe-inline' https://sdk.scdn.co https://cdnjs.cloudflare.com; "
                        + "style-src 'self' 'unsafe-inline'; object-src 'none'; base-uri 'self'");
            }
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
    private WebResourceResponse rangeNotSatisfiable(long len) {
        WebResourceResponse r416 = new WebResourceResponse("text/plain", "UTF-8", new ByteArrayInputStream(new byte[0]));
        java.util.Map<String, String> h416 = new java.util.HashMap<>();
        h416.put("Content-Range", "bytes */" + len);
        h416.put("Content-Length", "0");
        r416.setResponseHeaders(h416);
        r416.setStatusCodeAndReasonPhrase(416, "Range Not Satisfiable");
        return r416;
    }

    private WebResourceResponse serveLocalFile(Uri uri, java.util.Map<String, String> reqHeaders) {
        try {
            String encoded = uri.getEncodedPath();
            if (encoded == null) return notFoundResp();
            String name = URLDecoder.decode(encoded.substring("/local/".length()), "UTF-8");
            if (name.contains("/") || name.contains("\\") || name.contains("..")) return notFoundResp();
            String lowN = name.toLowerCase(java.util.Locale.US);
            if (!(lowN.endsWith(".m4a") || lowN.endsWith(".webm") || lowN.endsWith(".mp3") || lowN.endsWith(".ogg") || lowN.endsWith(".jpg") || lowN.endsWith(".jpeg") || lowN.endsWith(".png"))) return notFoundResp();
            File f = new File(musDir(), name);
            if (!f.exists() || !f.isFile()) return notFoundResp();
            if (!new File(musDir().getCanonicalPath()).equals(f.getCanonicalFile().getParentFile())) return notFoundResp();
            long len = f.length();
            long start = 0, end = len - 1;
            boolean partial = false;
            String range = reqHeaders != null ? reqHeaders.get("Range") : null;
            if (range == null && reqHeaders != null) range = reqHeaders.get("range");
            if (range != null && range.startsWith("bytes=") && len > 0) {
                try {
                    String spec = range.substring(6).split(",")[0].trim();
                    int dash = spec.indexOf('-');
                    if (dash >= 0) {
                        String a = spec.substring(0, dash).trim(), b = spec.substring(dash + 1).trim();
                        if (a.isEmpty()) {
                            long suffix = Long.parseLong(b);
                            if (suffix <= 0) throw new NumberFormatException("suffix");
                            start = Math.max(0, len - suffix); end = len - 1;
                        } else {
                            start = Long.parseLong(a);
                            end = b.isEmpty() ? len - 1 : Long.parseLong(b);
                        }
                        if (start < 0 || start >= len || end < start) return rangeNotSatisfiable(len);
                        if (end >= len) end = len - 1;
                        partial = true;
                    }
                } catch (NumberFormatException nfe) {
                    return rangeNotSatisfiable(len);
                }
            }
            java.io.FileInputStream fis = new java.io.FileInputStream(f);
            if (partial && start > 0) {
                long skipped = 0;
                while (skipped < start) {
                    long sk = fis.skip(start - skipped);
                    if (sk <= 0) { if (fis.read() < 0) break; sk = 1; }
                    skipped += sk;
                }
            }
            WebResourceResponse r = new WebResourceResponse(mimeFor(name), "UTF-8", fis);
            java.util.Map<String, String> hdrs = new java.util.HashMap<>();
            hdrs.put("Cache-Control", "no-cache");
            hdrs.put("X-Content-Type-Options", "nosniff");
            hdrs.put("Accept-Ranges", "bytes");
            hdrs.put("Content-Length", String.valueOf(partial ? (end - start + 1) : len));
            if (partial) {
                hdrs.put("Content-Range", "bytes " + start + "-" + end + "/" + len);
                r.setStatusCodeAndReasonPhrase(206, "Partial Content");
            }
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
                        try {
                            if (change == android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
                                    || change == android.media.AudioManager.AUDIOFOCUS_LOSS) {
                                if (change == android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT
                                        && localPlayer != null && localPlayer.isPlaying()) {
                                    pausedByFocusLoss = true;
                                }
                                if (change == android.media.AudioManager.AUDIOFOCUS_LOSS) pausedByFocusLoss = false;
                                if (localPlayer != null && localPlayer.isPlaying()) localPlayer.pause();
                            } else if (change == android.media.AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK) {
                                if (localPlayer != null) { localPlayer.setVolume(0.2f, 0.2f); duckedByFocus = true; }
                            } else if (change == android.media.AudioManager.AUDIOFOCUS_GAIN) {
                                if (localPlayer != null && duckedByFocus) { localPlayer.setVolume(1.0f, 1.0f); duckedByFocus = false; }
                                if (pausedByFocusLoss && localPrepared && localPlayer != null && !localPlayer.isPlaying()) {
                                    localPlayer.start();
                                }
                                pausedByFocusLoss = false;
                            }
                        } catch (Exception ignored) {}
                    }
                };
            }
            if (audioManager != null) {
                if (Build.VERSION.SDK_INT >= 26) {
                    if (focusRequest != null) { try { audioManager.abandonAudioFocusRequest(focusRequest); } catch (Exception ignored) {} focusRequest = null; }
                    focusRequest = new android.media.AudioFocusRequest.Builder(android.media.AudioManager.AUDIOFOCUS_GAIN)
                            .setAudioAttributes(new android.media.AudioAttributes.Builder()
                                    .setUsage(android.media.AudioAttributes.USAGE_MEDIA)
                                    .setContentType(android.media.AudioAttributes.CONTENT_TYPE_MUSIC)
                                    .build())
                            .setOnAudioFocusChangeListener(focusListener)
                            .build();
                    audioManager.requestAudioFocus(focusRequest);
                } else {
                    audioManager.requestAudioFocus(focusListener, android.media.AudioManager.STREAM_MUSIC, android.media.AudioManager.AUDIOFOCUS_GAIN);
                }
            }
        } catch (Exception ignored) {
        }
    }

    /** Comandos de la notificación/sesión multimedia -> handler JS window.__mediaCommand. */
    void execMediaCommand(String cmd) {
        if (webView != null) {
            final String c = cmd;
            runOnUiThread(new Runnable() {
                @Override public void run() {
                    if (webView != null) webView.evaluateJavascript("window.__mediaCommand && window.__mediaCommand(" + JSONObject.quote(c) + ")", null);
                }
            });
        }
    }

    /** Recibe phoneboxhub://callback?code=... (login en WebView o en navegador) y se lo pasa al JS. */
    private void handleOAuthUri(Uri uri) {
        try { String gh = uri.getHost(); if (gh != null && !"callback".equals(gh)) return; } catch (Exception ignored) {}
        String code = uri.getQueryParameter("code");
        String state = uri.getQueryParameter("state");
        String error = uri.getQueryParameter("error");
        String current = webView == null ? null : webView.getUrl();
        if (error != null && !error.isEmpty()) {
            if (current != null && current.contains("accounts.spotify.com")) webView.loadUrl(ASSET_URL + "?error=" + Uri.encode(error));
            return;
        }
        if (code == null || code.isEmpty()) {
            if (current != null && current.contains("accounts.spotify.com")) webView.loadUrl(ASSET_URL);
            return;
        }
        // Persistir primero: si el proceso muere, bootSpotify() lo recoge con consumeCode()
        SharedPreferences.Editor ed = prefs.edit().putString("oauth_code", code);
        if (state != null && !state.isEmpty()) ed.putString("oauth_state", state);
        ed.commit();
        // Si el JS de la app está vivo (p. ej. el login abrió el navegador), entregarlo ya (con state)
        if (webView != null) {
            webView.evaluateJavascript(
                    "window.__spotifyCode && window.__spotifyCode(" + JSONObject.quote(code) + "," + JSONObject.quote(state == null ? "" : state) + ")", null);
        }
        // Si estábamos en la página de login de Spotify, volver a la app (bootSpotify recoge el código).
        // El código viaja también en la URL (?code=&state=) para que el arranque no dependa de que
        // el puente nativo esté disponible en el primer instante de la página.
        if (webView != null && (current == null || current.contains("accounts.spotify.com"))) {
            webView.loadUrl(ASSET_URL + "?code=" + Uri.encode(code) + (state != null && !state.isEmpty() ? "&state=" + Uri.encode(state) : ""));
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
        if (event.getAction() == KeyEvent.ACTION_DOWN && event.getRepeatCount() == 0) {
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
        // Sin webView.onPause(): pausaría timers y el stack de medios con la app en segundo plano.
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
        try {
            if (audioManager != null) {
                if (Build.VERSION.SDK_INT >= 26 && focusRequest != null) audioManager.abandonAudioFocusRequest(focusRequest);
                else if (focusListener != null) audioManager.abandonAudioFocus(focusListener);
            }
        } catch (Exception ignored) {}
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
