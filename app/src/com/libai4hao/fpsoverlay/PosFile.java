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
