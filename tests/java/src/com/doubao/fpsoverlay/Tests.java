package com.doubao.fpsoverlay;

import java.io.File;
import java.io.FileOutputStream;
import java.io.IOException;
import java.nio.charset.Charset;
import java.nio.file.Files;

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
            dirOr();
            posFile();
        } finally {
            deleteTree(root);
        }
        System.out.println("java tests: " + passed + " passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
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
        eq("frameTime/extra_columns_ignored", "18.3", Reading.frameTime(new String[]{"60", "60", "18.34", "junk"}));
    }

    /** 目录回退：external files 拿不到（null）时必须落到同一个绝对路径，不能各写各的 */
    private static void dirOr() {
        File ext = new File(root, "ext");
        File fallback = new File("/sdcard/Android/data/com.doubao.fpsoverlay/files");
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
