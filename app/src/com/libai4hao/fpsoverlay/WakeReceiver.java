package com.libai4hao.fpsoverlay;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Build;
import android.util.Log;

/**
 * 只给 adb shell 用的命令 / 唤醒入口。
 *
 * manifest 上挂了 android:permission="android.permission.DUMP"，这个权限是 signature|privileged，
 * 只有 shell（uid 2000）/ root 这类进程持有，普通应用发不进来。1.7.11 起位置的持久化也落在
 * 这里：`--es pos off` 这种命令由本接收器先写 pos.txt、再送给服务——原因是
 * {@link MainActivity} 是 exported 的 launcher 入口，任何应用都能显式启动，不能兼作命令通道
 * （第三方应用传 pos=off 就能关掉浮层）。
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
        if (pos != null) {
            // 白名单校验（1.8.2 起）：虽然只有 shell/root 发得进这个广播，也不把任意字符串
            // 原样写进 pos.txt——超长串、多行内容会把位置文件写坏，还会被 guard / 设置页 /
            // 历史导出当成合法位置读走。不认识的命令直接忽略（广播本身仍按"唤醒"处理）。
            if (!PosFile.isValidPos(pos)) {
                Log.w("FpsOverlay", "wake: 忽略非法 pos 命令（不在白名单里）");
            } else {
                // 先落盘再送命令：install-apk 恢复位置时 App 刚装完、服务未必起得来
                // （后台 startForegroundService 会被限），但写文件这件事收广播就能做。
                // 与 Service 那边重复写一次没关系：同样的值、原子写、命令本来就很稀疏。
                PosFile.Result r = PosFile.save(OverlayService.dataDir(ctx), pos);
                if (r != PosFile.Result.OK) Log.w("FpsOverlay", "wake: pos.txt 没写成功：" + pos + "（" + r + "）");
                svc.putExtra("pos", pos);
            }
        }
        try {
            if (Build.VERSION.SDK_INT >= 26) {
                ctx.startForegroundService(svc);
            } else {
                ctx.startService(svc);
            }
            Log.i("FpsOverlay", "wake: broadcast received, service started");
        } catch (Throwable t) {
            // Android 12+ 的后台启动限制可能把 FGS 拦掉（ForegroundServiceStartNotAllowed）。
            // 这里不能崩：崩溃会让广播变成"应用已停止"状态，之后连 guard 的广播也收不到。
            // 让 guard 下一轮再试（它每 20 秒一轮，且不会因此清掉 pos.txt）。
            Log.w("FpsOverlay", "wake: startForegroundService refused: " + t);
        }
    }
}
