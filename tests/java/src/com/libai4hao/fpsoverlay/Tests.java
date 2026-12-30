package com.libai4hao.fpsoverlay;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.Charset;
import java.nio.file.Files;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;

/**
 * Java 纯函数的单测：不依赖 android.jar、不连设备，javac + java 直接跑
 * （tests/java/run.ps1 负责编译与执行，tests/run-tests.ps1 -Only Java 是统一入口）。
 *
 * 输出保持 ASCII：Windows 控制台的代码页不一定是 UTF-8，中文会乱码；中文由 PowerShell 侧打。
 */
public final class Tests {

    private static int passed;
    private static int failed;
    private static File root;

    public static void main(String[] args) throws Exception {
        root = Files.createTempDirectory("fpsoverlay-java-").toFile();
        try {
            frameTime();
            jankPercent();
            tempCelsius();
            tempSource();
            displayMode();
            dirOr();
            posFile();
            posFileReplace();
            posWhitelist();
            fpsColor();
            overlayDisplayText();
            overlayMinWidth();
            overlayBeat();
            readInterval();
            alignedInterval();
            overlaySampleNewer();
            readingContract();
            overlayLayout();
            historyParse();
            historySessions();
            historyMatchSplits();
            historyLow();
            historyLowWithDroppedBeats();
            historyExport();
            historyV4();
            historySelect();
            updatePolicy();
            updateDownloadPolicy();
            shizukuPolicy();
            lifecyclePolicy();
            overlayStateStore();
            settingsRepository();
            updateCoordinator();
            loadGate();
        } finally {
            deleteTree(root);
        }
        System.out.println("java tests: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }

    /** 高负载时采样两秒一拍：持续掉帧仍须算成一个低帧段，不能碎成若干次短抖动 */
    private static void historyLowWithDroppedBeats() {
        List<String> lines = new java.util.ArrayList<String>();
        lines.add(HistoryStore.HEADER);
        for (int s = 0; s < 300; s += (s >= 200 && s < 260) ? 2 : 1) {
            int fps = (s >= 200 && s < 260) ? 40 : 120;
            lines.add(String.format(java.util.Locale.US,
                    "12:%02d:%02d,%d,120,%d,ok,0,0,8,16,p.g", s / 60, s % 60, fps, fps));
        }
        HistoryStore.Session one = HistoryStore.sessions("20261213", HistoryStore.parse(lines)).get(0);
        eq("historyLow/dropped_beats_segments", "1", String.valueOf(one.segments.size()));
        eq("historyLow/dropped_beats_no_short", "0", String.valueOf(one.shortLowCount));
    }

    /** 读数第三列的边界：两列（游戏不在前台）、"-"、0、负数、1000 边界、非数字、多余列 */
    private static void frameTime() {
        eq("frameTime/three_columns", "16.1", Reading.frameTime(new String[]{"111", "120", "16.06"}));
        eq("frameTime/integer_p95", "16.0", Reading.frameTime(new String[]{"111", "120", "16"}));
        eq("frameTime/two_columns_is_dash", null, Reading.frameTime(new String[]{"--", "0"}));
        eq("frameTime/dash", null, Reading.frameTime(new String[]{"111", "120", "-"}));
        eq("frameTime/empty", null, Reading.frameTime(new String[]{"111", "120", ""}));
        eq("frameTime/null", null, Reading.frameTime(new String[]{"111", "120", null}));
        eq("frameTime/zero", null, Reading.frameTime(new String[]{"111", "120", "0"}));
        eq("frameTime/negative", null, Reading.frameTime(new String[]{"111", "120", "-1.5"}));
        eq("frameTime/upper_bound_kept", "1000.0", Reading.frameTime(new String[]{"1", "60", "1000"}));
        eq("frameTime/upper_bound_rejected", null, Reading.frameTime(new String[]{"1", "60", "1000.4"}));
        eq("frameTime/not_a_number", null, Reading.frameTime(new String[]{"111", "120", "abc"}));
        eq("frameTime/nan_rejected", null, Reading.frameTime(new String[]{"111", "120", "NaN"}));
        eq("frameTime/extra_columns_ignored", "18.3", Reading.frameTime(new String[]{"60", "60", "18.34", "junk"}));
    }

    /** 读数第四列（卡顿占比）：0.0 是有效值（这一秒没卡），四列以前的老行必须给 null */
    private static void jankPercent() {
        eq("jank/one_decimal", "1.2", Reading.jankPercent(new String[]{"111", "120", "8.0", "1.24"}));
        eq("jank/zero_is_valid", "0.0", Reading.jankPercent(new String[]{"111", "120", "8.0", "0"}));
        eq("jank/float_zero", "0.0", Reading.jankPercent(new String[]{"111", "120", "8.0", "0.0"}));
        eq("jank/upper_bound_kept", "100.0", Reading.jankPercent(new String[]{"111", "120", "8.0", "100"}));
        eq("jank/over_100_rejected", null, Reading.jankPercent(new String[]{"111", "120", "8.0", "100.4"}));
        eq("jank/negative", null, Reading.jankPercent(new String[]{"111", "120", "8.0", "-0.1"}));
        eq("jank/dash", null, Reading.jankPercent(new String[]{"111", "120", "8.0", "-"}));
        eq("jank/empty", null, Reading.jankPercent(new String[]{"111", "120", "8.0", ""}));
        eq("jank/three_columns", null, Reading.jankPercent(new String[]{"111", "120", "8.0"}));
        eq("jank/two_columns", null, Reading.jankPercent(new String[]{"--", "0"}));
        eq("jank/not_a_number", null, Reading.jankPercent(new String[]{"111", "120", "8.0", "x"}));
        eq("jank/nan_rejected", null, Reading.jankPercent(new String[]{"111", "120", "8.0", "NaN"}));
        eq("jank/extra_columns_ignored", "2.5",
                Reading.jankPercent(new String[]{"60", "60", "16.0", "2.46", "41"}));
    }

    /** 读数第五列（电池温度）：0 与 -273 是无效读数，缺列 / 非整数都给 null */
    private static void tempCelsius() {
        eq("temp/normal", "41", Reading.tempC(new String[]{"111", "120", "8.0", "1.0", "41"}));
        eq("temp/lower_bound_kept", "1", Reading.tempC(new String[]{"111", "120", "8.0", "1.0", "1"}));
        eq("temp/upper_bound_kept", "120", Reading.tempC(new String[]{"111", "120", "8.0", "-", "120"}));
        eq("temp/zero_rejected", null, Reading.tempC(new String[]{"111", "120", "8.0", "-", "0"}));
        eq("temp/over_120_rejected", null, Reading.tempC(new String[]{"111", "120", "8.0", "-", "121"}));
        eq("temp/sentinel_rejected", null, Reading.tempC(new String[]{"111", "120", "8.0", "-", "-273"}));
        eq("temp/dash", null, Reading.tempC(new String[]{"111", "120", "8.0", "-", "-"}));
        eq("temp/four_columns", null, Reading.tempC(new String[]{"111", "120", "8.0", "1.0"}));
        // 小数按向下取整收下：脚本给整数，但改过的采集端可能写 41.5，不该因此整行没有温度
        eq("temp/decimal_floored", "41", Reading.tempC(new String[]{"111", "120", "8.0", "-", "41.5"}));
        eq("temp/decimal_below_one_rejected", null, Reading.tempC(new String[]{"111", "120", "8.0", "-", "0.9"}));
        eq("temp/nan_rejected", null, Reading.tempC(new String[]{"111", "120", "8.0", "-", "NaN"}));
        eq("temp/trim", "42", Reading.tempC(new String[]{"111", "120", "8.0", "-", " 42 "}));
        eq("temp/extra_columns_ignored", "43",
                Reading.tempC(new String[]{"111", "120", "8.0", "-", "43", "junk"}));
    }

    /**
     * 读数第 6 列：温度来源。三种标签 + 缺失（老脚本只有五列，按 BAT 显示）+ 认不出的写法
     * 一律 null——标错的来源比不标更糟，所以只认白名单里的三个词。
     */
    private static void tempSource() {
        eq("tempSrc/bat", "BAT", Reading.tempSource(new String[]{"111", "120", "8.0", "-", "41", "BAT"}));
        eq("tempSrc/soc", "SOC", Reading.tempSource(new String[]{"111", "120", "8.0", "-", "45", "SOC"}));
        eq("tempSrc/cpu", "CPU", Reading.tempSource(new String[]{"111", "120", "8.0", "-", "45", "CPU"}));
        eq("tempSrc/lower_case", "SOC", Reading.tempSource(new String[]{"111", "120", "8.0", "-", "45", "soc"}));
        eq("tempSrc/trim", "CPU", Reading.tempSource(new String[]{"111", "120", "8.0", "-", "45", " CPU "}));
        eq("tempSrc/five_columns", null, Reading.tempSource(new String[]{"111", "120", "8.0", "-", "41"}));
        eq("tempSrc/dash", null, Reading.tempSource(new String[]{"111", "120", "8.0", "-", "-", "-"}));
        eq("tempSrc/unknown_label", null,
                Reading.tempSource(new String[]{"111", "120", "8.0", "-", "45", "SKIN"}));
        eq("tempSrc/null_token", null, Reading.tempSource(new String[]{"111", "120", "8.0", "-", "45", null}));
    }

    /**
     * mode.txt 的规范化：三种合法值、大小写与空白、1.6.x 的 compact 折成 standard、
     * 其余（空文件、垃圾值、null）都退到极简——默认档不能因为文件写坏而变成"什么都不显示"
     */
    private static void displayMode() {
        eq("mode/minimal", Reading.MODE_MINIMAL, Reading.displayMode("minimal"));
        eq("mode/standard", Reading.MODE_STANDARD, Reading.displayMode("standard"));
        eq("mode/chart", Reading.MODE_CHART, Reading.displayMode("chart"));
        eq("mode/upper_case", Reading.MODE_CHART, Reading.displayMode("CHART"));
        eq("mode/trim", Reading.MODE_STANDARD, Reading.displayMode("  standard \n"));
        eq("mode/legacy_compact", Reading.MODE_STANDARD, Reading.displayMode("compact"));
        eq("mode/empty", Reading.MODE_MINIMAL, Reading.displayMode(""));
        eq("mode/null", Reading.MODE_MINIMAL, Reading.displayMode(null));
        eq("mode/garbage", Reading.MODE_MINIMAL, Reading.displayMode("fullscreen"));
    }

    /** 目录回退：external files 拿不到（null）时必须落到同一个绝对路径，不能各写各的 */
    private static void dirOr() {
        File ext = new File(root, "ext");
        File fallback = new File("/sdcard/Android/data/com.libai4hao.fpsoverlay/files");
        eq("dirOr/external_wins", ext, Reading.dirOr(ext, fallback));
        eq("dirOr/null_falls_back", fallback, Reading.dirOr(null, fallback));
    }

    /** pos.txt 的原子写：成功、覆盖、目录建不出来、改名失败四条路径 */
    private static void posFile() throws Exception {
        File d1 = new File(root, "files1");
        eq("posFile/creates_dir", PosFile.Result.OK, PosFile.save(d1, "top_right"));
        eq("posFile/content", "top_right", read(new File(d1, "pos.txt")));
        ok("posFile/no_tmp_left", !new File(d1, "pos.txt.tmp").exists());

        eq("posFile/overwrite", PosFile.Result.OK, PosFile.save(d1, "off"));
        eq("posFile/overwrite_content", "off", read(new File(d1, "pos.txt")));

        // 第二个状态文件（mode.txt）复用同一套原子写：成功、内容正确、不留 tmp、不碰 pos.txt
        eq("posFile/named_ok", PosFile.Result.OK, PosFile.save(d1, "mode.txt", "chart"));
        eq("posFile/named_content", "chart", read(new File(d1, "mode.txt")));
        ok("posFile/named_no_tmp", !new File(d1, "mode.txt.tmp").exists());
        eq("posFile/named_keeps_pos", "off", read(new File(d1, "pos.txt")));

        // 父路径被一个普通文件占住 → 目录建不出来
        File blocker = new File(root, "blocker");
        write(blocker, "x");
        eq("posFile/dir_unusable", PosFile.Result.DIR_UNUSABLE,
                PosFile.save(new File(blocker, "sub"), "off"));

        // 目标被一个非空目录占住 → 两次改名都失败；必须返回失败、清掉 tmp、不动原目录
        File d2 = new File(root, "files2");
        File dst = new File(d2, "pos.txt");
        ok("posFile/mkdir_for_case", dst.mkdirs());
        write(new File(dst, "keep"), "x");
        eq("posFile/rename_failed", PosFile.Result.RENAME_FAILED, PosFile.save(d2, "off"));
        ok("posFile/rename_failed_keeps_dst", dst.isDirectory() && new File(dst, "keep").exists());
        ok("posFile/rename_failed_no_tmp", !new File(d2, "pos.txt.tmp").exists());

        // 临时文件的位置被一个目录占住 → FileOutputStream 直接抛异常，必须报 WRITE_FAILED
        // 且不动已有的 pos.txt（这里本来就没有）
        File d3 = new File(root, "files3");
        d3.mkdirs();
        ok("posFile/mkdir_tmp_blocker", new File(d3, "pos.txt.tmp").mkdirs());
        eq("posFile/write_failed", PosFile.Result.WRITE_FAILED, PosFile.save(d3, "off"));
        ok("posFile/write_failed_no_dst", !new File(d3, "pos.txt").exists());
    }

    /** 可注入的失败原语：模拟"rename 不能覆盖已存在文件"的 FUSE，以及备份 / 恢复步骤失败 */
    private static final class FakeOps implements PosFile.Ops {
        final boolean noOverwrite;
        boolean failTmpRename;
        boolean failRestore;

        FakeOps(boolean noOverwrite) { this.noOverwrite = noOverwrite; }

        @Override public boolean rename(File src, File dst) {
            if (noOverwrite && dst.exists()) return false;
            if (failTmpRename && src.getName().endsWith(".tmp")) {
                failTmpRename = false; // 只在换入 tmp 那一击失败，之后的恢复允许成功
                return false;
            }
            if (failRestore && src.getName().endsWith(".bak")) return false;
            return src.renameTo(dst);
        }

        @Override public boolean delete(File f) { return f.delete(); }
    }

    /**
     * 1.8.2 外审复核：覆盖已有配置时第二次 rename 失败，旧内容必须保留（旧实现先删旧目标，
     * 第二步再失败旧配置就没了）。用注入的 Ops 模拟，不靠"目标被非空目录占住"那种删不掉的巧合。
     */
    private static void posFileReplace() throws Exception {
        // A. 不支持覆盖 + 换入 tmp 失败一次：旧 pos.txt / mode.txt / collect.txt 原样保留，不留 tmp / bak
        //    （三条逐字展开而不是 for 循环：check.ps1 按字面量静态数用例条数，循环会让文档与静态数对不上）
        File da1 = new File(root, "replA_pos");
        da1.mkdirs();
        write(new File(da1, "pos.txt"), "top_right");
        FakeOps a1 = new FakeOps(true);
        a1.failTmpRename = true;
        eq("posReplace/fail_second_rename/pos.txt", PosFile.Result.RENAME_FAILED,
                PosFile.save(da1, "pos.txt", "off", a1));
        eq("posReplace/keeps_old/pos.txt", "top_right", read(new File(da1, "pos.txt")));
        ok("posReplace/no_tmp/pos.txt", !new File(da1, "pos.txt.tmp").exists());
        ok("posReplace/no_bak/pos.txt", !new File(da1, "pos.txt.bak").exists());

        File da2 = new File(root, "replA_mode");
        da2.mkdirs();
        write(new File(da2, "mode.txt"), "chart");
        FakeOps a2 = new FakeOps(true);
        a2.failTmpRename = true;
        eq("posReplace/fail_second_rename/mode.txt", PosFile.Result.RENAME_FAILED,
                PosFile.save(da2, "mode.txt", "minimal", a2));
        eq("posReplace/keeps_old/mode.txt", "chart", read(new File(da2, "mode.txt")));
        ok("posReplace/no_tmp/mode.txt", !new File(da2, "mode.txt.tmp").exists());
        ok("posReplace/no_bak/mode.txt", !new File(da2, "mode.txt.bak").exists());

        File da3 = new File(root, "replA_collect");
        da3.mkdirs();
        write(new File(da3, "collect.txt"), "1");
        FakeOps a3 = new FakeOps(true);
        a3.failTmpRename = true;
        eq("posReplace/fail_second_rename/collect.txt", PosFile.Result.RENAME_FAILED,
                PosFile.save(da3, "collect.txt", "0", a3));
        eq("posReplace/keeps_old/collect.txt", "1", read(new File(da3, "collect.txt")));
        ok("posReplace/no_tmp/collect.txt", !new File(da3, "collect.txt.tmp").exists());
        ok("posReplace/no_bak/collect.txt", !new File(da3, "collect.txt.bak").exists());

        // B. 不支持覆盖但两步都成功：新内容到位，bak 清掉
        File db = new File(root, "replB");
        db.mkdirs();
        write(new File(db, "pos.txt"), "top_right");
        eq("posReplace/fuse_ok", PosFile.Result.OK,
                PosFile.save(db, "pos.txt", "off", new FakeOps(true)));
        eq("posReplace/fuse_ok_content", "off", read(new File(db, "pos.txt")));
        ok("posReplace/fuse_ok_no_bak", !new File(db, "pos.txt.bak").exists());
        ok("posReplace/fuse_ok_no_tmp", !new File(db, "pos.txt.tmp").exists());

        // C. 换入失败且恢复也失败：旧内容仍在 .bak 里（不丢），下一次正常写入把它接回来并清掉 bak
        File dc = new File(root, "replC");
        dc.mkdirs();
        write(new File(dc, "pos.txt"), "bottom_left");
        FakeOps bad = new FakeOps(true);
        bad.failTmpRename = true;
        bad.failRestore = true;
        eq("posReplace/restore_fail", PosFile.Result.RENAME_FAILED,
                PosFile.save(dc, "pos.txt", "off", bad));
        eq("posReplace/restore_fail_in_bak", "bottom_left", read(new File(dc, "pos.txt.bak")));
        ok("posReplace/restore_fail_no_tmp", !new File(dc, "pos.txt.tmp").exists());
        eq("posReplace/restore_fail_next_save", PosFile.Result.OK, PosFile.save(dc, "pos.txt", "off"));
        eq("posReplace/restore_fail_next_content", "off", read(new File(dc, "pos.txt")));
        ok("posReplace/restore_fail_bak_cleaned", !new File(dc, "pos.txt.bak").exists());

        // D. 正常路径覆盖成功后，上次崩溃残留的 .bak 也要清掉
        File dd = new File(root, "replD");
        dd.mkdirs();
        write(new File(dd, "mode.txt"), "standard");
        write(new File(dd, "mode.txt.bak"), "minimal");
        eq("posReplace/stale_bak_save", PosFile.Result.OK, PosFile.save(dd, "mode.txt", "chart"));
        eq("posReplace/stale_bak_content", "chart", read(new File(dd, "mode.txt")));
        ok("posReplace/stale_bak_cleaned", !new File(dd, "mode.txt.bak").exists());
    }

    /** WakeReceiver 的 pos 白名单：六个位置加 off；空值、大小写/空白变体、超长串、多行内容都不认 */
    private static void posWhitelist() {
        ok("posWhitelist/accept_top_left", PosFile.isValidPos("top_left"));
        ok("posWhitelist/accept_top_right", PosFile.isValidPos("top_right"));
        ok("posWhitelist/accept_bottom_left", PosFile.isValidPos("bottom_left"));
        ok("posWhitelist/accept_bottom_right", PosFile.isValidPos("bottom_right"));
        ok("posWhitelist/accept_top_center", PosFile.isValidPos("top_center"));
        ok("posWhitelist/accept_mid_right", PosFile.isValidPos("mid_right"));
        ok("posWhitelist/accept_off", PosFile.isValidPos("off"));
        ok("posWhitelist/reject_null", !PosFile.isValidPos(null));
        ok("posWhitelist/reject_empty", !PosFile.isValidPos(""));
        ok("posWhitelist/reject_case", !PosFile.isValidPos("TOP_LEFT"));
        ok("posWhitelist/reject_trim", !PosFile.isValidPos(" top_left "));
        ok("posWhitelist/reject_off_upper", !PosFile.isValidPos("OFF"));
        ok("posWhitelist/reject_unknown", !PosFile.isValidPos("center"));
        ok("posWhitelist/reject_traversal", !PosFile.isValidPos("../../x"));
        ok("posWhitelist/reject_newline", !PosFile.isValidPos("off\ntop_left"));
        ok("posWhitelist/reject_long", !PosFile.isValidPos("top_left" + "0123456789abcdefghijklmnopqrstuvwxyz"));
    }

    /**
     * 浮层帧率数字的颜色：按 fps/hz 满帧比例分档（与折线同一套 0.90 / 0.70），
     * hz 无效时退回绝对阈值 110 / 80。60Hz 满帧必须是绿，120Hz 的 90fps 不能算黄。
     */
    private static void fpsColor() {
        eq("fpsColor/60_full_green", "#8CFFA8", Reading.fpsColor(60, 60));
        eq("fpsColor/60_53_warn", "#FFD166", Reading.fpsColor(53, 60));
        eq("fpsColor/60_54_is_90pct_green", "#8CFFA8", Reading.fpsColor(54, 60));
        eq("fpsColor/60_42_warn_edge", "#FFD166", Reading.fpsColor(42, 60));
        eq("fpsColor/60_41_bad", "#FF8A80", Reading.fpsColor(41, 60));
        eq("fpsColor/120_full_green", "#8CFFA8", Reading.fpsColor(120, 120));
        eq("fpsColor/120_108_green_edge", "#8CFFA8", Reading.fpsColor(108, 120));
        eq("fpsColor/120_107_warn", "#FFD166", Reading.fpsColor(107, 120));
        eq("fpsColor/120_90_warn_not_green", "#FFD166", Reading.fpsColor(90, 120));
        eq("fpsColor/120_84_warn_edge", "#FFD166", Reading.fpsColor(84, 120));
        eq("fpsColor/120_83_bad", "#FF8A80", Reading.fpsColor(83, 120));
        eq("fpsColor/90_81_green", "#8CFFA8", Reading.fpsColor(81, 90));
        eq("fpsColor/hz0_fallback_green", "#8CFFA8", Reading.fpsColor(110, 0));
        eq("fpsColor/hz0_fallback_warn", "#FFD166", Reading.fpsColor(80, 0));
        eq("fpsColor/hz0_fallback_bad", "#FF8A80", Reading.fpsColor(79, 0));
        eq("fpsColor/hz_negative_fallback", "#FF8A80", Reading.fpsColor(60, -1));
    }

    /** 1.8.8 主行/第二行文案：极简不拼 Hz、标准/图表带 Hz、hz 无效不拼 0Hz；帧间隔前缀改为 帧P95 */
    private static void overlayDisplayText() {
        eq("displayText/main_minimal", "118", Reading.mainText(118, 120, Reading.MODE_MINIMAL));
        eq("displayText/main_standard", "118 120Hz", Reading.mainText(118, 120, Reading.MODE_STANDARD));
        eq("displayText/main_chart", "120 120Hz", Reading.mainText(120, 120, Reading.MODE_CHART));
        eq("displayText/main_hz0_no_suffix", "60", Reading.mainText(60, 0, Reading.MODE_STANDARD));
        eq("displayText/main_hz_negative", "60", Reading.mainText(60, -1, Reading.MODE_CHART));
        eq("displayText/meta_full", "帧P95 16.7ms · 卡0.0% · 电池33℃",
                Reading.metaText("16.7", "0.0", "33", "BAT"));
        eq("displayText/meta_soc", "帧P95 21.0ms · SoC45℃", Reading.metaText("21.0", null, "45", "SOC"));
        eq("displayText/meta_cpu_no_ft", "卡1.2% · CPU50℃", Reading.metaText(null, "1.2", "50", "CPU"));
        eq("displayText/meta_empty", "", Reading.metaText(null, null, null, null));
    }

    /** 1.8.11 浮层文字最小宽度：按档位固定（极简只算帧率数字，标准/图表算带 Hz 与第二行上界） */
    private static void overlayMinWidth() {
        eq("minWidth/fps_minimal", 24, Reading.fpsMinWidthDp(Reading.MODE_MINIMAL));
        eq("minWidth/fps_standard", 64, Reading.fpsMinWidthDp(Reading.MODE_STANDARD));
        eq("minWidth/fps_chart", 64, Reading.fpsMinWidthDp(Reading.MODE_CHART));
        eq("minWidth/fps_null_as_minimal", 24, Reading.fpsMinWidthDp(null));
        eq("minWidth/meta_minimal_none", 0, Reading.metaMinWidthDp(Reading.MODE_MINIMAL));
        eq("minWidth/meta_standard", 140, Reading.metaMinWidthDp(Reading.MODE_STANDARD));
        eq("minWidth/meta_chart", 140, Reading.metaMinWidthDp(Reading.MODE_CHART));
        eq("minWidth/meta_null_as_minimal", 0, Reading.metaMinWidthDp(null));
    }

    /** 读线程轮询间隔（1.8.7 性能项）：有读数 1000ms（与采集 1 秒一拍对齐）；空闲（fps=-1）退避 2000ms */
    private static void readInterval() {
        eq("readInterval/active", 1000L, Reading.readIntervalMs(60));
        eq("readInterval/zero_is_active", 1000L, Reading.readIntervalMs(0));
        eq("readInterval/idle", 2000L, Reading.readIntervalMs(-1));
    }

    /**
     * 1.8.21 读线程对齐：活跃时睡到下一份读数写出后约 150ms（1150 - age % 1000，范围 151..1150），
     * 平均仍是 1 秒一读；空闲仍退避 2000ms；age < 0（时钟回拨 / mtime 在未来）退回固定间隔。
     */
    private static void alignedInterval() {
        eq("aligned/active_fresh", 1150L, Reading.alignedIntervalMs(60, 0));
        eq("aligned/active_phase150", 1000L, Reading.alignedIntervalMs(60, 150));
        eq("aligned/active_near_period", 151L, Reading.alignedIntervalMs(60, 999));
        eq("aligned/active_next_beat", 1000L, Reading.alignedIntervalMs(60, 1150));
        eq("aligned/active_two_sec_second_read", 1000L, Reading.alignedIntervalMs(60, 2150));
        eq("aligned/active_late", 250L, Reading.alignedIntervalMs(60, 1900));
        eq("aligned/zero_fps_is_active", 1150L, Reading.alignedIntervalMs(0, 0));
        eq("aligned/active_neg_age_fallback", 1000L, Reading.alignedIntervalMs(60, -1));
        eq("aligned/idle_waits_fps_ignores_age", 2000L, Reading.alignedIntervalMs(-1, 150));
        eq("aligned/idle_neg_age", 2000L, Reading.alignedIntervalMs(-1, -1));
        long min = Long.MAX_VALUE;
        long max = Long.MIN_VALUE;
        for (long age = 0; age < 5000; age++) {
            long v = Reading.alignedIntervalMs(120, age);
            if (v < min) min = v;
            if (v > max) max = v;
        }
        eq("aligned/bounds_min", 151L, min);
        eq("aligned/bounds_max", 1150L, max);
    }

    /** 1.8.7 样本驱动刷新：新 stamp 或展示字段变化才唤醒主线程；空闲文案里带 age 不算新事件 */
    private static void overlaySampleNewer() {
        OverlaySample a = new OverlaySample(100, "top_left", 60, 60, "16.0", "0.0", "41", "BAT",
                "minimal", "/tmp/fps.txt", 50, 1000, null);
        ok("overlaySample/new_vs_null", a.isNewerThan(null));
        ok("overlaySample/same_not_newer", !a.isNewerThan(a));
        OverlaySample newStamp = new OverlaySample(200, "top_left", 60, 60, "16.0", "0.0", "41", "BAT",
                "minimal", "/tmp/fps.txt", 30, 2000, null);
        ok("overlaySample/new_stamp_is_newer", newStamp.isNewerThan(a));   // 图表档靠新 stamp 推点
        OverlaySample fpsChanged = new OverlaySample(300, "top_left", 59, 60, "16.0", "0.0", "41", "BAT",
                "minimal", "/tmp/fps.txt", 30, 2000, null);
        ok("overlaySample/fps_changed_is_newer", fpsChanged.isNewerThan(a));
        OverlaySample idle1 = new OverlaySample(400, "top_left", -1, 0, null, null, null, null,
                "minimal", "", 0, 0, "读数过期（最新 /tmp/fps.txt 已 7100ms 未更新）");
        OverlaySample idle2 = new OverlaySample(500, "top_left", -1, 0, null, null, null, null,
                "minimal", "", 0, 0, "读数过期（最新 /tmp/fps.txt 已 8100ms 未更新）");
        ok("overlaySample/idle_age_text_not_newer", !idle2.isNewerThan(idle1));
        ok("overlaySample/active_to_idle_newer", idle1.isNewerThan(a));
    }

    /**
     * 窗口几何统一同步（1.8.4 外审复核）：位置与紧凑/展开作为一个状态同步；
     * 更新失败保留期望几何并按 500ms→4s 退避重试，恢复后新位置最终生效
     * （旧 applyPos 失败时 curPos 已变，后续同位置样本被相等判断挡掉，窗口停在旧位置）。
     */
    private static void overlayLayout() {
        OverlayLayout.Geometry tl = OverlayLayout.geometry("top_left", false);
        eq("overlayLayout/top_left_gravity", OverlayLayout.GRAVITY_TOP_LEFT, tl.gravity);
        eq("overlayLayout/top_left_x", 6, tl.xDp);
        eq("overlayLayout/top_left_y", 3, tl.yDp);
        OverlayLayout.Geometry tr = OverlayLayout.geometry("top_right", false);
        eq("overlayLayout/top_right_gravity", OverlayLayout.GRAVITY_TOP_RIGHT, tr.gravity);
        OverlayLayout.Geometry bl = OverlayLayout.geometry("bottom_left", true);
        eq("overlayLayout/bottom_left_y", 16, bl.yDp);
        ok("overlayLayout/bottom_left_compact", bl.compact);
        OverlayLayout.Geometry br = OverlayLayout.geometry("bottom_right", false);
        eq("overlayLayout/bottom_right_gravity", OverlayLayout.GRAVITY_BOTTOM_RIGHT, br.gravity);
        OverlayLayout.Geometry tc = OverlayLayout.geometry("top_center", false);
        eq("overlayLayout/top_center_gravity", OverlayLayout.GRAVITY_TOP_CENTER, tc.gravity);
        eq("overlayLayout/top_center_x", 0, tc.xDp);
        OverlayLayout.Geometry mr = OverlayLayout.geometry("mid_right", false);
        eq("overlayLayout/mid_right_gravity", OverlayLayout.GRAVITY_MID_RIGHT, mr.gravity);
        eq("overlayLayout/mid_right_y", 0, mr.yDp);
        OverlayLayout.Geometry fb = OverlayLayout.geometry("garbage", false);
        eq("overlayLayout/unknown_falls_back", "top_left", fb.pos);

        OverlayLayout l = new OverlayLayout("top_left", true);
        l.markSynced();
        ok("overlayLayout/synced_not_due", !l.due(1000));
        l.wantCompact(true);
        l.wantPos("top_left");
        ok("overlayLayout/same_state_noop", !l.due(1000));

        // 位置更新失败一次：窗口仍停在旧位置，但期望几何不变；退避到点重试成功后新位置生效
        long t = 1000;
        l.wantPos("bottom_right");
        ok("overlayLayout/pos_change_due", l.due(t));
        String applied = "top_left";
        l.markFailed(t); // 第一次 updateViewLayout 抛异常，窗口实际位置未变
        ok("overlayLayout/fail_keeps_desired", "bottom_right".equals(l.desired().pos));
        ok("overlayLayout/fail_backoff_500", !l.due(t + 499) && l.due(t + 500));
        if (l.due(t + 500)) { applied = l.desired().pos; l.markSynced(); } // 窗口恢复后重试成功
        ok("overlayLayout/retry_applies_new_pos", "bottom_right".equals(applied) && l.synced() && !l.due(t + 500));

        // 连续失败退避翻倍，封顶 4s
        l.wantPos("mid_right");
        l.markFailed(0);       // 500
        ok("overlayLayout/backoff_first", !l.due(499) && l.due(500));
        l.markFailed(500);     // 1000 → 1500
        ok("overlayLayout/backoff_double", !l.due(1499) && l.due(1500));
        l.markFailed(1500);    // 2000 → 3500
        ok("overlayLayout/backoff_quad", !l.due(3499) && l.due(3500));
        l.markFailed(3500);    // 4000 → 7500
        ok("overlayLayout/backoff_cap", !l.due(7499) && l.due(7500));
        l.markFailed(7500);    // 4000 → 11500
        ok("overlayLayout/backoff_cap_stays", !l.due(11499) && l.due(11500));
        l.wantPos("bottom_left");
        ok("overlayLayout/new_pos_resets_backoff", l.due(7500));

        // 紧凑/展开切换失败同样保留期望态并重试（1.8.4 review 的 layoutSynced 覆盖路径）
        OverlayLayout c = new OverlayLayout("top_left", true);
        c.markSynced();
        c.wantCompact(false);
        ok("overlayLayout/compact_change_due", c.due(0) && !c.desired().compact);
        c.markFailed(0);
        ok("overlayLayout/compact_fail_keeps", !c.desired().compact && !c.due(499) && c.due(500));
    }

    /**
     * overlay.state 心跳解析：实际格式是单行空格分隔；老实现整行 substring(5) 再 parseLong
     * 会被 " attached=1…" 噎住（NumberFormatException 被吞 → 设置页永远"未运行"）。
     */
    private static void overlayBeat() {
        eq("overlayBeat/single_line", 1797760696L,
                Reading.overlayBeat("beat=1797760696 attached=1 retry=0 stopping=0 pos=top_left"));
        eq("overlayBeat/only_beat", 42L, Reading.overlayBeat("beat=42"));
        eq("overlayBeat/leading_space", 7L, Reading.overlayBeat("  beat=7 attached=0"));
        eq("overlayBeat/missing", -1L, Reading.overlayBeat("attached=1 retry=0 stopping=0 pos=off"));
        eq("overlayBeat/not_whole_token", -1L, Reading.overlayBeat("xbeat=99 attached=1"));
        eq("overlayBeat/empty_value", -1L, Reading.overlayBeat("beat= attached=1"));
        eq("overlayBeat/non_digit", -1L, Reading.overlayBeat("beat=abc attached=1"));
        eq("overlayBeat/null", -1L, Reading.overlayBeat(null));
    }

    /** CSV 解析：十列/九列/五列/无表头、坏行跳过、文件内回拨顺延、同日多文件稳定合并 */
    private static void historyParse() {
        List<String> v3 = Arrays.asList(
                HistoryStore.HEADER,
                "21:03:44,118,120,122.8,ok,0,0,17,23,com.tencent.tmgp.dfm",
                "21:03:45,119,120,122.5,ok,0,0,17,23,com.tencent.tmgp.dfm",
                "21:03:46,,,,exit_game,,,,,",
                "not-a-row",
                "21:03:47,abc,120,0,ok,0,0,17,23,com.tencent.tmgp.dfm");
        List<HistoryStore.Row> rows = HistoryStore.parse(v3);
        eq("history/rows", 3, rows.size());
        eq("history/fps", 118, rows.get(0).fps);
        eq("history/pkg", "com.tencent.tmgp.dfm", rows.get(0).pkg);
        eq("history/dropped", 0, rows.get(0).dropped);
        eq("history/exit_not_sample", Boolean.FALSE, Boolean.valueOf(rows.get(2).sample()));
        eq("history/exit_note", "exit_game", rows.get(2).note);

        // v2 九列（1.4 时期的文件）与 v1 五列（1.3 及更早）：列按表头取，缺的给 -1/空
        List<HistoryStore.Row> v2 = HistoryStore.parse(Arrays.asList(
                "time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95",
                "21:00:00,60,60,60.0,ok,1,2,17,20"));
        eq("history/v2_rows", 1, v2.size());
        eq("history/v2_pkg_empty", "", v2.get(0).pkg);
        eq("history/v2_jank", 2, v2.get(0).jank);

        List<HistoryStore.Row> v1 = HistoryStore.parse(Arrays.asList(
                "time,fps,hz,sf_avg,note", "21:00:00,60,60,60.0,ok"));
        eq("history/v1_rows", 1, v1.size());
        eq("history/v1_dropped_missing", -1, v1.get(0).dropped);
        eq("history/v1_interval_missing", -1, v1.get(0).intervalP95);

        // 没有表头的老文件按 v1 五列解析
        eq("history/no_header_rows", 1, HistoryStore.parse(
                Collections.singletonList("21:00:00,60,60,60.0,ok")).size());

        // M5：单个文件内按行序保留，大幅回拨的行顺延而不是按 tod 插回前面；显示时间同步顺延。
        // 相邻重复行仍然去重。
        List<HistoryStore.Row> mixed = HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "23:59:58,60,60,60.0,ok,0,0,16,20,p",
                "23:59:58,60,60,60.0,ok,0,0,16,20,p",
                "00:00:01,60,60,60.0,ok,0,0,16,20,p"));
        eq("history/rollback_rows", 2, mixed.size());
        eq("history/rollback_first_sec", 86398, mixed.get(0).sec);
        eq("history/rollback_second_sec", 86399, mixed.get(1).sec);
        eq("history/rollback_second_time", "23:59:59", mixed.get(1).time);
        eq("history/rollback_second_tod_kept", 1, mixed.get(1).tod);

        // 同一天多个文件：每个文件内部各自顺延（A 文件回拨后不会把 B 文件里的行打乱），
        // 文件之间按有效秒稳定合并；输入列表故意按文件名字典序（base / -import / -v1）乱传。
        List<List<String>> multi = Arrays.<List<String>>asList(
                Arrays.asList(HistoryStore.HEADER,
                        "23:00:05,60,60,60.0,ok,0,0,16,20,a",
                        "22:59:00,61,61,61.0,ok,0,0,16,20,a"),
                Arrays.asList(HistoryStore.HEADER,
                        "22:58:00,62,62,62.0,ok,0,0,16,20,imp"),
                Arrays.asList(HistoryStore.HEADER,
                        "23:00:05,63,63,63.0,ok,0,0,16,20,old"));
        List<HistoryStore.Row> merged = HistoryStore.parseDay(multi);
        eq("history/multifile_rows", 4, merged.size());
        eq("history/multifile_first_pkg", "imp", merged.get(0).pkg);
        eq("history/multifile_second_pkg", "a", merged.get(1).pkg);
        eq("history/multifile_second_sec", 23 * 3600 + 5, merged.get(1).sec);
        eq("history/multifile_third_pkg", "old", merged.get(2).pkg);
        eq("history/multifile_third_sec", 23 * 3600 + 5, merged.get(2).sec);
        eq("history/multifile_fourth_pkg", "a", merged.get(3).pkg);
        eq("history/multifile_fourth_sec", 23 * 3600 + 6, merged.get(3).sec);
        eq("history/multifile_rollback_time", "23:00:06", merged.get(3).time);

        eq("history/sec_of_day", 75827, HistoryStore.secOfDay("21:03:47"));
        eq("history/sec_of_day_bad", -1, HistoryStore.secOfDay("24:00:00"));
        eq("history/int_of_dash", -1, HistoryStore.intOf("-", -1));
    }

    /** 切局：exit_game 收尾、30 秒断档切开、只有 exit_game 的片段不生成局 */
    private static void historySessions() {
        List<HistoryStore.Session> ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,g",
                "10:00:01,120,120,120.0,ok,0,0,16,20,g",
                "10:00:05,120,120,120.0,ok,0,0,16,20,g",
                "10:00:06,120,120,120.0,ok,0,0,16,20,g",
                "10:00:40,120,120,120.0,ok,0,0,16,20,g")));
        eq("history/gap_splits", 2, ss.size());
        eq("history/gap_first_frames", 4, ss.get(0).frames);
        eq("history/gap_first_end", "10:00:06", ss.get(0).endText);
        eq("history/gap_second_start", "10:00:40", ss.get(1).startText);

        // 正好 30 秒不算断档（边界），31 秒才切
        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "11:00:00,120,120,120.0,ok,0,0,16,20,g",
                "11:00:30,120,120,120.0,ok,0,0,16,20,g",
                "11:01:01,120,120,120.0,ok,0,0,16,20,g")));
        eq("history/gap_boundary_splits", 2, ss.size());
        eq("history/gap_boundary_first", 2, ss.get(0).frames);

        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "12:00:00,120,120,120.0,ok,0,0,16,20,g",
                "12:00:01,,,,exit_game,,,,,",
                "12:00:02,120,120,120.0,ok,0,0,16,20,g")));
        eq("history/exit_splits", 2, ss.size());

        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER, "12:00:00,,,,exit_game,,,,,")));
        eq("history/exit_only_no_session", 0, ss.size());

        // 多包名：A 玩着直接切到 B（前台判断一直是"在游戏里"，没有 exit_game 也没有 leave）。
        // 旧实现只按 exit_game 与断档切局，这一段会被合成一局、包名记成 A——历史页按游戏
        // 筛选与局详情就都串了（2026-12-12 复核的最小复现）。
        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "14:00:00,118,120,120.0,ok,0,0,16,20,com.a.game",
                "14:00:01,119,120,120.0,ok,0,0,16,20,com.a.game",
                "14:00:02,117,120,120.0,ok,0,0,16,20,com.b.game",
                "14:00:03,118,120,120.0,ok,0,0,16,20,com.b.game")));
        eq("history/pkg_change_splits", 2, ss.size());
        eq("history/pkg_change_first_pkg", "com.a.game", ss.get(0).pkg);
        eq("history/pkg_change_first_frames", 2, ss.get(0).frames);
        eq("history/pkg_change_second_pkg", "com.b.game", ss.get(1).pkg);
        eq("history/pkg_change_second_frames", 2, ss.get(1).frames);

        // A → B → A：切回来的 A 是新的一局，不能并回第一段
        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "15:00:00,118,120,120.0,ok,0,0,16,20,com.a.game",
                "15:00:01,117,120,120.0,ok,0,0,16,20,com.b.game",
                "15:00:02,119,120,120.0,ok,0,0,16,20,com.a.game")));
        eq("history/pkg_change_back_splits", 3, ss.size());

        // 采集侧写的 switch 标记同样切局：探针 10 秒才拍一次，包名列可能晚几拍才变，
        // 而标记的时刻就是"真的换了"的那一刻
        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "16:00:00,118,120,120.0,ok,0,0,16,20,com.a.game",
                "16:00:01,,,,switch,,,,,com.a.game",
                "16:00:02,118,120,120.0,ok,0,0,16,20,com.a.game")));
        eq("history/switch_splits", 2, ss.size());
        eq("history/switch_first_frames", 1, ss.get(0).frames);

        // 老文件没有 pkg 列（空串）不参与判断：不能因为"空"被当成换游戏而切碎
        ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "17:00:00,118,120,120.0,ok,0,0,16,20,",
                "17:00:01,119,120,120.0,ok,0,0,16,20,")));
        eq("history/no_pkg_single_session", 1, ss.size());

        // 平均/最低/合计与包名
        HistoryStore.Session one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "13:00:00,100,120,120.0,ok,0,1,16,20,com.a.b",
                "13:00:01,50,120,120.0,ok,2,1,33,40,com.a.b"))).get(0);
        eq("history/avg_fps", "75.0", HistoryStore.fmt1(one.avgFps));
        eq("history/min_fps", 50, one.minFps);
        eq("history/jank_sum", 2, one.jank);
        eq("history/dropped_sum", 2, one.dropped);
        eq("history/max_interval_p95", 33, one.maxIntervalP95);
        eq("history/session_pkg", "com.a.b", one.pkg);
    }

    private static void addHistorySample(List<String> lines, int secOfDay, int fps, int hz) {
        lines.add(String.format(java.util.Locale.US, "%02d:%02d:%02d,%d,%d,%d.0,ok,0,0,16,20,p.g",
                secOfDay / 3600, (secOfDay / 60) % 60, secOfDay % 60, fps, hz, fps));
    }

    /**
     * 对局切分（2026-12-21 真机）：一晚上在游戏里连打几局、中间只回大厅/结算，进程一直在前台，
     * 没有 exit_game / 断档 / 换包名；旧规则 91 分钟并成一局。现在 ≥30 秒的局间场外段切开，
     * 中间夹的短回升并入边界丢弃（原始 CSV 不删行），对局内 5–18 秒的掉档不切。
     */
    private static void historyMatchSplits() {
        List<String> lines = new java.util.ArrayList<String>();
        lines.add(HistoryStore.HEADER);
        // 第一局 10 秒；大厅 20s + 6 秒回升 + 20s（合并成一条长场外段，6 秒回升被并掉）；
        // 第二局 35 秒（>30s，不会被并掉）；大厅 30 秒；第三局 10 秒
        int t = 0;
        for (int s = 0; s < 10; s++) addHistorySample(lines, t++, 118, 120);
        for (int s = 0; s < 20; s++) addHistorySample(lines, t++, 30, 60);
        for (int s = 0; s < 6; s++) addHistorySample(lines, t++, 118, 120);   // 6 秒回升：并入边界
        for (int s = 0; s < 20; s++) addHistorySample(lines, t++, 30, 60);
        for (int s = 0; s < 35; s++) addHistorySample(lines, t++, 100, 120);
        for (int s = 0; s < 30; s++) addHistorySample(lines, t++, 30, 60);    // 正好 30 秒：切
        for (int s = 0; s < 10; s++) addHistorySample(lines, t++, 112, 120);
        List<HistoryStore.Row> raw = HistoryStore.parse(lines);
        List<HistoryStore.Session> ss = HistoryStore.sessions("20261221", raw);
        eq("history/long_off_splits", 3, ss.size());
        eq("history/long_off_raw_kept", 131, raw.size());
        eq("history/long_off_first_start", "00:00:00", ss.get(0).startText);
        eq("history/long_off_first_end", "00:00:09", ss.get(0).endText);
        eq("history/long_off_second_start", "00:00:56", ss.get(1).startText);
        eq("history/long_off_second_end", "00:01:30", ss.get(1).endText);
        eq("history/long_off_third_start", "00:02:01", ss.get(2).startText);
        eq("history/long_off_frames", 10, ss.get(0).frames);
        eq("history/long_off_second_frames", 35, ss.get(1).frames);
        eq("history/long_off_no_off_inside", 0, ss.get(0).offSeconds);
        eq("history/long_off_avg_1", "118.0", HistoryStore.fmt1(ss.get(0).avgFps));
        eq("history/long_off_avg_2", "100.0", HistoryStore.fmt1(ss.get(1).avgFps));
        eq("history/long_off_avg_3", "112.0", HistoryStore.fmt1(ss.get(2).avgFps));

        // 对局内 18 秒的 60Hz/30fps 掉档：不够长、不在局首/局尾，不算大厅，照常算对局内低帧段
        lines = new java.util.ArrayList<String>();
        lines.add(HistoryStore.HEADER);
        t = 0;
        for (int s = 0; s < 10; s++) addHistorySample(lines, t++, 118, 120);
        for (int s = 0; s < 18; s++) addHistorySample(lines, t++, 30, 60);
        for (int s = 0; s < 10; s++) addHistorySample(lines, t++, 118, 120);
        List<HistoryStore.Session> dipSs = HistoryStore.sessions("20261221", HistoryStore.parse(lines));
        HistoryStore.Session one = dipSs.get(0);
        eq("history/short_dip_no_split", 1, dipSs.size());
        eq("history/short_dip_off_seconds", 0, one.offSeconds);
        eq("history/short_dip_frames", 38, one.frames);
        eq("history/short_dip_game_frames", 38, one.gameFrames);
        eq("history/short_dip_low_segments", 1, one.segments.size());
        eq("history/short_dip_low_seconds", 18, one.segments.get(0).seconds());
        eq("history/short_dip_avg_included", HistoryStore.fmt1(one.fgAvgFps), HistoryStore.fmt1(one.avgFps));

        // 局首大厅 / 局尾结算：紧贴会话首尾且 ≥5 秒，仍按大厅排除出对局口径
        lines = new java.util.ArrayList<String>();
        lines.add(HistoryStore.HEADER);
        t = 0;
        for (int s = 0; s < 6; s++) addHistorySample(lines, t++, 30, 60);    // 局首大厅
        for (int s = 0; s < 10; s++) addHistorySample(lines, t++, 118, 120);
        for (int s = 0; s < 7; s++) addHistorySample(lines, t++, 30, 60);    // 局尾结算
        HistoryStore.Session edge = HistoryStore.sessions("20261221", HistoryStore.parse(lines)).get(0);
        eq("history/edge_hall_off_seconds", 13, edge.offSeconds);
        eq("history/edge_hall_frames", 23, edge.frames);
        eq("history/edge_hall_game_frames", 10, edge.gameFrames);
        eq("history/edge_hall_avg", "118.0", HistoryStore.fmt1(edge.avgFps));
        eq("history/edge_hall_no_low", 0, edge.segments.size());
    }

    /** 低帧：连续 3 秒成段、1–2 秒只进摘要、断档打断、没跑满不切段、低帧线按本局水平自适应 */
    private static void historyLow() {
        HistoryStore.Session one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "11:00:00,30,120,120.0,ok,0,1,33,50,g",
                "11:00:01,28,120,120.0,ok,0,2,33,50,g",
                "11:00:02,20,120,120.0,ok,1,0,33,50,g",
                "11:00:03,120,120,120.0,ok,0,0,16,20,g"))).get(0);
        eq("history/low_th_120hz", 90, one.lowTh);
        eq("history/low_segments", 1, one.segments.size());
        eq("history/low_seconds", 3, one.segments.get(0).seconds());
        eq("history/low_min_fps", 20, one.segments.get(0).minFps);
        eq("history/low_jank", 3, one.segments.get(0).jank);
        eq("history/low_start", "11:00:00", one.segments.get(0).startText);
        eq("history/low_end", "11:00:02", one.segments.get(0).endText);

        // 只有 2 秒：不算段，只记短时抖动
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "12:00:00,30,120,120.0,ok,0,0,33,50,g",
                "12:00:01,30,120,120.0,ok,0,0,33,50,g",
                "12:00:02,120,120,120.0,ok,0,0,16,20,g"))).get(0);
        eq("history/short_low_no_segment", 0, one.segments.size());
        eq("history/short_low_count", 1, one.shortLowCount);
        eq("history/short_low_seconds", 2, one.shortLowSeconds);

        // 低帧中间断档 4 秒：不能连成一段（两小节都不到 3 秒）
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "13:00:00,15,120,120.0,ok,0,0,33,50,g",
                "13:00:01,15,120,120.0,ok,0,0,33,50,g",
                "13:00:05,15,120,120.0,ok,0,0,33,50,g"))).get(0);
        eq("history/low_gap_breaks", 0, one.segments.size());
        eq("history/low_gap_short_count", 2, one.shortLowCount);

        // 锁 30 帧的局（60Hz 屏跑半帧）：低帧线降到 22，整局不再告警
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "16:00:00,30,60,33.3,ok,0,0,33,50,g",
                "16:00:01,29,60,33.3,ok,0,0,33,50,g",
                "16:00:02,31,60,33.3,ok,0,0,33,50,g",
                "16:00:03,30,60,33.3,ok,0,0,33,50,g"))).get(0);
        eq("history/locked30_low_th", 23, one.lowTh);
        eq("history/locked30_no_segment", 0, one.segments.size());
        eq("history/locked30_short", 0, one.shortLowCount);
        eq("history/locked30_no_off", 0, one.offSeconds);
        eq("history/locked30_duration", 4, one.durationSec);
        eq("history/locked30_game_frames", 4, one.gameFrames);
        eq("history/locked30_fg_avg", "30.0", HistoryStore.fmt1(one.fgAvgFps));

        // 局尾大厅 / 结算：120 局的结算界面锁 30 帧、屏幕回到 60Hz，连续 5 秒 —— 不算低帧，
        // 也不进低帧线的基准（这正是"低帧口径不适合三角洲"的账：以前整段会被标成低帧）
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "17:00:00,118,120,120.0,ok,0,0,16,20,g",
                "17:00:01,119,120,120.0,ok,0,0,16,20,g",
                "17:00:02,118,120,120.0,ok,0,0,16,20,g",
                "17:00:03,30,60,30.0,ok,0,0,33,50,g",
                "17:00:04,30,60,30.0,ok,0,0,33,50,g",
                "17:00:05,30,60,30.0,ok,0,0,33,50,g",
                "17:00:06,30,60,30.0,ok,0,0,33,50,g",
                "17:00:07,29,60,30.0,ok,0,0,33,50,g"))).get(0);
        eq("history/off_settlement_seconds", 5, one.offSeconds);
        eq("history/off_settlement_no_segment", 0, one.segments.size());
        eq("history/off_settlement_low_th", 89, one.lowTh);
        // 对局口径排除场外（结算的 30 帧不再拉低均值 / 最低），前台口径包含整段前台
        eq("history/off_settlement_frames", 8, one.frames);
        eq("history/off_settlement_game_frames", 3, one.gameFrames);
        eq("history/off_settlement_game_avg", "118.3", HistoryStore.fmt1(one.avgFps));
        eq("history/off_settlement_game_min", 118, one.minFps);
        eq("history/off_settlement_fg_avg", "63.0", HistoryStore.fmt1(one.fgAvgFps));
        eq("history/off_settlement_fg_min", 29, one.fgMinFps);
        eq("history/off_settlement_duration", 8, one.durationSec);

        // 采样缺一拍不算断：局尾结算里缺一拍（01..05 只有 4 条）仍算连续 5 秒大厅
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "20:00:00,118,120,120.0,ok,0,0,16,20,g",
                "20:00:01,30,60,30.0,ok,0,0,33,50,g",
                "20:00:02,30,60,30.0,ok,0,0,33,50,g",
                "20:00:04,30,60,30.0,ok,0,0,33,50,g",
                "20:00:05,30,60,30.0,ok,0,0,33,50,g"))).get(0);
        // 大厅时长按时间跨度算（01..05 = 5 秒）：中间缺的 03 秒虽然只有 4 条样本，也占着时间
        eq("history/off_gap_tolerated_seconds", 5, one.offSeconds);
        eq("history/off_gap_tolerated_no_segment", 0, one.segments.size());
        eq("history/off_gap_game_avg", "118.0", HistoryStore.fmt1(one.avgFps));
        eq("history/off_gap_game_min", 118, one.minFps);
        eq("history/off_gap_fg_avg", "47.6", HistoryStore.fmt1(one.fgAvgFps));
        eq("history/off_gap_fg_min", 30, one.fgMinFps);

        // 对局中两块 5 秒短掉档（中间夹回对局样本）：不算大厅，照常算两段低帧、计入对局口径
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "21:00:00,118,120,120.0,ok,0,0,16,20,g",
                "21:00:01,30,60,30.0,ok,0,0,33,50,g",
                "21:00:02,30,60,30.0,ok,0,0,33,50,g",
                "21:00:03,30,60,30.0,ok,0,0,33,50,g",
                "21:00:04,30,60,30.0,ok,0,0,33,50,g",
                "21:00:05,30,60,30.0,ok,0,0,33,50,g",
                "21:00:06,118,120,120.0,ok,0,0,16,20,g",
                "21:00:07,30,60,30.0,ok,0,0,33,50,g",
                "21:00:08,30,60,30.0,ok,0,0,33,50,g",
                "21:00:09,30,60,30.0,ok,0,0,33,50,g",
                "21:00:10,30,60,30.0,ok,0,0,33,50,g",
                "21:00:11,30,60,30.0,ok,0,0,33,50,g",
                "21:00:12,118,120,120.0,ok,0,0,16,20,g"))).get(0);
        eq("history/mid_dips_not_hall_seconds", 0, one.offSeconds);
        eq("history/mid_dips_game_frames", 13, one.gameFrames);
        eq("history/mid_dips_low_segments", 2, one.segments.size());
        eq("history/mid_dips_first_low_seconds", 5, one.segments.get(0).seconds());

        // 对局里从 120 掉到 50、刷新率没降：这就是低帧，旧口径卡在 45 反而漏了
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "18:00:00,118,120,120.0,ok,0,0,16,20,g",
                "18:00:01,50,120,50.0,ok,0,0,20,40,g",
                "18:00:02,50,120,50.0,ok,0,0,20,40,g",
                "18:00:03,50,120,50.0,ok,0,0,20,40,g",
                "18:00:04,118,120,120.0,ok,0,0,16,20,g"))).get(0);
        eq("history/midgame_drop_is_low", 1, one.segments.size());
        eq("history/midgame_drop_seconds", 3, one.segments.get(0).seconds());
        eq("history/midgame_drop_no_off", 0, one.offSeconds);

        // 对局中系统临时切 60Hz 的 4 秒段（实测 2–6 秒）：太短，不归场外，照旧算低帧
        one = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "19:00:00,118,120,120.0,ok,0,0,16,20,g",
                "19:00:01,30,60,30.0,ok,0,0,33,50,g",
                "19:00:02,30,60,30.0,ok,0,0,33,50,g",
                "19:00:03,30,60,30.0,ok,0,0,33,50,g",
                "19:00:04,30,60,30.0,ok,0,0,33,50,g",
                "19:00:05,118,120,120.0,ok,0,0,16,20,g"))).get(0);
        eq("history/short_hz_switch_not_off", 0, one.offSeconds);
        eq("history/short_hz_switch_is_low", 1, one.segments.size());

        // 没跑满：75fps@120Hz 只标不改段；45 是边界，不算真低
        List<HistoryStore.Row> rows = HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "14:00:00,75,120,120.0,ok,0,0,16,20,g",
                "14:00:01,45,120,120.0,ok,0,0,16,20,g",
                "14:00:02,44,120,120.0,ok,0,0,16,20,g",
                "14:00:03,60,60,60.0,ok,0,0,16,20,g"));
        eq("history/sub_target", Boolean.TRUE, Boolean.valueOf(HistoryStore.isSubTarget(rows.get(0), 45)));
        eq("history/low_boundary_45", Boolean.FALSE, Boolean.valueOf(HistoryStore.isLow(rows.get(1), 45)));
        eq("history/low_44", Boolean.TRUE, Boolean.valueOf(HistoryStore.isLow(rows.get(2), 45)));
        eq("history/sub_target_60hz", Boolean.FALSE, Boolean.valueOf(HistoryStore.isSubTarget(rows.get(3), 45)));
    }

    /** 导出：明细保留原行、lowOnly 只留段内秒、汇总一局一行、文件名 */
    private static void historyExport() {
        List<HistoryStore.Session> ss = HistoryStore.sessions("20261211", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "15:00:00,30,120,120.0,ok,0,1,33,50,com.tencent.tmgp.dfm",
                "15:00:01,28,120,120.0,ok,0,2,33,50,com.tencent.tmgp.dfm",
                "15:00:02,20,120,120.0,ok,1,0,33,50,com.tencent.tmgp.dfm",
                "15:00:03,120,120,120.0,ok,0,0,16,20,com.tencent.tmgp.dfm",
                "15:00:04,,,,exit_game,,,,,")));

        String all = HistoryStore.detailCsv(ss, false);
        String[] allLines = all.split("\n");
        eq("history/detail_header", HistoryStore.HEADER, allLines[0]);
        eq("history/detail_rows", 5, allLines.length);        // 表头 + 4 秒样本
        ok("history/detail_no_exit", !all.contains("exit_game"));
        eq("history/detail_pad_v4", 12, allLines[1].split(",", -1).length);
        eq("history/detail_pad_v4_2", 12, allLines[4].split(",", -1).length);

        String low = HistoryStore.detailCsv(ss, true);
        String[] lowLines = low.split("\n");
        eq("history/detail_low_only_rows", 4, lowLines.length);  // 表头 + 3 秒
        ok("history/detail_low_only_first", lowLines[1].startsWith("15:00:00,30,"));
        ok("history/detail_low_only_no_exit", !low.contains("exit_game"));

        String[] sum = HistoryStore.summaryCsv(ss).split("\n");
        eq("history/summary_header", HistoryStore.SUMMARY_HEADER, sum[0]);
        eq("history/summary_one_line", 2, sum.length);
        eq("history/summary_line",
                "20261211,15:00:00,15:00:03,com.tencent.tmgp.dfm,4,4,49.5,20,49.5,20,0,3,1,1,3,33", sum[1]);

        eq("history/short_pkg", "dfm", HistoryStore.shortPkg("com.tencent.tmgp.dfm"));
        eq("history/short_pkg_empty", "unknown", HistoryStore.shortPkg(""));
        eq("history/detail_name_low", "fps-dfm-20261211-low.csv",
                HistoryStore.detailName("20261211", "com.tencent.tmgp.dfm", true));
        eq("history/detail_name", "fps-dfm-20261211.csv",
                HistoryStore.detailName("20261211", "com.tencent.tmgp.dfm", false));
        eq("history/summary_name_same_day", "fps-summary-all-20261211.csv",
                HistoryStore.summaryName("20261211", "20261211", "all", false));
        eq("history/summary_name_range", "fps-summary-dfm-20261207-20261211.csv",
                HistoryStore.summaryName("20261207", "20261211", "dfm", false));
        eq("history/summary_name_low", "fps-summary-dfm-20261211-low.csv",
                HistoryStore.summaryName("20261211", "20261211", "dfm", true));
        eq("history/session_name", "fps-dfm-20261211-1500.csv",
                HistoryStore.sessionName("20261211", "com.tencent.tmgp.dfm", "15:00:00"));
    }

    /** CSV v4（mono_ms/session）解析 + 采集完整率 / 异常统计 + 历史页文案 */
    private static void historyV4() {
        List<String> v4 = Arrays.asList(
                HistoryStore.HEADER,
                "21:03:44,118,120,122.8,ok,0,0,17,23,com.a.game,3000000000,s1",
                "21:03:45,119,120,122.5,ok,0,0,17,23,com.a.game,3000001000,s1");
        List<HistoryStore.Row> rows = HistoryStore.parse(v4);
        eq("history/v4_rows", 2, rows.size());
        eq("history/v4_mono_long", 3000000000L, rows.get(0).monoMs);
        eq("history/v4_session", "s1", rows.get(0).session);
        eq("history/v4_mono_default", -1L,
                HistoryStore.parse(Arrays.asList("time,fps,hz,sf_avg,note",
                        "21:00:00,60,60,60.0,ok")).get(0).monoMs);
        eq("history/v4_session_default", "",
                HistoryStore.parse(Arrays.asList("time,fps,hz,sf_avg,note",
                        "21:00:00,60,60,60.0,ok")).get(0).session);

        // 完整率：10:00:00..04 共 5 秒，有效 4 行（02 缺失 1 秒）→ 80%；01 零帧、03 切屏恢复
        List<String> full = Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:01,0,0,-,stall,0,0,0,0,p.g,1001000,s1",
                "10:00:03,50,120,50.0,resume,0,0,-,20,p.g,1003000,s1",
                "10:00:04,120,120,120.0,ok,0,0,16,20,p.g,1004000,s1");
        HistoryStore.Session one = HistoryStore.sessions("20261221", HistoryStore.parse(full)).get(0);
        eq("history/completeness_frames", 4, one.frames);
        eq("history/completeness_missing", 1, one.missingSec);
        eq("history/completeness_pct", 80, one.completenessPct());
        eq("history/completeness_stall", 1, one.stallSec);
        eq("history/completeness_resume", 1, one.resumeCount);
        eq("history/completeness_issue", Boolean.TRUE, Boolean.valueOf(one.hasCollectionIssue()));
        eq("history/completeness_anomaly_text", "零帧 1s · 切屏恢复 1 次", HistoryStore.anomalyText(one));
        eq("history/completeness_low_ranges", "10:00:01–10:00:03", HistoryStore.lowRangesText(one, 2));

        // 进程重启：session 变化、mono_ms 继续增长
        one = HistoryStore.sessions("20261221", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:01,120,120,120.0,ok,0,0,16,20,p.g,1001000,s2"))).get(0);
        eq("history/session_restart", 1, one.sessionRestarts);
        eq("history/session_restart_no_reboot", 0, one.deviceReboots);
        eq("history/session_restart_text", "采集重启 1 次", HistoryStore.anomalyText(one));

        // 设备重启：mono_ms 倒退（uptime 归零）且 session 换新，只记设备重启不重复记采集重启
        one = HistoryStore.sessions("20261221", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,5000000,s1",
                "10:00:01,120,120,120.0,ok,0,0,16,20,p.g,100000,s2"))).get(0);
        eq("history/device_reboot", 1, one.deviceReboots);
        eq("history/device_reboot_no_restart", 0, one.sessionRestarts);

        // 系统改时：同一 session 内墙上时间差 10s、mono_ms 只走 1s
        one = HistoryStore.sessions("20261221", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:10,120,120,120.0,ok,0,0,16,20,p.g,1001000,s1"))).get(0);
        eq("history/clock_adjust", 1, one.clockAdjusts);
        eq("history/clock_adjust_missing", 9, one.missingSec);
        eq("history/clock_adjust_text", "改时 1 次", HistoryStore.anomalyText(one));

        // 系统往回改时：10:00:10 下一行墙上时间变成 09:30:00，解析层会把有效秒顺延成 +1，
        // 改时检测必须看原始 tod 与 mono_ms 的偏差，不能被归一化后的 sec 藏掉
        one = HistoryStore.sessions("20261221", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "10:00:10,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "09:30:00,120,120,120.0,ok,0,0,16,20,p.g,1001000,s1"))).get(0);
        eq("history/clock_adjust_backward", 1, one.clockAdjusts);
        eq("history/clock_adjust_backward_missing", 0, one.missingSec);

        // 没有异常时显示「无」
        one = HistoryStore.sessions("20261221", HistoryStore.parse(Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:01,120,120,120.0,ok,0,0,16,20,p.g,1001000,s1"))).get(0);
        eq("history/clean_completeness", 100, one.completenessPct());
        eq("history/clean_anomaly_text", "无", HistoryStore.anomalyText(one));
        eq("history/clean_no_issue", Boolean.FALSE, Boolean.valueOf(one.hasCollectionIssue()));

        // 1.8.20 2 秒省电档：mono_ms 差值中位数推断周期 = 2，覆盖/卡顿秒数按周期加权、缺一拍阈值放宽到 4 秒
        List<String> p2 = Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:02,0,0,-,stall,0,0,0,0,p.g,1002000,s1",
                "10:00:04,120,120,120.0,ok,0,0,16,20,p.g,1004000,s1",
                "10:00:06,120,120,120.0,ok,0,0,16,20,p.g,1006000,s1",
                "10:00:08,120,120,120.0,ok,0,0,16,20,p.g,1008000,s1");
        one = HistoryStore.sessions("20261221", HistoryStore.parse(p2)).get(0);
        eq("history/rate2_missing", 0, one.missingSec);
        eq("history/rate2_completeness", 100, one.completenessPct());
        eq("history/rate2_stall_weighted", 2, one.stallSec);
        eq("history/rate2_anomaly_text", "零帧 2s", HistoryStore.anomalyText(one));

        // 2 秒档缺一拍（间隔 4 秒）：按周期计缺失 2 秒 → 完整率 80%（不是按行数算成 75% 或 50%）
        List<String> p2miss = Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:02,120,120,120.0,ok,0,0,16,20,p.g,1002000,s1",
                "10:00:06,120,120,120.0,ok,0,0,16,20,p.g,1006000,s1",
                "10:00:08,120,120,120.0,ok,0,0,16,20,p.g,1008000,s1");
        one = HistoryStore.sessions("20261221", HistoryStore.parse(p2miss)).get(0);
        eq("history/rate2_miss_gap_missing", 2, one.missingSec);
        eq("history/rate2_miss_gap_pct", 80, one.completenessPct());
        eq("history/rate2_miss_gap_covered", 8, one.coveredSec());

        // 2 秒档局尾大厅：3 拍 30fps/60Hz 跨 6 秒（≥5 秒）才算大厅，大厅时长按周期加权为 6 秒
        List<String> p2off = Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:02,120,120,120.0,ok,0,0,16,20,p.g,1002000,s1",
                "10:00:04,120,120,120.0,ok,0,0,16,20,p.g,1004000,s1",
                "10:00:06,30,60,30.0,ok,0,0,33,33,p.g,1006000,s1",
                "10:00:08,30,60,30.0,ok,0,0,33,33,p.g,1008000,s1",
                "10:00:10,30,60,30.0,ok,0,0,33,33,p.g,1010000,s1");
        one = HistoryStore.sessions("20261221", HistoryStore.parse(p2off)).get(0);
        eq("history/rate2_off_seconds", 6, one.offSeconds);
        eq("history/rate2_off_duration", 12, one.durationSec);

        // 1 秒档慢机丢拍很多（5 个间隔里 3 个是 2 秒、2 个是 1 秒）：中位数虽是 2 秒，但下四分位仍是 1 秒，
        // 不能误判成 2 秒档（否则覆盖秒数翻倍、缺失被抹成 0）。按 1 秒档：时长 9 秒、覆盖 6 秒、缺 3 秒。
        List<String> p1miss = Arrays.asList(
                HistoryStore.HEADER,
                "10:00:00,120,120,120.0,ok,0,0,16,20,p.g,1000000,s1",
                "10:00:01,120,120,120.0,ok,0,0,16,20,p.g,1001000,s1",
                "10:00:03,120,120,120.0,ok,0,0,16,20,p.g,1003000,s1",
                "10:00:05,120,120,120.0,ok,0,0,16,20,p.g,1005000,s1",
                "10:00:06,120,120,120.0,ok,0,0,16,20,p.g,1006000,s1",
                "10:00:08,120,120,120.0,ok,0,0,16,20,p.g,1008000,s1");
        one = HistoryStore.sessions("20261221", HistoryStore.parse(p1miss)).get(0);
        eq("history/rate1_heavy_miss_duration", 9, one.durationSec);
        eq("history/rate1_heavy_miss_missing", 3, one.missingSec);
        eq("history/rate1_heavy_miss_pct", 67, one.completenessPct());
    }

    /** 应用内更新：标签 → 版本、版本比较边界、sha256 校验和解析、大小格式 */
    private static void updatePolicy() {
        eq("update/tag_v", "1.8.0", UpdatePolicy.versionFromTag("v1.8.0"));
        eq("update/tag_plain", "1.8", UpdatePolicy.versionFromTag(" 1.8 "));
        eq("update/tag_upper_v", "2.0.0", UpdatePolicy.versionFromTag("V2.0.0"));
        eq("update/tag_empty", "", UpdatePolicy.versionFromTag(null));
        eq("update/tag_bare_v", "", UpdatePolicy.versionFromTag("v"));
        eq("update/tag_suffix", "", UpdatePolicy.versionFromTag("v1.8.0-rc1"));
        eq("update/tag_empty_part", "", UpdatePolicy.versionFromTag("v1..8"));
        ok("update/newer_minor", UpdatePolicy.isNewer("1.8.0", "1.7.11"));
        ok("update/newer_numeric_not_lexical", UpdatePolicy.isNewer("1.10.0", "1.9.0"));
        ok("update/newer_extra_zero_equal", !UpdatePolicy.isNewer("1.8", "1.8.0"));
        ok("update/newer_same", !UpdatePolicy.isNewer("1.8.0", "1.8.0"));
        ok("update/newer_older", !UpdatePolicy.isNewer("1.7.10", "1.7.11"));
        ok("update/newer_bad_remote", !UpdatePolicy.isNewer("", "1.7.11"));
        ok("update/newer_bad_local", !UpdatePolicy.isNewer("1.8.0", "dev"));
        ok("update/newer_big_segment", UpdatePolicy.isNewer("1.100000000000000000000", "1.99999999999999999999"));
        String sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        eq("update/sha256_abc", sha, UpdatePolicy.sha256Hex("abc".getBytes(Charset.forName("UTF-8"))));
        eq("update/sha_sidecar", sha, UpdatePolicy.parseSha256(sha + "  app.apk\n"));
        eq("update/sha_sidecar_upper", sha, UpdatePolicy.parseSha256(sha.toUpperCase(java.util.Locale.US)));
        eq("update/sha_bad_short", "", UpdatePolicy.parseSha256("abc  app.apk"));
        eq("update/sha_bad_char", "", UpdatePolicy.parseSha256(sha.substring(0, 63) + "g  app.apk"));
        eq("update/sha_empty", "", UpdatePolicy.parseSha256("  \n"));
        eq("update/sha_null", "", UpdatePolicy.parseSha256(null));

        // 发布证书指纹写死：只接受恰好一张官方发布证书，调试包/改过的包/多签名都拒
        eq("update/cert_pin_len", 64, UpdatePolicy.RELEASE_CERT_SHA256.length());
        eq("update/cert_pin_ok", null, UpdatePolicy.releaseSignerProblem(
                Collections.singletonList(UpdatePolicy.RELEASE_CERT_SHA256)));
        eq("update/cert_pin_upper_ok", null, UpdatePolicy.releaseSignerProblem(
                Collections.singletonList(UpdatePolicy.RELEASE_CERT_SHA256.toUpperCase(java.util.Locale.US))));
        ok("update/cert_pin_wrong", UpdatePolicy.releaseSignerProblem(
                Collections.singletonList("c4010de7483671954f00c15c2c72f9eaac1fe999eeb20549b9d5fae92638eeeb")) != null);
        ok("update/cert_pin_empty", UpdatePolicy.releaseSignerProblem(Collections.<String>emptyList()) != null);
        ok("update/cert_pin_null", UpdatePolicy.releaseSignerProblem(null) != null);
        ok("update/cert_pin_multi", UpdatePolicy.releaseSignerProblem(Arrays.asList(
                UpdatePolicy.RELEASE_CERT_SHA256, "c4010de7483671954f00c15c2c72f9eaac1fe999eeb20549b9d5fae92638eeeb")) != null);

        // 包身份核对（1.8.2 外审复核）：包名、versionName 与发布声明一致、versionCode 严格大于本机
        eq("update/pkg_ok", null, UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.8.2", "1.8.2", 38, 39));
        ok("update/pkg_wrong_pkg", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.other.app", "1.8.2", "1.8.2", 38, 39) != null);
        ok("update/pkg_null_pkg", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", null, "1.8.2", "1.8.2", 38, 39) != null);
        ok("update/pkg_wrong_version", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.8.2", 38, 39) != null);
        ok("update/pkg_empty_expected", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "", "1.9.0", 38, 39) != null);
        ok("update/pkg_null_apk_version", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", null, 38, 39) != null);
        ok("update/pkg_same_code", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 39, 39) != null);
        ok("update/pkg_downgrade_code", UpdatePolicy.packageProblem(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 40, 39) != null);

        // 1.8.3：从「安装未知应用」授权页返回后，过期的权限引导要换回已下载提示
        String allowHint = "请先允许「帧率浮层」安装未知应用，返回后再点安装";
        String ready = "已下载 1.9.0（sha256 校验通过），点下面安装";
        eq("update/resume_allow_ok", ready, UpdatePolicy.grantedResumeMsg(true, allowHint, allowHint, ready));
        eq("update/resume_allow_not_granted", null,
                UpdatePolicy.grantedResumeMsg(false, allowHint, allowHint, ready));
        eq("update/resume_allow_other_msg", null,
                UpdatePolicy.grantedResumeMsg(true, "下载失败：x", allowHint, ready));
        eq("update/resume_allow_null_msg", null,
                UpdatePolicy.grantedResumeMsg(true, null, allowHint, ready));

        eq("update/size_bytes", "512 B", UpdatePolicy.formatSize(512));
        eq("update/size_kb", "310 KB", UpdatePolicy.formatSize(317102));
        eq("update/size_mb", "1.5 MB", UpdatePolicy.formatSize(1572864));
        eq("update/size_negative", "-", UpdatePolicy.formatSize(-1));
    }

    /**
     * Android 17 Shizuku 降级提示（1.8.2 外审复核）：SDK 37 起授权被系统堵死，
     * 未就绪的状态行必须明说「当前系统不支持授权」，点击不再反复弹授权而是提示走电脑端；
     * 更老的系统或已就绪（root 等路径）不受影响。
     */
    private static void shizukuPolicy() {
        ok("shizuku/sdk36_not_blocked", !ShizukuPolicy.authBlocked(36));
        ok("shizuku/sdk37_blocked", ShizukuPolicy.authBlocked(37));
        ok("shizuku/sdk38_blocked", ShizukuPolicy.authBlocked(38));
        eq("shizuku/blocked_no_permission", "未授权（当前系统不支持授权）",
                ShizukuPolicy.stateText("未授权", true, false));
        eq("shizuku/blocked_not_running", "未运行（当前系统不支持授权）",
                ShizukuPolicy.stateText("未运行", true, false));
        eq("shizuku/blocked_no_app", "未安装（当前系统不支持授权）",
                ShizukuPolicy.stateText("未安装", true, false));
        eq("shizuku/blocked_ready_keeps_base", "已就绪",
                ShizukuPolicy.stateText("已就绪", true, true));
        eq("shizuku/not_blocked_keeps_base", "未授权",
                ShizukuPolicy.stateText("未授权", false, false));
        ok("shizuku/click_blocked_hint", ShizukuPolicy.clickHint(true, false) != null);
        ok("shizuku/click_blocked_hint_mentions_pc",
                ShizukuPolicy.clickHint(true, false).contains("start-mobile"));
        eq("shizuku/click_blocked_ready_null", null, ShizukuPolicy.clickHint(true, true));
        eq("shizuku/click_not_blocked_null", null, ShizukuPolicy.clickHint(false, false));
    }

    /** 1.8.5 跨端读数选择契约：token 语义 + tests/contracts/reading_selection.tsv（与 shell 共用） */
    private static void readingContract() throws Exception {
        eq("reading/token_active_int", Reading.TOKEN_ACTIVE, Reading.readingTokenState("119 120"));
        eq("reading/token_active_zero", Reading.TOKEN_ACTIVE, Reading.readingTokenState("0 120"));
        eq("reading/token_active_fraction", Reading.TOKEN_ACTIVE, Reading.readingTokenState("59.6 120 12.3"));
        eq("reading/token_active_trim_tab", Reading.TOKEN_ACTIVE, Reading.readingTokenState("  47\t120\t12"));
        eq("reading/token_idle_dash", Reading.TOKEN_IDLE, Reading.readingTokenState("-- 0"));
        eq("reading/token_invalid_null", Reading.TOKEN_INVALID, Reading.readingTokenState(null));
        eq("reading/token_invalid_empty", Reading.TOKEN_INVALID, Reading.readingTokenState("   "));
        eq("reading/token_invalid_text", Reading.TOKEN_INVALID, Reading.readingTokenState("abc 120"));
        eq("reading/token_invalid_dashprefix", Reading.TOKEN_INVALID, Reading.readingTokenState("--foo 120"));
        eq("reading/token_invalid_negative", Reading.TOKEN_INVALID, Reading.readingTokenState("-5 120"));
        eq("reading/token_invalid_leading_dot", Reading.TOKEN_INVALID, Reading.readingTokenState(".5 120"));
        eq("reading/token_invalid_two_dots", Reading.TOKEN_INVALID, Reading.readingTokenState("1.2.3 120"));
        eq("reading/token_invalid_nan", Reading.TOKEN_INVALID, Reading.readingTokenState("NaN 120"));

        String repo = System.getProperty("fpsoverlay.root");
        ok("reading/contract_root_property", repo != null && repo.length() > 0);
        File tsv = new File(repo, "tests/contracts/reading_selection.tsv");
        ok("reading/contract_fixture_exists", tsv.isFile());
        String[] lines = read(tsv).split("\r?\n");
        long now = System.currentTimeMillis();
        int cases = 0;
        List<String> bad = new java.util.ArrayList<String>();
        for (String line : lines) {
            if (line.length() == 0 || line.startsWith("#")) continue;
            String[] c = line.split("\t", -1);
            if (c.length != 6) {
                bad.add(c[0] + ":columns=" + c.length);
                continue;
            }
            cases++;
            String name = c[0];
            File cd = new File(root, "contract/" + name);
            File tmp = new File(cd, "tmp/fps.txt");
            File ext = new File(cd, "files/fps.txt");
            writeCaseFile(tmp, c[1], c[2], now);
            if ("same".equals(c[3])) {
                writeCaseFile(ext, "0", c[4], now);
                if (tmp.exists() && ext.exists()) ext.setLastModified(tmp.lastModified());
            } else {
                writeCaseFile(ext, c[3], c[4], now);
            }
            OverlayReader rd = new OverlayReader(new File(cd, "files"), tmp, 6000);
            OverlaySample s = rd.sample(1000L + cases, now);
            boolean active = s.fps >= 0;
            boolean want = "1".equals(c[5]);
            if (active != want) {
                bad.add(name + ":want=" + (want ? 1 : 0) + ",got=" + (active ? 1 : 0) + ",why=" + s.why);
            }
        }
        ok("reading/contract_tsv_all_cases", cases >= 12 && bad.isEmpty());
        if (!bad.isEmpty()) System.out.println("  contract failures: " + bad);
    }

    private static void writeCaseFile(File f, String age, String content, long now) throws Exception {
        if ("missing".equals(age)) return;
        write(f, "<empty>".equals(content) ? "" : content + "\n");
        if (!"same".equals(age)) f.setLastModified(now - Long.parseLong(age) * 1000L);
    }

    /** 1.8.5 服务生命周期/恢复策略（addView 重试、重复命令、guard 恢复矩阵） */
    private static void lifecyclePolicy() {
        eq("lifecycle/add_no_permission", OverlayLifecycle.AddAction.WAIT_PERMISSION,
                OverlayLifecycle.addAction(false, 0, 40));
        eq("lifecycle/add_no_permission_at_max", OverlayLifecycle.AddAction.WAIT_PERMISSION,
                OverlayLifecycle.addAction(false, 40, 40));
        eq("lifecycle/add_retry", OverlayLifecycle.AddAction.RETRY,
                OverlayLifecycle.addAction(true, 39, 40));
        eq("lifecycle/add_stop_at_max", OverlayLifecycle.AddAction.STOP_SELF,
                OverlayLifecycle.addAction(true, 40, 40));
        ok("lifecycle/off_shutdown", OverlayLifecycle.shouldShutdownOnCommand("off"));
        ok("lifecycle/pos_keeps_running", !OverlayLifecycle.shouldShutdownOnCommand("top_left"));
        ok("lifecycle/null_keeps_running", !OverlayLifecycle.shouldShutdownOnCommand(null));
        eq("lifecycle/recover_healthy", OverlayLifecycle.GuardRecovery.NONE,
                OverlayLifecycle.recovery(true, false, false, true, 5, false, false, 30, true));
        eq("lifecycle/recover_state_unknown", OverlayLifecycle.GuardRecovery.STATE_UNKNOWN,
                OverlayLifecycle.recovery(true, false, false, true, -1, false, false, 30, true));
        eq("lifecycle/recover_stopped_by_command", OverlayLifecycle.GuardRecovery.STOPPED_BY_COMMAND,
                OverlayLifecycle.recovery(true, false, false, true, 31, true, false, 30, true));
        eq("lifecycle/recover_skip_permission", OverlayLifecycle.GuardRecovery.SKIP_PERMISSION,
                OverlayLifecycle.recovery(true, false, false, true, 31, false, true, 30, true));
        eq("lifecycle/recover_wait_game", OverlayLifecycle.GuardRecovery.WAIT_FOR_GAME,
                OverlayLifecycle.recovery(true, false, false, false, 31, false, false, 30, true));
        eq("lifecycle/recover_wait_gap", OverlayLifecycle.GuardRecovery.WAIT_RETRY_GAP,
                OverlayLifecycle.recovery(true, false, false, true, 31, false, false, 30, false));
        eq("lifecycle/recover_start_service", OverlayLifecycle.GuardRecovery.START_SERVICE_FOCUSLESS,
                OverlayLifecycle.recovery(true, false, false, true, 31, false, false, 30, true));
        eq("lifecycle/recover_missing_app_off", OverlayLifecycle.GuardRecovery.SKIP_OFF,
                OverlayLifecycle.recovery(false, false, true, true, -1, false, false, 30, true));
        eq("lifecycle/recover_missing_app_ingame_gap", OverlayLifecycle.GuardRecovery.WAIT_RETRY_GAP,
                OverlayLifecycle.recovery(false, false, false, true, -1, false, false, 30, false));
        eq("lifecycle/recover_missing_app_ingame", OverlayLifecycle.GuardRecovery.START_SERVICE_FOCUSLESS,
                OverlayLifecycle.recovery(false, false, false, true, -1, false, false, 30, true));
        eq("lifecycle/recover_missing_app_nongame", OverlayLifecycle.GuardRecovery.START_NON_GAME_RECOVERY,
                OverlayLifecycle.recovery(false, false, false, false, -1, false, false, 30, true));
        eq("lifecycle/recover_frozen_off", OverlayLifecycle.GuardRecovery.SKIP_OFF,
                OverlayLifecycle.recovery(true, true, true, true, 31, false, false, 30, true));
        eq("lifecycle/recover_frozen_idle", OverlayLifecycle.GuardRecovery.NOTHING,
                OverlayLifecycle.recovery(true, true, false, false, 31, false, false, 30, true));
        eq("lifecycle/recover_frozen_ingame", OverlayLifecycle.GuardRecovery.START_SERVICE_FOCUSLESS,
                OverlayLifecycle.recovery(true, true, false, true, 31, false, false, 30, true));
    }

    /** 1.8.5 overlay.state StateStore：内容格式与原子替换 */
    private static void overlayStateStore() throws Exception {
        File d = new File(root, "state-store");
        if (!d.mkdirs()) throw new IOException("mkdirs failed: " + d);
        PosFile.Result r = OverlayStateStore.write(d, 1700000000123L, true, 2, false, "top_right");
        eq("stateStore/write_ok", PosFile.Result.OK, r);
        eq("stateStore/content",
                "beat=1700000000 attached=1 retry=2 stopping=0 pos=top_right\n",
                read(new File(d, "overlay.state")));
        eq("stateStore/format_stopping",
                "beat=1700000001 attached=0 retry=40 stopping=1 pos=off\n",
                OverlayStateStore.format(1700000001500L, false, 40, true, "off"));
        eq("stateStore/no_tmp_left", Boolean.FALSE, Boolean.valueOf(new File(d, "overlay.state.tmp").exists()));
    }

    /** 1.8.5 SettingsRepository + HistoryNaming：文件读写口径与设置页一致 */
    private static void settingsRepository() throws Exception {
        File base = new File(root, "settings-repo");
        File data = new File(base, "files");
        File tmp = new File(base, "tmp");
        if (!data.mkdirs() || !tmp.mkdirs()) throw new IOException("mkdirs failed");
        SettingsRepository repo = new SettingsRepository(data, tmp);
        eq("settingsRepo/pos_missing_empty", "", repo.readPos());
        eq("settingsRepo/collect_missing_on", "on", repo.readCollect());
        eq("settingsRepo/mode_missing_minimal", Reading.MODE_MINIMAL, repo.readMode());
        eq("settingsRepo/beat_missing", -1L, Long.valueOf(repo.readOverlayBeat()));
        eq("settingsRepo/scriptver_missing", "", repo.readScriptVersion());

        ok("settingsRepo/write_pos", repo.writePos("bottom_right"));
        eq("settingsRepo/pos_roundtrip", "bottom_right", repo.readPos());
        ok("settingsRepo/write_collect_off", repo.writeCollect("off"));
        eq("settingsRepo/collect_off", "off", repo.readCollect());
        ok("settingsRepo/write_collect_on", repo.writeCollect("on"));
        eq("settingsRepo/collect_on", "on", repo.readCollect());
        eq("settingsRepo/rate_missing_1", 1, repo.readRate());
        ok("settingsRepo/write_rate_2", repo.writeRate(2));
        eq("settingsRepo/rate_2", 2, repo.readRate());
        ok("settingsRepo/write_rate_1", repo.writeRate(1));
        eq("settingsRepo/rate_1", 1, repo.readRate());
        write(new File(data, "rate.txt"), "3\n");
        eq("settingsRepo/rate_invalid_1", 1, repo.readRate());
        ok("settingsRepo/write_mode_chart", repo.writeMode("chart"));
        eq("settingsRepo/mode_chart", Reading.MODE_CHART, repo.readMode());
        ok("settingsRepo/write_mode_compact", repo.writeMode("compact"));
        eq("settingsRepo/mode_legacy_compact", Reading.MODE_STANDARD, repo.readMode());
        write(new File(data, "overlay.state"),
                "beat=1700000010 attached=1 retry=0 stopping=0 pos=top_left\n");
        eq("settingsRepo/beat_parse", 1700000010L, Long.valueOf(repo.readOverlayBeat()));
        write(new File(tmp, "fpsd.ver"), " 1.8.5 \n");
        eq("settingsRepo/scriptver_parse", "1.8.5", repo.readScriptVersion());
        write(new File(tmp, "fpsd.log"), "line1\nline2\nline3\nline4\n");
        eq("settingsRepo/log_tail", "line2\nline3\nline4", repo.readLogTail());

        File hist = new File(data, "history");
        if (!hist.mkdirs()) throw new IOException("mkdirs history failed");
        File h1 = new File(hist, "fps-20261221.csv");
        File h2 = new File(hist, "fps-20261221-2.csv");
        write(h1, "aaaa");
        write(h2, "bbbbbb");
        h1.setLastModified(1700000100000L);
        h2.setLastModified(1700000200000L);
        write(new File(hist, "notes.txt"), "ignore");
        SettingsRepository.HistoryStats hs = repo.readHistoryStats(hist);
        eq("settingsRepo/hist_files", 2, Integer.valueOf(hs.files));
        eq("settingsRepo/hist_bytes", 10L, Long.valueOf(hs.bytes));
        eq("settingsRepo/hist_newest", 1700000200000L, Long.valueOf(hs.newest));
        eq("historyNaming/date_ok", "20261221", HistoryNaming.dateOf("fps-20261221-v1.csv"));
        eq("historyNaming/date_bad", null, HistoryNaming.dateOf("notes.txt"));
    }

    /** 1.8.5 UpdateCoordinator：点击语义、检查结果与缓存同步状态迁移 */
    private static void updateCoordinator() {
        eq("updCoord/click_downloading", UpdateCoordinator.ClickAction.CANCEL_DOWNLOAD,
                UpdateCoordinator.clickAction(UpdateCoordinator.DOWNLOADING));
        eq("updCoord/click_found", UpdateCoordinator.ClickAction.START_DOWNLOAD,
                UpdateCoordinator.clickAction(UpdateCoordinator.FOUND));
        eq("updCoord/click_downloaded", UpdateCoordinator.ClickAction.INSTALL,
                UpdateCoordinator.clickAction(UpdateCoordinator.DOWNLOADED));
        eq("updCoord/click_checking", UpdateCoordinator.ClickAction.NONE,
                UpdateCoordinator.clickAction(UpdateCoordinator.CHECKING));
        eq("updCoord/click_idle", UpdateCoordinator.ClickAction.CHECK,
                UpdateCoordinator.clickAction(UpdateCoordinator.IDLE));
        ok("updCoord/can_check", UpdateCoordinator.canStartCheck(false, false));
        ok("updCoord/cannot_check_busy", !UpdateCoordinator.canStartCheck(true, false));
        ok("updCoord/can_download", UpdateCoordinator.canStartDownload(false, false, true));
        ok("updCoord/cannot_download_no_release", !UpdateCoordinator.canStartDownload(false, false, false));

        UpdateCoordinator.Outcome failCached =
                UpdateCoordinator.afterCheckFailure("x", true, "1.9.0");
        eq("updCoord/check_fail_cached_state", UpdateCoordinator.DOWNLOADED, Integer.valueOf(failCached.state));
        eq("updCoord/check_fail_cached_ver", "1.9.0", failCached.cachedVersion);
        UpdateCoordinator.Outcome fail = UpdateCoordinator.afterCheckFailure("x", false, "");
        eq("updCoord/check_fail_state", UpdateCoordinator.ERROR, Integer.valueOf(fail.state));

        UpdateCoordinator.Outcome found =
                UpdateCoordinator.afterCheckSuccess("1.8.4", "1.9.0", "v1.9.0", 1024, "", false, false);
        eq("updCoord/check_found_state", UpdateCoordinator.FOUND, Integer.valueOf(found.state));
        ok("updCoord/check_found_newer", found.newerRelease);
        UpdateCoordinator.Outcome pre =
                UpdateCoordinator.afterCheckSuccess("1.8.4", "1.9.0", "v1.9.0", 1024, "1.9.0", true, true);
        eq("updCoord/check_cached_state", UpdateCoordinator.DOWNLOADED, Integer.valueOf(pre.state));
        eq("updCoord/check_cached_ver", "1.9.0", pre.cachedVersion);
        UpdateCoordinator.Outcome cachedOnly =
                UpdateCoordinator.afterCheckSuccess("1.8.4", "1.9.0", "v1.9.0", 1024, "1.9.0", true, false);
        eq("updCoord/check_same_ver_no_apk", UpdateCoordinator.FOUND, Integer.valueOf(cachedOnly.state));
        UpdateCoordinator.Outcome latest =
                UpdateCoordinator.afterCheckSuccess("1.9.0", "1.9.0", "v1.9.0", 1024, "", false, false);
        eq("updCoord/check_latest", UpdateCoordinator.LATEST, Integer.valueOf(latest.state));
        UpdateCoordinator.Outcome latestCached =
                UpdateCoordinator.afterCheckSuccess("1.9.0", "1.9.0", "v1.9.0", 1024, "2.0.0", true, false);
        eq("updCoord/check_latest_has_cache", UpdateCoordinator.DOWNLOADED, Integer.valueOf(latestCached.state));

        UpdateCoordinator.Outcome idleCache =
                UpdateCoordinator.afterCacheSync(UpdateCoordinator.IDLE, "1.8.4", "1.9.0", true, false, "");
        eq("updCoord/cache_idle_to_downloaded", UpdateCoordinator.DOWNLOADED, Integer.valueOf(idleCache.state));
        eq("updCoord/cache_idle_ver", "1.9.0", idleCache.cachedVersion);
        UpdateCoordinator.Outcome foundKeep =
                UpdateCoordinator.afterCacheSync(UpdateCoordinator.FOUND, "1.8.4", "1.9.0", true, false, "found");
        eq("updCoord/cache_found_kept", UpdateCoordinator.FOUND, Integer.valueOf(foundKeep.state));
        UpdateCoordinator.Outcome blockedKeep =
                UpdateCoordinator.afterCacheSync(UpdateCoordinator.BLOCKED, "1.8.4", "1.9.0", true, false, "blocked");
        eq("updCoord/cache_blocked_kept", UpdateCoordinator.BLOCKED, Integer.valueOf(blockedKeep.state));
        UpdateCoordinator.Outcome allowHint = UpdateCoordinator.afterCacheSync(
                UpdateCoordinator.DOWNLOADED, "1.8.4", "1.9.0", true, true,
                UpdateCoordinator.MSG_ALLOW_INSTALL);
        ok("updCoord/cache_allow_hint_refreshed",
                allowHint.msg.contains("已下载 1.9.0") && !allowHint.msg.contains("未知应用"));
        UpdateCoordinator.Outcome gone =
                UpdateCoordinator.afterCacheSync(UpdateCoordinator.DOWNLOADED, "1.9.0", "", false, false, "");
        eq("updCoord/cache_gone_to_idle", UpdateCoordinator.IDLE, Integer.valueOf(gone.state));
        UpdateCoordinator.Outcome emptyIdle =
                UpdateCoordinator.afterCacheSync(UpdateCoordinator.IDLE, "", "", false, false, "");
        ok("updCoord/cache_empty_msg", emptyIdle.msg.contains("未知"));

        // 1.8.20：已下载的包签名校验被拒（BLOCKED）后，再次检查仍命中"同版本已缓存"，
        // 不能回到 DOWNLOADED，否则「重新检查→点安装→被拒」死循环
        UpdateCoordinator.Outcome blockedCached = UpdateCoordinator.afterCheckSuccess(
                "1.8.4", "1.9.0", "v1.9.0", 1024, "1.9.0", true, true, true);
        eq("updCoord/check_blocked_stays_blocked", UpdateCoordinator.BLOCKED,
                Integer.valueOf(blockedCached.state));
        // #10：cachedBlocked 必须在 UI 线程发起检查前捕获（setUpdateState(CHECKING) 会覆盖 BLOCKED）
        ok("updCoord/isCachedBlocked 只在 BLOCKED 且版本匹配时为真",
                UpdateCoordinator.isCachedBlocked(UpdateCoordinator.BLOCKED, "1.9.0", "1.9.0") &&
                !UpdateCoordinator.isCachedBlocked(UpdateCoordinator.CHECKING, "1.9.0", "1.9.0") &&
                !UpdateCoordinator.isCachedBlocked(UpdateCoordinator.BLOCKED, "1.8.5", "1.9.0") &&
                !UpdateCoordinator.isCachedBlocked(UpdateCoordinator.BLOCKED, "", ""));
        UpdateCoordinator.Outcome failBlocked = UpdateCoordinator.afterCheckFailure("网络失败", true, "1.9.0", true);
        eq("updCoord/check_failure_blocked", UpdateCoordinator.BLOCKED,
                Integer.valueOf(failBlocked.state));
        UpdateCoordinator.Outcome failNormal = UpdateCoordinator.afterCheckFailure("网络失败", true, "1.9.0", false);
        eq("updCoord/check_failure_cached_downloaded", UpdateCoordinator.DOWNLOADED,
                Integer.valueOf(failNormal.state));
    }

    /** 读历史的任务闸门：按 lane 换代次，跨 lane 不得互相作废 */
    private static void loadGate() {
        // 闸门不依赖 Android，直接在 JVM 上验；lane 名与 HistorySource.LANE_* 保持一致
        // （HistorySource 引用了 android.*，进不了本测试的源码白名单，所以这里写字面量，
        //  由 tests/docs/check.ps1 断言两处常量仍是 "history"/"session"）
        final String laneHistory = "history";
        final String laneSession = "session";
        LoadGate g = new LoadGate();
        int h1 = g.begin(laneHistory);
        int h2 = g.begin(laneHistory);
        int s1 = g.begin(laneSession);
        ok("loadGate: 同 lane 代次递增", h2 > h1);
        ok("loadGate: 新代次被接受", g.accepts(laneHistory, h2));
        ok("loadGate: 旧代次被丢弃", !g.accepts(laneHistory, h1));
        // 关键回归：另一条 lane 开始读，不能把这条 lane 作废
        ok("loadGate: 跨 lane 互不作废",
                g.accepts(laneHistory, h2) && g.accepts(laneSession, s1));
        ok("loadGate: 未知 lane 不接受", !g.accepts("nope", 1));
    }

    /** 历史文件选择纯逻辑（#9）：区间过滤、单文件上限判定、按日分组 */
    private static void historySelect() {
        ok("histSel/range_in", HistorySelect.inRange("20261225", "20261220", "20261230"));
        ok("histSel/range_lower_edge", HistorySelect.inRange("20261220", "20261220", "20261230"));
        ok("histSel/range_upper_edge", HistorySelect.inRange("20261230", "20261220", "20261230"));
        ok("histSel/range_below", !HistorySelect.inRange("20261219", "20261220", "20261230"));
        ok("histSel/range_above", !HistorySelect.inRange("20261231", "20261220", "20261230"));
        ok("histSel/range_null", !HistorySelect.inRange(null, "20261220", "20261230"));

        ok("histSel/cap_below", !HistorySelect.exceedsCap(39999));
        ok("histSel/cap_at", HistorySelect.exceedsCap(40000));
        ok("histSel/cap_over", HistorySelect.exceedsCap(40001));

        List<String> names = Arrays.asList(
                "fps-20261219.csv",
                "fps-20261220.csv",
                "fps-20261220-2.csv",
                "fps-20261222-v1.csv",
                "notes.txt",
                "fps-20261231.csv");
        List<List<String>> g = HistorySelect.groupByDate(names, "20261220", "20261225");
        eq("histSel/group_count", 2, g.size());
        eq("histSel/group0_size", 2, g.get(0).size());
        eq("histSel/group0_first", "fps-20261220.csv", g.get(0).get(0));
        eq("histSel/group0_second", "fps-20261220-2.csv", g.get(0).get(1));
        eq("histSel/group1_size", 1, g.get(1).size());
        eq("histSel/group1_first", "fps-20261222-v1.csv", g.get(1).get(0));
    }

    /** 应用内更新下载判定纯逻辑（#12）：资产选择、sha256 校验、下载包身份+签名综合 */
    private static void updateDownloadPolicy() {
        eq("upd/asset_ok", null, UpdatePolicy.assetPickProblem(
                "https://x/app.apk", "https://x/app.apk.sha256"));
        ok("upd/asset_missing_apk", UpdatePolicy.assetPickProblem(null, "https://x/app.apk.sha256") != null);
        ok("upd/asset_empty_apk", UpdatePolicy.assetPickProblem("", "https://x/app.apk.sha256") != null);
        ok("upd/asset_missing_sha", UpdatePolicy.assetPickProblem("https://x/app.apk", null) != null);

        byte[] data = "abc".getBytes(Charset.forName("UTF-8"));
        String abcSha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
        ok("upd/sha_match_ok", UpdatePolicy.sha256Matches(abcSha, data));
        ok("upd/sha_match_case_insensitive",
                UpdatePolicy.sha256Matches(abcSha.toUpperCase(java.util.Locale.US), data));
        ok("upd/sha_match_bad", !UpdatePolicy.sha256Matches("deadbeef", data));
        ok("upd/sha_match_empty_expected", !UpdatePolicy.sha256Matches("", data));

        List<String> official = Collections.singletonList(UpdatePolicy.RELEASE_CERT_SHA256);
        eq("upd/apk_ok", null, UpdatePolicy.checkDownloadedApk(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 39, 40,
                official, official));
        ok("upd/apk_bad_pkg", UpdatePolicy.checkDownloadedApk(
                "com.libai4hao.fpsoverlay", "com.other", "1.9.0", "1.9.0", 39, 40, official, official) != null);
        ok("upd/apk_same_code", UpdatePolicy.checkDownloadedApk(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 40, 40,
                official, official) != null);
        ok("upd/apk_empty_signers", UpdatePolicy.checkDownloadedApk(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 39, 40,
                Collections.<String>emptyList(), Collections.<String>emptyList()) != null);
        ok("upd/apk_not_official", UpdatePolicy.checkDownloadedApk(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 39, 40,
                Collections.singletonList("deadbeef"), official) != null);
        ok("upd/apk_signer_mismatch", UpdatePolicy.checkDownloadedApk(
                "com.libai4hao.fpsoverlay", "com.libai4hao.fpsoverlay", "1.9.0", "1.9.0", 39, 40,
                official, Collections.singletonList("other")) != null);
    }

    private static void eq(String name, Object want, Object got) {
        boolean same = want == null ? got == null : want.equals(got);
        if (same) {
            passed++;
            System.out.println("PASS " + name);
        } else {
            failed++;
            System.out.println("FAIL " + name + " want=" + want + " got=" + got);
        }
    }

    private static void ok(String name, boolean cond) {
        eq(name, Boolean.TRUE, Boolean.valueOf(cond));
    }

    private static String read(File f) throws IOException {
        return new String(Files.readAllBytes(f.toPath()), Charset.forName("UTF-8"));
    }

    private static void write(File f, String s) throws IOException {
        File parent = f.getParentFile();
        if (parent != null && !parent.exists()) parent.mkdirs();
        FileOutputStream fo = new FileOutputStream(f);
        try {
            fo.write(s.getBytes("UTF-8"));
        } finally {
            fo.close();
        }
    }

    private static void deleteTree(File f) {
        if (f == null || !f.exists()) return;
        File[] kids = f.listFiles();
        if (kids != null) for (File k : kids) deleteTree(k);
        f.delete();
    }
}
