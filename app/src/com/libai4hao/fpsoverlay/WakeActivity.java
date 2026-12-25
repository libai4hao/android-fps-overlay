package com.libai4hao.fpsoverlay;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;

/**
 * 只给 adb shell/root 用的透明解冻入口（Manifest 挂 android.permission.DUMP）。
 * 冻结态下 start-foreground-service / broadcast 都可能被 ROM 丢弃，只能用 am start 把进程拉回来；
 * 这里不解析任何 Intent 参数、不开界面，拉起 OverlayService 后立刻 finish。
 * 命令通道仍是 WakeReceiver，MainActivity 保持纯 launcher 入口。
 */
public final class WakeActivity extends Activity {
    @Override protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        startForegroundService(new Intent(this, OverlayService.class));
        finish();
    }
}
