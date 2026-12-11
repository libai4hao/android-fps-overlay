package com.libai4hao.fpsoverlay;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Build;

/**
 * 只给 adb shell 用的唤醒入口。
 *
 * manifest 上挂了 android:permission="android.permission.DUMP"，这个权限是 signature|privileged，
 * 只有 shell（uid 2000）/ root 这类进程持有，普通应用发不进来。
 *
 * 为什么不再用 am start 拉起 MainActivity：
 * 从 shell 启动 Activity 会把它推到前台、抢走游戏的焦点——屏幕上闪一下选择器，部分 ROM 还会让
 * 游戏短暂掉帧。而守护脚本每 20 秒就可能触发一次，对局中代价很直接。
 * 广播只拉起前台服务，浮层窗口靠 SYSTEM_ALERT_WINDOW 直接浮在游戏上面，焦点不动。
 */
public class WakeReceiver extends BroadcastReceiver {

    /** 与 scripts/fpsd_guard.sh 里的 ACTION 必须一致 */
    public static final String ACTION_WAKE = "com.libai4hao.fpsoverlay.WAKE";

    @Override
    public void onReceive(Context ctx, Intent intent) {
        if (intent == null || !ACTION_WAKE.equals(intent.getAction())) return;
        Intent svc = new Intent(ctx, OverlayService.class);
        // 带上 pos 就是一条命令（off / top_left …），不带就只是唤醒。
        // 走这个入口不需要界，但进程被 ROM 冻结时广播本身可能收不到，脚本侧要留 am start 的退路。
        String pos = intent.getStringExtra("pos");
        if (pos != null) svc.putExtra("pos", pos);
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                ctx.startForegroundService(svc);
            } else {
                ctx.startService(svc);
            }
            android.util.Log.i("FPSOverlay", "wake: broadcast received, service started");
        } catch (Throwable t) {
            // Android 12+ 的后台启动限制可能把 FGS 拦掉（ForegroundServiceStartNotAllowed）。
            // 这里不能崩：崩溃会让广播变成"应用已停止"状态，之后连 guard 的广播也收不到。
            // 让 guard 下一轮再试（它每 20 秒一轮，且不会因此清掉 pos.txt）。
            android.util.Log.w("FPSOverlay", "wake: startForegroundService refused: " + t);
        }
    }
}
