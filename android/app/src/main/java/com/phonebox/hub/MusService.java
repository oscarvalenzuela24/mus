package com.phonebox.hub;

import android.app.Notification;
import android.app.Service;
import android.content.Intent;
import android.os.Build;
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
        // Servicio en primer plano (tipo mediaPlayback): el proceso sobrevive
        // con la pantalla apagada/en segundo plano mientras suena algo.
        try {
            Notification n = MediaNotifier.latestNotification;
            if (n == null) {
                Notification.Builder nb = Build.VERSION.SDK_INT >= 26
                        ? new Notification.Builder(this, "mus_playback")
                        : new Notification.Builder(this);
                n = nb.setContentTitle("mus")
                        .setSmallIcon(R.drawable.ic_stat_mus)
                        .setOngoing(true)
                        .build();
            }
            if (Build.VERSION.SDK_INT >= 29) {
                startForeground(1001, n, android.content.pm.ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK);
            } else {
                startForeground(1001, n);
            }
        } catch (Exception ignored) {
        }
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
