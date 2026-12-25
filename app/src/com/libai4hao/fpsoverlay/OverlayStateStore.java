package com.libai4hao.fpsoverlay;

import java.io.File;
import java.io.FileOutputStream;
import java.io.OutputStreamWriter;

/**
 * 浮层服务健康状态文件 overlay.state 的写入（1.8.5 从 OverlayService 拆出的 StateStore）。
 * 纯 java.io，无 android.* 依赖。
 *
 * 一行 key=value：beat=<epoch 秒> attached=<0|1> retry=<n> stopping=<0|1> pos=<name>
 * 写临时文件本身不 fsync（每 10 秒重写一次，丢一拍无所谓）、失败即丢；
 * 替换复用 PosFile.replace：不能"改名失败就删旧文件"，否则会把上一拍健康状态也弄丢。
 */
final class OverlayStateStore {

    private OverlayStateStore() { }

    static String format(long nowMs, boolean attached, int retry, boolean userStopped, String pos) {
        return "beat=" + (nowMs / 1000)
                + " attached=" + (attached ? 1 : 0)
                + " retry=" + retry
                + " stopping=" + (userStopped ? 1 : 0)
                + " pos=" + pos + "\n";
    }

    static PosFile.Result write(File dir, long nowMs, boolean attached, int retry,
                                boolean userStopped, String pos) {
        File tmp = new File(dir, "overlay.state.tmp");
        File dst = new File(dir, "overlay.state");
        OutputStreamWriter w = null;
        try {
            w = new OutputStreamWriter(new FileOutputStream(tmp), "UTF-8");
            w.write(format(nowMs, attached, retry, userStopped, pos));
            w.close();
            w = null;
            return PosFile.replace(tmp, dst, PosFile.REAL_OPS);
        } catch (Throwable t) {
            tmp.delete();
            return PosFile.Result.WRITE_FAILED;
        } finally {
            try { if (w != null) w.close(); } catch (Throwable ignored) { }
        }
    }
}