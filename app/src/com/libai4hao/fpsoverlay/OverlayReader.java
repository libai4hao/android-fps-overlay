package com.libai4hao.fpsoverlay;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;

/**
 * 浮层读数来源（1.8.5 从 OverlayService 拆出的 Reader）：
 * 读两份 fps.txt + pos.txt + mode.txt，判新鲜度并产出 {@link OverlaySample}。
 * 只依赖 java.io，不 import android.*，可以在普通 JVM 上按
 * tests/contracts/reading_selection.tsv 跑跨端契约测试。
 *
 * 选择规则与 scripts/fpsd_guard.sh 的 reading_active() 必须一致，见 docs/contracts/runtime-protocol.md。
 */
final class OverlayReader {

    private final File dir;
    private final File tmpFps;
    private final File extFps;
    private final File posFile;
    private final File modeFile;
    private final long staleMs;

    OverlayReader(File dir, File tmpFps, long staleMs) {
        this.dir = dir;
        this.tmpFps = tmpFps;
        this.staleMs = staleMs;
        // 1.8.9：文件名固定的三份读数文件在构造时建好 File 对象，读线程每秒 sample 时不再重复 new。
        this.extFps = new File(dir, "fps.txt");
        this.posFile = new File(dir, "pos.txt");
        this.modeFile = new File(dir, "mode.txt");
    }

    /** 读文件首行；读不到或空白返回 null。 */
    static String readFirstLine(File f) {
        if (f == null || !f.exists()) return null;
        BufferedReader r = null;
        try {
            r = new BufferedReader(new FileReader(f));
            String s = r.readLine();
            if (s != null && s.trim().length() > 0) return s.trim();
        } catch (Throwable ignored) {
        } finally {
            try { if (r != null) r.close(); } catch (Throwable ignored) { }
        }
        return null;
    }

    String read(String name, String def) {
        String s = readFirstLine(new File(dir, name));
        return s != null ? s : def;
    }

    /**
     * 读线程里跑：不碰 UI，也不打日志（由 Service 按样本变化打日志）。
     * 1.8.9：候选顺序不再每次 new File[] + Comparator + Arrays.sort（读线程每秒一次，无谓的对象分配），
     * 直接比较两份 mtime 决定先试谁；平局仍 /data/local/tmp 在前（与 guard `-ge` 一致，
     * 契约用例 tie_tmp_dash_ext_active）。
     */
    OverlaySample sample(long mono, long wall) {
        String pos = readFirstLine(posFile);
        String mode = Reading.displayMode(readFirstLine(modeFile));
        // 按更新时间从新到旧试。镜像写 /data/local/tmp 失败时，那份会停在旧内容上，
        // 只判"存在且可读"会一直读到过期读数、把浮层藏掉，而更新鲜的那份就在旁边。
        long tmpMod = tmpFps.lastModified();
        long extMod = extFps.lastModified();
        File first;
        File second;
        long firstMod;
        long secondMod;
        if (tmpMod >= extMod) {
            first = tmpFps; second = extFps; firstMod = tmpMod; secondMod = extMod;
        } else {
            first = extFps; second = tmpFps; firstMod = extMod; secondMod = tmpMod;
        }

        long newestAge = wall - firstMod;
        if (newestAge > staleMs) {
            return new OverlaySample(mono, pos, -1, 0, null, null, null, null, mode, null, newestAge, 0,
                    "读数过期（最新 " + first.getPath() + " 已 " + newestAge + "ms 未更新）");
        }

        for (int i = 0; i < 2; i++) {
            File f = i == 0 ? first : second;
            long mod = i == 0 ? firstMod : secondMod;
            long age = wall - mod;
            if (age > staleMs) break;              // 后面的只会更旧，不用再看
            String line = readFirstLine(f);
            if (line == null) continue;             // 读不到（权限 / 空文件），试下一份
            String[] p = line.trim().split("\\s+");
            int tokState = Reading.readingTokenState(line);
            // "--" 表示游戏不在前台：这份是新鲜的，按它隐藏，不要拿另一份的旧数字顶上
            if (tokState == Reading.TOKEN_IDLE) {
                return new OverlaySample(mono, pos, -1, 0, null, null, null, null, mode, f.getPath(), age, 0,
                        "读数为 --（" + f.getPath() + "）");
            }
            if (tokState == Reading.TOKEN_INVALID) continue;   // 非法行：跳过试下一份
            int fps = Reading.parseFpsToken(p[0]);
            if (fps < 0) continue;
            int hz = 0;
            if (p.length >= 2) {
                try { hz = (int) Float.parseFloat(p[1]); } catch (Throwable ignored) { }
            }
            return new OverlaySample(mono, pos, fps, hz, Reading.frameTime(p),
                    Reading.jankPercent(p), Reading.tempC(p), Reading.tempSource(p), mode, f.getPath(), age, mod, null);
        }
        return new OverlaySample(mono, pos, -1, 0, null, null, null, null, mode, null, 0, 0, "两份读数都不可用");
    }
}