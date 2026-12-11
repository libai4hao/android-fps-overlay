package com.libai4hao.fpsoverlay;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

import java.io.File;

/**
 * 入口分发：launcher 图标、脚本命令、静默拉起都先到这里，处理完立刻 finish()。
 *
 * 保留这个透明 Activity 的理由：
 *  - 命令入口：`am start -n pkg/.MainActivity --es pos off`（看护脚本靠它关浮层），
 *    Service 是 exported=false，adb shell 发不进去；
 *  - 静默入口：`--ez silent true` 只拉服务、不显示界面；透明主题 + 立即 finish 不会闪屏；
 *  - 界面入口：普通打开时转给 {@link HistoryActivity}，历史页是真正的界面（正常主题、
 *    出现在最近任务里）。
 */
public class MainActivity extends Activity {

    private static final String TAG = "FpsOverlay";

    @Override
    protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent it = getIntent();
        String cmd = it == null ? null : it.getStringExtra("pos");
        if (cmd != null) {
            boolean saved = writePos(cmd);
            startForegroundService(new Intent(this, OverlayService.class).putExtra("pos", cmd));
            if (!saved) Log.w(TAG, "命令模式下 pos.txt 没写成功：" + cmd + "（本轮仍按命令执行）");
            finish();
            return;
        }
        if (it != null && it.getBooleanExtra("silent", false)) {
            startForegroundService(new Intent(this, OverlayService.class));
            finish();
            return;
        }
        startActivity(new Intent(this, HistoryActivity.class));
        finish();
    }

    /**
     * 写 pos.txt，返回是否真的落盘成功。
     * 落盘本身（临时文件 + fsync + 改名 + 覆盖失败重试）在 {@link PosFile}，三条失败路径都在
     * tests/java 里跑过。
     */
    private boolean writePos(String pos) {
        File d = OverlayService.dataDir(this);
        PosFile.Result r = PosFile.save(d, pos);
        if (r == PosFile.Result.DIR_UNUSABLE) {
            Log.w(TAG, "pos.txt 目录不可用：" + d);
            return false;
        }
        if (r == PosFile.Result.RENAME_FAILED) {
            Log.w(TAG, "pos.txt 改名失败，目录：" + d);
            return false;
        }
        if (r == PosFile.Result.WRITE_FAILED) {
            Log.w(TAG, "写 pos.txt 失败，目录：" + d);
            return false;
        }
        return true;
    }
}
