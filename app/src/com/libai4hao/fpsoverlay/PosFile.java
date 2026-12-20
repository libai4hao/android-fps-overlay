package com.libai4hao.fpsoverlay;

import java.io.File;
import java.io.FileOutputStream;

/**
 * pos.txt 的原子写：先写 .tmp、flush + fsync、再改名。只依赖 java.io，可以在普通 JVM 上把成功、
 * 目录不可用、改名失败三条路径都跑一遍（见 tests/java）。
 *
 * 1.8.2 外审复核：旧实现"直接改名失败 → 删旧目标 → 再改名"，第二步再失败时旧配置已经删没了；
 * 现在改为可恢复的替换（{@link #replace}）：先把旧目标挪到 .bak 再换入 tmp，失败时挪回 .bak。
 */
final class PosFile {

    static final String NAME = "pos.txt";

    /** 可注入的文件原语：单测用它模拟"rename 不能覆盖已存在目标"和"第二步 rename 失败"。 */
    interface Ops {
        boolean rename(File src, File dst);
        boolean delete(File f);
    }

    static final Ops REAL_OPS = new Ops() {
        @Override public boolean rename(File src, File dst) { return src.renameTo(dst); }
        @Override public boolean delete(File f) { return f.delete(); }
    };

    /**
     * WakeReceiver 接受的 pos 命令值（不含 off）：与设置页的位置菜单、OverlayService.applyPos
     * 以及 tools/install-apk.ps1 的恢复白名单是同一套名字。纯常量放这里是为了能在普通 JVM
     * 上单测（见 tests/java）。
     */
    static final String[] POSITIONS = {
            "top_left", "top_right", "bottom_left", "bottom_right", "top_center", "mid_right"
    };

    /** pos 命令白名单：上面六个位置 + off。空值、超长串、带换行的内容一律不认 */
    static boolean isValidPos(String pos) {
        if (pos == null) return false;
        if ("off".equals(pos)) return true;
        for (String p : POSITIONS) {
            if (p.equals(pos)) return true;
        }
        return false;
    }

    /** 落盘结果。调用方据此决定是否弹 Toast / 打日志，不再靠异常静默失败。 */
    enum Result {
        OK,
        /** 目录不存在且创建失败（父路径被文件占住、外置存储被摘掉等） */
        DIR_UNUSABLE,
        /** 临时文件写成功，但改名失败（目标被目录占住、文件系统不支持覆盖） */
        RENAME_FAILED,
        /** 写临时文件时抛异常（空间不足、无权限） */
        WRITE_FAILED
    }

    private PosFile() { }

    static Result save(File d, String pos) {
        return save(d, NAME, pos);
    }

    /**
     * 同一套原子写，给第二个状态文件用（目前是 mode.txt：紧凑 / 图表）。
     * 两份文件共用"临时文件 + fsync + 改名 + 覆盖失败重试"，失败路径的语义也一致。
     */
    static Result save(File d, String name, String value) {
        return save(d, name, value, REAL_OPS);
    }

    /** 同上，文件原语可注入；只给单测模拟失败用，正式代码走三参数版本 */
    static Result save(File d, String name, String value, Ops ops) {
        File dst = new File(d, name);
        File tmp = new File(d, name + ".tmp");
        FileOutputStream fo = null;
        try {
            if (!d.exists() && !d.mkdirs()) return Result.DIR_UNUSABLE;
            fo = new FileOutputStream(tmp);
            fo.write(value.getBytes("UTF-8"));
            fo.flush();
            fo.getFD().sync();
            fo.close();
            fo = null;
            return replace(tmp, dst, ops);
        } catch (Throwable t) {
            tmp.delete();
            return Result.WRITE_FAILED;
        } finally {
            try { if (fo != null) fo.close(); } catch (Throwable ignored) { }
        }
    }

    /**
     * 把写好的临时文件换到目标位置，失败时不丢旧内容：
     *   1) 直接 rename(tmp → dst)，普通文件系统一步成功（顺带清掉上次崩溃残留的 .bak）；
     *   2) 个别 FUSE 不支持 rename 覆盖已存在文件：先把旧目标挪到 .bak，再把 tmp 挪到位；
     *   3) 第二步失败就把 .bak 挪回原位；挪不回时旧内容也还在 .bak 里，不丢。
     * 旧目标不是普通文件（例如被非空目录占住）时挪不走也不删，直接返回失败并保留现场。
     */
    static Result replace(File tmp, File dst, Ops ops) {
        if (ops.rename(tmp, dst)) {
            ops.delete(bakOf(dst));
            return Result.OK;
        }
        if (!dst.exists()) {
            // 目标本来就不存在，改名仍失败：再试一次也一样，收掉临时文件
            ops.delete(tmp);
            return Result.RENAME_FAILED;
        }
        if (!dst.isFile()) {
            // 非空目录 / 目录等占住了目标：不能挪也不能删
            ops.delete(tmp);
            return Result.RENAME_FAILED;
        }
        File bak = bakOf(dst);
        ops.delete(bak); // 上一次异常退出残留的 .bak，不属于当前目标
        if (!ops.rename(dst, bak)) {
            ops.delete(tmp);
            return Result.RENAME_FAILED; // 旧目标原样未动
        }
        if (ops.rename(tmp, dst)) {
            ops.delete(bak);
            return Result.OK;
        }
        ops.rename(bak, dst); // 恢复旧内容；万一挪不回，内容也还在 .bak
        ops.delete(tmp);
        return Result.RENAME_FAILED;
    }

    /** 旧内容的备份位置：与目标同目录的 &lt;name&gt;.bak */
    static File bakOf(File dst) {
        return new File(dst.getParentFile(), dst.getName() + ".bak");
    }
}