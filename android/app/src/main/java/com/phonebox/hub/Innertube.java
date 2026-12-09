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

    private static final String API_KEY = "AIzaSyAO_FJ2SlqU8QSTEHLGCilw_Y9_11qcW8s";
    private static final String WEB_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36";
    private static final Pattern VISITOR_RE = Pattern.compile("Cg[A-Za-z0-9_%-]{40,}");

    private static volatile String visitorData;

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
        String vd = findVisitorData(root, 0);
        if (vd == null) throw new Exception("visitorData no encontrado en sw.js_data");
        visitorData = vd;
        return vd;
    }

    private static String findVisitorData(Object el, int depth) {
        if (depth > 64) return null;
        if (el instanceof JSONArray) {
            JSONArray a = (JSONArray) el;
            for (int i = 0; i < a.length(); i++) {
                String r = findVisitorData(a.opt(i), depth + 1);
                if (r != null) return r;
            }
        } else if (el instanceof JSONObject) {
            JSONObject o = (JSONObject) el;
            java.util.Iterator<String> it = o.keys();
            while (it.hasNext()) {
                String r = findVisitorData(o.opt(it.next()), depth + 1);
                if (r != null) return r;
            }
        } else if (el instanceof String) {
            String v = (String) el;
            if (VISITOR_RE.matcher(v).matches()) return v;
        }
        return null;
    }

    private static JSONObject buildClient(Cfg c, String vd) throws Exception {
        JSONObject client = new JSONObject();
        client.put("clientName", c.name);
        client.put("clientVersion", c.version);
        for (Map.Entry<String, String> e : c.fields.entrySet()) client.put(e.getKey(), e.getValue());
        client.put("hl", "en");
        client.put("gl", "US");
        if (vd != null) client.put("visitorData", vd);
        return client;
    }

    private static Map<String, String> playerHeaders(Cfg c, String vd) {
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
        return headers;
    }

    /** Búsqueda Innertube (respaldo si la instancia Piped cae): [{id,title,author,durationSec}] */
    static String search(String query) throws Exception {
        String vd = ensureVisitorData();
        Cfg c = CLIENTS[0];
        JSONObject body = new JSONObject();
        body.put("context", new JSONObject().put("client", buildClient(c, vd)));
        body.put("query", query);
        String resp = httpPost("https://www.youtube.com/youtubei/v1/search?key=" + API_KEY + "&prettyPrint=false",
                body.toString(), playerHeaders(c, vd));
        JSONArray out = new JSONArray();
        collectVideos(new JSONObject(resp), out, 10, 0);
        return out.toString();
    }

    private static void collectVideos(Object el, JSONArray out, int limit, int depth) {
        if (depth > 64) return;
        if (out.length() >= limit || el == null) return;
        if (el instanceof JSONObject) {
            JSONObject o = (JSONObject) el;
            JSONObject vr = o.optJSONObject("videoRenderer");
            if (vr == null) vr = o.optJSONObject("compactVideoRenderer");
            if (vr != null) {
                try {
                    String vid = vr.optString("videoId", "");
                    boolean dup = false;
                    for (int i = 0; i < out.length(); i++) if (vid.equals(out.optJSONObject(i).optString("id"))) { dup = true; break; }
                    if (!vid.isEmpty() && !dup) {
                        JSONObject item = new JSONObject();
                        item.put("id", vid);
                        item.put("title", titleText(vr.optJSONObject("title")));
                        item.put("author", bylineText(vr));
                        item.put("durationSec", parseLengthText(vr.optJSONObject("lengthText")));
                        out.put(item);
                    }
                    return;
                } catch (Exception ignored) {
                }
            }
            java.util.Iterator<String> it = o.keys();
            while (it.hasNext() && out.length() < limit) collectVideos(o.opt(it.next()), out, limit, depth + 1);
        } else if (el instanceof JSONArray) {
            JSONArray a = (JSONArray) el;
            for (int i = 0; i < a.length() && out.length() < limit; i++) collectVideos(a.opt(i), out, limit, depth + 1);
        }
    }

    private static String titleText(JSONObject title) {
        if (title == null) return "";
        String simple = title.optString("simpleText", "");
        if (!simple.isEmpty()) return simple;
        JSONArray runs = title.optJSONArray("runs");
        StringBuilder sb = new StringBuilder();
        if (runs != null) for (int i = 0; i < runs.length(); i++) sb.append(runs.optJSONObject(i).optString("text", ""));
        return sb.toString();
    }

    private static String bylineText(JSONObject vr) {
        JSONObject lb = vr.optJSONObject("longBylineText");
        if (lb != null) {
            JSONArray runs = lb.optJSONArray("runs");
            if (runs != null && runs.length() > 0) return runs.optJSONObject(0).optString("text", "");
        }
        JSONObject ow = vr.optJSONObject("ownerText");
        if (ow != null) {
            JSONArray runs = ow.optJSONArray("runs");
            if (runs != null && runs.length() > 0) return runs.optJSONObject(0).optString("text", "");
        }
        return "";
    }

    private static int parseLengthText(JSONObject lt) {
        if (lt == null) return 0;
        String s = lt.optString("simpleText", "");
        if (s.isEmpty()) {
            // compactVideoRenderer trae la duración como runs: [{"text":"3:10"}]
            JSONArray runs = lt.optJSONArray("runs");
            if (runs != null) {
                StringBuilder sb = new StringBuilder();
                for (int i = 0; i < runs.length(); i++) sb.append(runs.optJSONObject(i).optString("text", ""));
                s = sb.toString();
            }
        }
        try {
            String[] parts = s.split(":");
            int sec = 0;
            for (String p : parts) sec = sec * 60 + Integer.parseInt(p.trim());
            return sec;
        } catch (Exception e) {
            return 0;
        }
    }

    static AudioTrack resolveAudio(String videoId) throws Exception {
        Exception last = null;
        for (int attempt = 0; attempt < 2; attempt++) {
        String vd = ensureVisitorData();
        for (Cfg c : CLIENTS) {
            try {
                JSONObject client = buildClient(c, vd);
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

                Map<String, String> headers = playerHeaders(c, vd);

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
        final long MAX_BYTES = 250L * 1024 * 1024;
        final long deadline = System.currentTimeMillis() + 10 * 60 * 1000L;
        long written = 0;
        long expected = -1;
        boolean done = false;
        boolean ended416 = false, ended200 = false;
        while (!done) {
            // Reintentos del mismo tramo (reanuda desde `written`), streams siempre cerrados.
            Exception lastErr = null;
            boolean rangeEnd = false;
            for (int attempt = 0; attempt < 3 && !rangeEnd; attempt++) {
                HttpURLConnection c = null;
                InputStream in = null;
                OutputStream fos = null;
                try {
                    c = (HttpURLConnection) new URL(t.url).openConnection();
                    c.setInstanceFollowRedirects(true);
                    c.setConnectTimeout(20000);
                    c.setReadTimeout(60000);
                    for (Map.Entry<String, String> e : t.headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
                    c.setRequestProperty("Range", "bytes=" + written + "-" + (written + CHUNK - 1));
                    int code = c.getResponseCode();
                    if (code == 416) { rangeEnd = true; ended416 = true; break; }
                    if (code != 200 && code != 206) throw new Exception("HTTP " + code + " al descargar");
                    boolean restart = (code == 200 && written > 0);
                    if (restart) { written = 0; expected = -1; }
                    String cr = c.getHeaderField("Content-Range");
                    if (cr != null) {
                        int slash = cr.lastIndexOf('/');
                        if (slash >= 0) {
                            try { expected = Long.parseLong(cr.substring(slash + 1).trim()); } catch (Exception ignored) {}
                        }
                    }
                    if (expected < 0 && code == 200) {
                        String cl = c.getHeaderField("Content-Length");
                        if (cl != null) {
                            try { expected = Long.parseLong(cl.trim()); } catch (Exception ignored) {}
                        }
                    }
                    long before = written;
                    in = c.getInputStream();
                    fos = new FileOutputStream(out, written > 0);
                    byte[] buf = new byte[16384];
                    int n;
                    while ((n = in.read(buf)) > 0) {
                        fos.write(buf, 0, n);
                        written += n;
                        if (written > MAX_BYTES) throw new Exception("descarga demasiado grande");
                        if (System.currentTimeMillis() > deadline) throw new Exception("descarga excedio el tiempo");
                    }
                    if (code == 200) { rangeEnd = true; ended200 = true; }
                    else if (written - before < CHUNK) rangeEnd = true;
                    break;
                } catch (Exception e) {
                    lastErr = e;
                    if (attempt < 2) {
                        try { Thread.sleep(600); } catch (Exception ignored) {}
                    }
                } finally {
                    try { if (fos != null) fos.close(); } catch (Exception ignored) {}
                    try { if (in != null) in.close(); } catch (Exception ignored) {}
                    try { if (c != null) c.disconnect(); } catch (Exception ignored) {}
                }
            }
            if (rangeEnd) { done = true; break; }
            if (lastErr != null) throw lastErr;
        }
        if (written == 0) throw new Exception("descarga vacía");
        if (expected > 0 && written != expected) throw new Exception("descarga incompleta (" + written + "/" + expected + " bytes)");
        /* Sin total conocido (sin Content-Range/Content-Length) se acepta el EOF: no hay forma de verificar integridad. */
    }

    private static String httpGet(String url, Map<String, String> headers) throws Exception {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        try {
            c.setConnectTimeout(15000);
            c.setReadTimeout(30000);
            for (Map.Entry<String, String> e : headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
            int code = c.getResponseCode();
            String body = readAll(code >= 200 && code < 300 ? c.getInputStream() : c.getErrorStream());
            if (code < 200 || code >= 300) throw new Exception("HTTP " + code + " en " + url);
            return body;
        } finally {
            c.disconnect();
        }
    }

    private static String httpPost(String url, String json, Map<String, String> headers) throws Exception {
        HttpURLConnection c = (HttpURLConnection) new URL(url).openConnection();
        try {
            c.setRequestMethod("POST");
            c.setDoOutput(true);
            c.setConnectTimeout(15000);
            c.setReadTimeout(30000);
            for (Map.Entry<String, String> e : headers.entrySet()) c.setRequestProperty(e.getKey(), e.getValue());
            OutputStream os = c.getOutputStream();
            os.write(json.getBytes(StandardCharsets.UTF_8));
            os.close();
            int code = c.getResponseCode();
            String body = readAll(code >= 200 && code < 200 + 100 ? c.getInputStream() : c.getErrorStream());
            if (code < 200 || code >= 300) throw new Exception("HTTP " + code + " en player");
            return body;
        } finally {
            c.disconnect();
        }
    }

    private static String readAll(InputStream in) throws Exception {
        if (in == null) return "";
        ByteArrayOutputStream bos = new ByteArrayOutputStream();
        byte[] buf = new byte[8192];
        int n;
        long total = 0;
        try {
            while ((n = in.read(buf)) > 0) {
                total += n;
                if (total > 5 * 1024 * 1024) throw new Exception("respuesta demasiado grande");
                bos.write(buf, 0, n);
            }
            return bos.toString("UTF-8");
        } finally {
            in.close();
        }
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
