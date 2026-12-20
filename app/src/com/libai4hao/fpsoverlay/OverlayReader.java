package com.libai4hao.fpsoverlay;

import java.io.BufferedReader;
import java.io.File;
import java.io.FileReader;
import java.util.Arrays;
import java.util.Comparator;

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
    private final long staleMs;

    OverlayReader(File dir, File tmpFps, long staleMs) {
        this.dir = dir;
        this.tmpFps = tmpFps;
        this.staleMs = staleMs;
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
     * 两个候选读数文件：/data/local/tmp 那份权限 0644，绕开部分 ROM 对 external files 的 FUSE 限制；
     * external files 是历史路径，采集脚本先写它再镜像过去。
     * 顺序即平局优先级：mtime 相同时 /data/local/tmp 在前（与 guard `-ge` 一致）。
     */
    private File[] fpsCandidates() {
        return new File[] { tmpFps, new File(dir, "fps.txt") };
    }

    /** 读线程里跑：不碰 UI，也不打日志（由 Service 按样本变化打日志） */
    OverlaySample sample(long mono, long wall) {
        String pos = readFirstLine(new File(dir, "pos.txt"));
        String mode = Reading.displayMode(readFirstLine(new File(dir, "mode.txt")));
        File[] cands = fpsCandidates();
        // 按更新时间从新到旧试。镜像写 /data/local/tmp 失败时，那份会停在旧内容上，
        // 只判"存在且可读"会一直读到过期读数、把浮层藏掉，而更新鲜的那份就在旁边。
        // Arrays.sort 是稳定排序：平局保持 [tmp, external] 顺序（契约用例 tie_tmp_dash_ext_active）。
        Arrays.sort(cands, new Comparator<File>() {
            @Override
            public int compare(File a, File b) {
                return Long.compare(b.lastModified(), a.lastModified());
            }
        });

        long newestAge = wall - cands[0].lastModified();
        if (newestAge > staleMs) {
            return new OverlaySample(mono, pos, -1, 0, null, null, null, null, mode, null, newestAge, 0,
                    "读数过期（最新 " + cands[0].getPath() + " 已 " + newestAge + "ms 未更新）");
        }

        for (File f : cands) {
            long mod = f.lastModified();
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