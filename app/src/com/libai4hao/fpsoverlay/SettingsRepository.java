package com.libai4hao.fpsoverlay;

import java.io.File;
import java.io.RandomAccessFile;
import java.util.ArrayList;
import java.util.List;

/**
 * 设置页的文件读写仓库（1.8.5 从 SettingsActivity 抽出的 SettingsRepository）。
 * 纯 java.io + Reading/PosFile/HistoryNaming，不 import android.*，普通 JVM 可单测。
 *
 * 所有方法都是无状态的（只读/原子写给定目录里的约定文件），可在后台线程调用；
 * UI 只消费返回值。
 */
final class SettingsRepository {

    static final String DEFAULT_TMP_DIR = "/data/local/tmp";

    private final File dataDir;
    private final File tmpDir;

    SettingsRepository(File dataDir, File tmpDir) {
        this.dataDir = dataDir;
        this.tmpDir = tmpDir;
    }

    /** pos.txt 首行（trim）；不存在/读不到返回 "" */
    String readPos() {
        String s = OverlayReader.readFirstLine(new File(dataDir, "pos.txt"));
        return s == null ? "" : s;
    }

    boolean writePos(String pos) {
        return PosFile.save(dataDir, pos) == PosFile.Result.OK;
    }

    /** collect.txt：off = 用户停掉了采集；其余（含文件不存在）都按 on */
    String readCollect() {
        String s = OverlayReader.readFirstLine(new File(dataDir, "collect.txt"));
        return "off".equalsIgnoreCase(s == null ? "" : s) ? "off" : "on";
    }

    boolean writeCollect(String value) {
        return PosFile.save(dataDir, "collect.txt", value) == PosFile.Result.OK;
    }

    /** rate.txt：采样周期（秒）。"2" = 2 秒省电档；其余（含缺失 / 非法 / 老脚本不认）一律按 1 秒。 */
    int readRate() {
        String s = OverlayReader.readFirstLine(new File(dataDir, "rate.txt"));
        return "2".equals(s == null ? "" : s.trim()) ? 2 : 1;
    }

    boolean writeRate(int rate) {
        return PosFile.save(dataDir, "rate.txt", rate == 2 ? "2" : "1") == PosFile.Result.OK;
    }

    /** mode.txt：minimal（默认，读不到时也按它）/ standard / chart；老值 compact 折成 standard */
    String readMode() {
        String s = OverlayReader.readFirstLine(new File(dataDir, "mode.txt"));
        return Reading.displayMode(s);
    }

    boolean writeMode(String mode) {
        return PosFile.save(dataDir, "mode.txt", mode) == PosFile.Result.OK;
    }

    /** /data/local/tmp/fpsd.ver：fpsd.sh 启动时写下的脚本版本（0644，App 可读）；没有返回 "" */
    String readScriptVersion() {
        String s = OverlayReader.readFirstLine(new File(tmpDir, "fpsd.ver"));
        return s == null ? "" : s;
    }

    /** overlay.state 里的 beat（秒）；文件没有或读不出时返回 -1 */
    long readOverlayBeat() {
        String s = OverlayReader.readFirstLine(new File(dataDir, "overlay.state"));
        if (s == null) return -1;
        // 解析走 Reading.overlayBeat：overlay.state 实际是单行空格分隔
        long b = Reading.overlayBeat(s);
        return b > 0 ? b : -1;
    }

    /**
     * /data/local/tmp/fpsd.log 的最后 3 条非空行。日志由 guard 按大小轮转（旧内容挪到 fpsd.log.1），
     * 这里只读当前文件，所以从文件尾部 seek 取最后 4KB，绝不整份读进内存；尾部窗口第一行可能是半行，截断的不要。
     * 单行超过 120 字符截断，避免一条长 dump 把卡片撑爆。
     */
    String readLogTail() {
        File f = new File(tmpDir, "fpsd.log");
        if (!f.isFile()) return "（没有 fpsd.log：采集脚本可能还没启动过，或日志被清理）";
        RandomAccessFile raf = null;
        try {
            raf = new RandomAccessFile(f, "r");
            long len = raf.length();
            if (len <= 0) return "（fpsd.log 是空的）";
            int want = (int) Math.min(len, 4096);
            byte[] buf = new byte[want];
            raf.seek(len - want);
            raf.readFully(buf);
            String text = new String(buf, "UTF-8");
            String[] lines = text.split("\r?\n");
            List<String> keep = new ArrayList<String>();
            for (int i = lines.length - 1; i >= 0 && keep.size() < 3; i--) {
                String s = lines[i].trim();
                if (s.length() == 0) continue;
                // seek 落在一行中间时，窗口里的第一行只有后半截，跳过它
                if (i == 0 && want < len) continue;
                if (s.length() > 120) s = s.substring(0, 120) + "…";
                keep.add(0, s);
            }
            if (keep.isEmpty()) return "（fpsd.log 里还没有内容）";
            StringBuilder sb = new StringBuilder();
            for (int i = 0; i < keep.size(); i++) {
                if (i > 0) sb.append('\n');
                sb.append(keep.get(i));
            }
            return sb.toString();
        } catch (Throwable t) {
            return "（读不到 fpsd.log：" + t.getClass().getSimpleName() + "）";
        } finally {
            if (raf != null) {
                try { raf.close(); } catch (Throwable ignored) { }
            }
        }
    }

    static final class HistoryStats {
        int files;
        long bytes;
        long newest;
    }

    /** 历史目录里按日期命名的 fps-YYYYMMDD*.csv 文件数 / 总字节 / 最新 mtime */
    HistoryStats readHistoryStats(File historyDir) {
        HistoryStats st = new HistoryStats();
        File[] list = historyDir != null && historyDir.isDirectory() ? historyDir.listFiles() : null;
        if (list != null) {
            for (File f : list) {
                if (f.isFile() && HistoryNaming.dateOf(f.getName()) != null) {
                    st.files++;
                    st.bytes += f.length();
                    if (f.lastModified() > st.newest) st.newest = f.lastModified();
                }
            }
        }
        return st;
    }
}