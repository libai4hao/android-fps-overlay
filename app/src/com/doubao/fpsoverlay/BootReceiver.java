package com.doubao.fpsoverlay;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;

/**
 * 开机 / 应用更新后自动拉起浮层服务。
 * 注意：采集脚本是 shell 进程，无法开机自启，所以重启后还需要在电脑上跑一次 start-mobile。
 */
public class BootReceiver extends BroadcastReceiver {
    @Override
    public void onReceive(Context c, Intent i) {
        try {
            c.startForegroundService(new Intent(c, OverlayService.class));
        } catch (Throwable ignored) { }
    }
}
