package com.libai4hao.fpsoverlay;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.util.Log;

/**
 * 开机 / 应用更新后自动拉起浮层服务。
 * 注意：采集脚本是 shell 进程，无法开机自启，所以重启后还需要在电脑上跑一次 start-mobile。
 *
 * Receiver 在 Manifest 里是 exported 的（部分 ROM 的开机广播只投递给导出组件），
 * 所以这里按 Action 白名单过滤，不给其它应用留一个"随便就能拉起服务"的入口。
 */
public class BootReceiver extends BroadcastReceiver {
    private static final String TAG = "FpsOverlay";
    private static final String ACTION_QUICKBOOT = "android.intent.action.QUICKBOOT_POWERON";
    private static final String ACTION_QUICKBOOT_HTC = "com.htc.intent.action.QUICKBOOT_POWERON";

    @Override
    public void onReceive(Context c, Intent i) {
        String action = i == null ? null : i.getAction();
        if (!isWanted(action)) {
            Log.i(TAG, "忽略广播 " + action);
            return;
        }
        try {
            c.startForegroundService(new Intent(c, OverlayService.class));
            Log.i(TAG, "拉起浮层服务：" + action);
        } catch (Throwable t) {
            // 以前这里静默吞掉，开机没浮层时无从查起
            Log.w(TAG, "拉起浮层服务失败：" + action, t);
        }
    }

    private static boolean isWanted(String action) {
        return Intent.ACTION_BOOT_COMPLETED.equals(action)
                || Intent.ACTION_MY_PACKAGE_REPLACED.equals(action)
                || ACTION_QUICKBOOT.equals(action)
                || ACTION_QUICKBOOT_HTC.equals(action);
    }
}
