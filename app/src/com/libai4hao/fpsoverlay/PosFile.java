package com.libai4hao.fpsoverlay;

import java.io.File;
import java.io.FileOutputStream;

/**
 * pos.txt 的原子写：先写 .tmp、flush + fsync、再改名；个别 FUSE 实现不支持覆盖已存在文件，
 * 退回"先删再改名"。只依赖 java.io，可以在普通 JVM 上把成功、目录不可用、改名失败三条路径
 * 都跑一遍（见 tests/java）。
 */
final class PosFile {

    static final String NAME = "pos.txt";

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
            if (!tmp.renameTo(dst)) {
                // 个别 FUSE 实现不支持 rename 覆盖已存在文件，先删再改名；仍失败就报错
                dst.delete();
                if (!tmp.renameTo(dst)) {
                    tmp.delete();
                    return Result.RENAME_FAILED;
                }
            }
            return Result.OK;
        } catch (Throwable t) {
            tmp.delete();
            return Result.WRITE_FAILED;
        } finally {
            try { if (fo != null) fo.close(); } catch (Throwable ignored) { }
        }
    }
}
