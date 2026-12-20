package com.libai4hao.fpsoverlay;

import android.content.Context;
import android.content.pm.PackageManager;
import android.os.ParcelFileDescriptor;
import android.util.Log;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;

import moe.shizuku.server.IRemoteProcess;
import moe.shizuku.server.IShizukuService;
import rikka.shizuku.Shizuku;

/**
 * 用 Shizuku 在手机本地把采集脚本拉起来，替代「电脑端 adb push + setsid」那一步。
 *
 * 为什么不是把脚本放进 App 私有目录：
 * Shizuku 的进程跑在 shell（uid 2000）下，而 App 私有目录是 0700 + app uid，
 * shell 连穿越都不行（真机 `ls -ld /data/user/0/<pkg>` 直接 Permission denied），
 * SELinux 的 app_data_file 也不对 shell 域开放。
 *
 * 脚本怎么进 /data/local/tmp（1.8.2 起）：不落地 external files。1.8.0–1.8.1 先把 assets
 * 释放到 external files/scripts/、再由 shell 身份 cp 过去——targetSdk 26、minSdk 26 的
 * 设备在 Android 10 及以下，任何持有存储权限的应用都能写别的应用的 Android/data/<pkg>/，
 * 在"释放"与"cp"之间换掉脚本就能借本 App 的 Shizuku 授权以 shell 身份执行代码。
 * 现在每个脚本由 App 直接经 IShizukuService#newProcess 的 stdin 管道送进 shell：
 * `cat > /data/local/tmp/<name>.new && chmod … && mv -f … <name>`，字节从 assets 到
 * 目标文件不经过任何其他应用可写的目录；先写 .new 再改名，目标路径不会出现写了一半的脚本。
 * 目标目录仍是 /data/local/tmp——那是脚本里写死的路径，也是 fpsd_guard.sh 里 DAEMON_RE
 * 锚定的位置，写过去之后脚本一个字节都不用改，单实例自检与心跳判活全部照旧。
 *
 * 为什么不用 Shizuku.newProcess：
 * 13.1.5 的 rikka.shizuku.Shizuku 已经没有这个方法了（javap 全量方法表里没有），
 * 能用的是 IShizukuService#newProcess(String[], String[], String)，走 aidl 包里的接口。
 *
 * 为什么不用 Shizuku 用户服务（bindUserService）：
 * 那要多声明一个以 shell 身份常驻的 Service、还要跨进程回传结果；这里只需要"跑一条命令"，
 * 用现成的 newProcess 更小。失败与结果都靠 /data/local/tmp/fpsd.beat 回读，不靠退出码——
 * `sh -c "... &"` 永远返回 0，退出码证明不了守护进程真的起来了。
 */
final class ShizukuBridge {

    private static final String TAG = "FpsOverlay";

    /** 与 Manifest 里 <queries> 的包名一致 */
    static final String SHIZUKU_PKG = "moe.shizuku.privileged.api";
    /** 请求授权的 requestCode，结果回调里要判它 */
    static final int REQ_CODE = 1001;

    /** 设备端脚本目录与心跳文件，和 scripts/fpsd.sh、fpsd_guard.sh 里写死的一致 */
    static final String TMP_DIR = "/data/local/tmp";
    static final String BEAT = "/data/local/tmp/fpsd.beat";

    /**
     * 随包的脚本清单（assets 根下平铺，见 tools/build-apk.ps1 里那段说明）。
     * 顺序无所谓，复制到 /data/local/tmp 之后按文件名使用。
     */
    static final String[] SCRIPTS = {
            "fpsd.sh", "fpsd_guard.sh",
            "timestats.awk", "select_layer.awk", "fps_delta.awk", "top_activity.awk", "frame_pct.awk",
            "jank_delta.awk"
    };

    private ShizukuBridge() { }

    enum State {
        /** 手机没装 Shizuku */
        NO_APP,
        /** 装了但服务没在跑（重启后没重新启动、被系统杀掉） */
        NOT_RUNNING,
        /** 服务在跑，但没给本应用授权 */
        NO_PERMISSION,
        /** 可以执行 shell */
        READY
    }

    static State state(Context ctx) {
        if (!installed(ctx)) return State.NO_APP;
        try {
            if (!Shizuku.pingBinder()) return State.NOT_RUNNING;
            if (Shizuku.isPreV11()) return State.NO_PERMISSION;
            if (Shizuku.checkSelfPermission() != PackageManager.PERMISSION_GRANTED) {
                return State.NO_PERMISSION;
            }
            return State.READY;
        } catch (Throwable t) {
            // provider 没初始化 / binder 刚死：都按"服务没在跑"处理，让用户去开 Shizuku
            Log.w(TAG, "shizuku state 读取失败: " + t);
            return State.NOT_RUNNING;
        }
    }

    static String stateText(State s) {
        switch (s) {
            case NO_APP: return "未安装";
            case NOT_RUNNING: return "未运行";
            case NO_PERMISSION: return "未授权";
            default: return "已就绪";
        }
    }

    static boolean installed(Context ctx) {
        try {
            ctx.getPackageManager().getPackageInfo(SHIZUKU_PKG, 0);
            return true;
        } catch (Throwable t) {
            return false;
        }
    }

    /** 弹 Shizuku 的授权框（必须在有界面的 Activity 里调） */
    static void requestPermission() {
        try {
            Shizuku.requestPermission(REQ_CODE);
        } catch (Throwable t) {
            Log.w(TAG, "requestPermission 失败: " + t);
        }
    }

    /** 单个脚本经 stdin 写入的等待上限：脚本最大 ~48KB，正常几十毫秒，给足余量 */
    private static final long SCRIPT_WRITE_TIMEOUT_MS = 5000;

    /**
     * 启动结果。以前只返回一句话，设置页无从判断成败，于是在"采集根本没起来"的时候
     * 也把浮层拉起来了——用户看到角落里有数字（其实是上一次的残留），以为成功了。
     * 现在把 ok 显式带出来：失败就不拉浮层。
     */
    static final class StartResult {
        final boolean ok;
        final String msg;

        StartResult(boolean ok, String msg) {
            this.ok = ok;
            this.msg = msg;
        }
    }

    /**
     * 经 stdin 把脚本送到 /data/local/tmp → 起守护。必须在后台线程调用。
     * 返回一句给人看的结果（成功也说一句，设置页直接显示）+ 成败标记。
     */
    static StartResult start(Context ctx) {
        if (state(ctx) != State.READY) return new StartResult(false, "Shizuku " + stateText(state(ctx)) + "，未执行");
        // 先把 assets 全部读进内存：任何一个包内资源缺失都在动 /data/local/tmp 之前报出来
        java.util.List<String> names = new java.util.ArrayList<String>();
        java.util.List<byte[]> blobs = new java.util.ArrayList<byte[]>();
        for (String name : SCRIPTS) {
            try {
                blobs.add(readAsset(ctx, name));
                names.add(name);
            } catch (Throwable t) {
                return new StartResult(false, "读取脚本失败：" + name + "（" + t.getMessage() + "）");
            }
        }
        // 用户是主动点「启动采集」：先把 collect.txt 置回 on，否则新 guard 看到 off
        // 会在第一轮就自己退出，界面上"启动成功"但采集没起来。
        PosFile.save(OverlayService.dataDir(ctx), "collect.txt", "on");
        // 逐个经 stdin 写入：sh 可执行、awk 只被 -f 读但 644 更接近 pc 端 push 的结果
        for (int i = 0; i < names.size(); i++) {
            String name = names.get(i);
            String mode = name.endsWith(".sh") ? "755" : "644";
            int code = writeScript(name, blobs.get(i), mode);
            if (code != 0) {
                return new StartResult(false, "写入脚本失败：" + name + "（退出码 " + code + "）");
            }
        }

        StringBuilder sb = new StringBuilder();
        // 先收掉可能残留的旧 guard 和旧采集进程：只杀 guard 的话，旧 fpsd 还在跑，
        // 新 guard 见"采集进程在"就不重启，界面上心跳照跳、看着像"已启动"，
        // 实际跑的还是上一代脚本（包名/算法全是旧的）。1.7.9 修。
        // 必须锚定整行：`sh -c "<这一整条命令>"` 的 argv 里就带着脚本名这个串，
        // 用宽匹配会把执行这条命令的自己一起杀掉（退出码 -15，guard 根本起不来）。
        sb.append("pkill -f '^sh /data/local/tmp/fpsd_guard\\.sh$' 2>/dev/null; ");
        sb.append("pkill -f '^sh /data/local/tmp/fpsd\\.sh$' 2>/dev/null; ");
        // 等旧采集进程真的退出（trap 要等当前 sleep / dumpsys 返回才执行）：否则新守护
        // 首轮看到它还在就不拉起，20 秒后才补上，这里的 6 秒心跳检查必然报失败。最多等 3 秒（15 × 0.2 秒）+ 1 秒确认，给 6 秒心跳窗口与 8 秒命令超时都留出余量。
        sb.append("n=0; while pgrep -f '^sh /data/local/tmp/fpsd\\.sh$' >/dev/null && [ $n -lt 15 ]; ");
        sb.append("do sleep 0.2; n=$((n+1)); done; ");
        // 等不到就 -9 兜底：trap 还没跑到时 TERM 只是排队，卡在 timeout 5 的 dumpsys 里能拖好几秒
        sb.append("pkill -9 -f '^sh /data/local/tmp/fpsd\\.sh$' 2>/dev/null; ");
        // -9 之后内核回收几乎立即，但 guard 首轮 list_daemons 与 pgrep 之间没有同步点，
        // 进程尚在僵死/慢回收的那一瞬起 guard 仍会数到 pid、跳过 start_daemon。再等一轮确认消失。
        sb.append("m=0; while pgrep -f '^sh /data/local/tmp/fpsd\\.sh$' >/dev/null && [ $m -lt 5 ]; ");
        sb.append("do sleep 0.2; m=$((m+1)); done; ");
        sb.append("setsid sh /data/local/tmp/fpsd_guard.sh >/dev/null 2>&1 & ");
        sb.append("exit 0");

        long beforeAge = beatAgeMs();
        long beforeMod = beatModified();
        int code = runShell(sb.toString(), 8000);
        if (code != 0) return new StartResult(false, "执行失败（退出码 " + code + "）");
        // 退出码只代表脚本写入（cat/chmod/mv）成功；守护真的起来要看心跳"前进"。
        // 只看 age <= 3s 分不清两件事：旧 guard 还在跑时心跳本来就新鲜，
        // 会把本次启动失败（setsid 没起来）报成成功。
        if (waitBeatAdvance(beforeMod, 6000)) {
            return new StartResult(true, "已启动，脚本就绪（心跳前 " + (beforeAge < 0 ? "无" : beforeAge + "ms") + "）");
        }
        return new StartResult(false, "命令已执行，但 6 秒内心跳没有前进（检查 Shizuku 是否被系统限制）");
    }

    /** 采集心跳距今毫秒数；文件不存在返回 -1 */
    static long beatAgeMs() {
        File f = new File(BEAT);
        if (!f.isFile()) return -1;
        return System.currentTimeMillis() - f.lastModified();
    }

    /** 心跳文件的修改时刻；文件不存在返回 0 */
    static long beatModified() {
        File f = new File(BEAT);
        return f.isFile() ? f.lastModified() : 0L;
    }

    /**
     * 等心跳"前进"：修改时刻晚于启动前记下的 since。
     * 启动前没有心跳文件（since = 0）时退化成"出现一份新鲜心跳"——那种情况下
     * 任何一份心跳都只能是这次启动产生的，不会有"上一代还在跳"的歧义。
     */
    static boolean waitBeatAdvance(long since, long timeoutMs) {
        long deadline = System.currentTimeMillis() + timeoutMs;
        while (true) {
            if (beatAdvanced(since)) return true;
            if (System.currentTimeMillis() >= deadline) return false;
            try {
                Thread.sleep(300);
            } catch (InterruptedException e) {
                return false;
            }
        }
    }

    private static boolean beatAdvanced(long since) {
        long mod = beatModified();
        if (mod == 0) return false;
        return since > 0 ? mod > since : beatAgeMs() <= 3000;
    }

    /**
     * 经 stdin 管道把一个脚本写到 /data/local/tmp/<name>，返回退出码（异常统一 -1）。
     *
     * 命令只有 cat / chmod / mv：内容从 binder 的 fd 直接进 cat，先落到 <name>.new，
     * 设好权限（755 或 644）再改名覆盖——chmod 改的是 .new，目标一出现权限就已经就位；
     * 中途失败也只会留下 <name>.new，不会留下半截的 <name>。不经过 external files，
     * 别的应用没有可乘之机（见类注释）。
     */
    private static int writeScript(String name, byte[] data, String mode) {
        String dst = TMP_DIR + "/" + name;
        String tmp = dst + ".new";
        String cmd = "cat > " + tmp + " && chmod " + mode + " " + tmp + " && mv -f " + tmp + " " + dst;
        IRemoteProcess p = null;
        try {
            IShizukuService svc = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (svc == null) return -1;
            p = svc.newProcess(new String[]{"sh", "-c", cmd}, null, null);
            if (p == null) return -1;
            // IShizukuService#newProcess 返回的远端进程，getOutputStream() 给的是 stdin 的
            // ParcelFileDescriptor（不是 OutputStream，1.8.2 编译期确认），包一层文件流写入
            ParcelFileDescriptor pfd = p.getOutputStream();
            if (pfd == null) return -1;
            FileOutputStream os = new FileOutputStream(pfd.getFileDescriptor());
            try {
                os.write(data);
                os.flush();
            } finally {
                try { os.close(); } catch (Throwable ignored) { }
                try { pfd.close(); } catch (Throwable ignored) { }
            }
            if (p.waitForTimeout(SCRIPT_WRITE_TIMEOUT_MS, "ms")) return p.exitValue();
            Log.w(TAG, "shizuku: 写入脚本超时 " + name);
            return -2;
        } catch (Throwable t) {
            Log.w(TAG, "shizuku: 写入脚本失败 " + name + ": " + t);
            return -1;
        } finally {
            try { if (p != null) p.destroy(); } catch (Throwable ignored) { }
        }
    }

    /**
     * 在 Shizuku 的 shell 身份下跑一条命令，返回退出码（异常统一 -1）。
     * 输出不读回：命令本身已经用 exit code 分段，读输出要额外线程，收益不大。
     */
    private static int runShell(String cmd, long timeoutMs) {
        IRemoteProcess p = null;
        try {
            IShizukuService svc = IShizukuService.Stub.asInterface(Shizuku.getBinder());
            if (svc == null) return -1;
            p = svc.newProcess(new String[]{"sh", "-c", cmd}, null, null);
            if (p == null) return -1;
            // 不写 stdin：命令里没有读标准输入的语句，留着不关会让 sh 一直等着
            try {
                if (p.getOutputStream() != null) p.getOutputStream().close();
            } catch (Throwable ignored) { }
            if (p.waitForTimeout(timeoutMs, "ms")) return p.exitValue();
            Log.w(TAG, "shizuku: 命令超时 " + timeoutMs + "ms");
            return -2;
        } catch (Throwable t) {
            Log.w(TAG, "shizuku: 执行失败 " + t);
            return -1;
        } finally {
            try { if (p != null) p.destroy(); } catch (Throwable ignored) { }
        }
    }

    private static byte[] readAsset(Context ctx, String name) throws Exception {
        InputStream is = ctx.getAssets().open(name);
        try {
            ByteArrayOutputStream bos = new ByteArrayOutputStream(32768);
            byte[] buf = new byte[4096];
            int len;
            while ((len = is.read(buf)) > 0) bos.write(buf, 0, len);
            return bos.toByteArray();
        } finally {
            is.close();
        }
    }
}
