package com.libai4hao.fpsoverlay;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

/**
 * 入口分发：launcher 图标与静默拉起先到这里，处理完立刻 finish()。
 *
 * **这里不再接受位置/关闭命令**（1.7.11 改）。它是 exported 的 launcher 入口，任何应用都能
 * 显式启动它，所以不能兼作命令通道：第三方应用传一个 `pos=off` 就能关掉浮层、改掉位置。
 * 命令统一走 {@link WakeReceiver}——manifest 上挂了 `android.permission.DUMP`
 * （signature|privileged，只有 shell/root 持有），普通应用发不进来：
 *
 *   adb shell am broadcast -n &lt;pkg&gt;/.WakeReceiver -a com.libai4hao.fpsoverlay.WAKE --es pos off
 *
 * 保留这个透明 Activity 的两条理由：
 *  - 静默入口：`--ez silent true` 只拉服务、不显示界面；透明主题 + 立即 finish 不会闪屏。
 *    看护脚本在"进程不存在"时只能用它——Activity 到前台，Android 12+ 的后台启动限制才豁免；
 *  - 界面入口：普通打开时转给 {@link HistoryActivity}，历史页是真正的界面（正常主题、
 *    出现在最近任务里）。
 */
public class MainActivity extends Activity {

    private static final String TAG = "FpsOverlay";

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent it = getIntent();
        if (it != null && it.getStringExtra("pos") != null) {
            // 老脚本 / 老文档还在 am start 发命令：忽略并记一条，位置不会被改。
            // 不弹 Toast：这条路径本来就不该有界面，用户看到的应该是"什么都没发生"。
            Log.w(TAG, "忽略 MainActivity 上的 pos 命令（请改用 WakeReceiver 广播）");
        }
        if (it != null && it.getBooleanExtra("silent", false)) {
            startForegroundService(new Intent(this, OverlayService.class));
            finish();
            return;
        }
        startActivity(new Intent(this, HistoryActivity.class));
        finish();
    }
}
