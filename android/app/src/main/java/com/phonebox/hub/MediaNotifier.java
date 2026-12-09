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
    static volatile Notification latestNotification;

    private final MainActivity activity;
    private final NotificationManager nm;
    private final MediaSession session;
    private final BroadcastReceiver receiver;
    private String lastCoverUrl = "";
    private volatile String coverFetchUrl = null;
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
                    boolean claim;
                    synchronized (MediaNotifier.this) { claim = !coverUrl.equals(coverFetchUrl); if (claim) coverFetchUrl = coverUrl; }
                    if (claim) {
                        bmp = loadCover(coverUrl);
                        synchronized (MediaNotifier.this) {
                            coverFetchUrl = null;
                            if (mySeq == seq && bmp != null) { lastCoverUrl = coverUrl; lastCover = bmp; }
                        }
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
            Notification built = nb.build();
            latestNotification = built;
            if (nm != null) nm.notify(NOTIF_ID, built);
            try {
                Intent si = new Intent(activity, MusService.class);
                if (Build.VERSION.SDK_INT >= 26) activity.startForegroundService(si);
                else activity.startService(si);
            } catch (Exception ignored) {
            }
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
                if (!new File(activity.musDir().getCanonicalPath()).equals(f.getCanonicalFile().getParentFile())) return null;
                in = new FileInputStream(f);
            } else {
                return null;
            }
            java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            long totalRead = 0;
            while ((n = in.read(buf)) > 0) {
                totalRead += n;
                if (totalRead > 2 * 1024 * 1024) { in.close(); return null; }
                bos.write(buf, 0, n);
            }
            in.close();
            byte[] bytes = bos.toByteArray();
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(bytes, 0, bytes.length, bounds);
            int sample = 1;
            if (bounds.outWidth > 512 || bounds.outHeight > 512) {
                int m = Math.max(bounds.outWidth, bounds.outHeight);
                while (m / sample > 512) sample *= 2;
            }
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            return BitmapFactory.decodeByteArray(bytes, 0, bytes.length, opts);
        } catch (Exception e) {
            return null;
        }
    }

    synchronized void clear() {
        seq++;
        try { if (nm != null) nm.cancel(NOTIF_ID); } catch (Exception ignored) {}
        try { activity.stopService(new Intent(activity, MusService.class)); } catch (Exception ignored) {}
        latestNotification = null;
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
        try { activity.stopService(new Intent(activity, MusService.class)); } catch (Exception ignored) {}
        latestNotification = null;
    }
}
