package com.libai4hao.fpsoverlay;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.widget.Toast;

import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.OutputStream;

/**
 * 导出落盘：先用系统文件选择器（SAF）让用户挑位置，零权限。
 *
 * 为什么不用"分享文件"或自己写 ContentProvider：framework 里没有 FileProvider（那是 AndroidX），
 * 自己写 Provider 要处理 grantUriPermissions 与路径白名单，出错就是越权读；直接写 /sdcard/Download
 * 在 API 29+ 要 MediaStore、26–28 要 WRITE_EXTERNAL_STORAGE。ACTION_CREATE_DOCUMENT 全版本一致、
 * 不申请任何权限，代价只是多点两下。
 *
 * 配置变更（转屏、分屏）会重建 Activity 并重新投递 onActivityResult，所以待写的内容先落到
 * files/exports/export.pending.csv，拿回 Uri 后再复制过去——内存里的 StringBuilder 会丢。
 */
final class CsvExport {

    static final int REQ = 1001;
    private static final String PENDING = "export.pending.csv";

    private CsvExport() { }

    static File pending(Context c) {
        File d = new File(OverlayService.dataDir(c), "exports");
        d.mkdirs();
        return new File(d, PENDING);
    }

    /** 把待导出内容写进临时文件；失败返回 false（调用方提示，不要静默） */
    static boolean stage(Context c, String text) {
        File f = pending(c);
        FileOutputStream fo = null;
        try {
            fo = new FileOutputStream(f);
            fo.write(text.getBytes("UTF-8"));
            fo.flush();
            return true;
        } catch (Throwable t) {
            return false;
        } finally {
            if (fo != null) {
                try { fo.close(); } catch (Throwable ignored) { }
            }
        }
    }

    static Intent intent(String name) {
        Intent i = new Intent(Intent.ACTION_CREATE_DOCUMENT);
        i.addCategory(Intent.CATEGORY_OPENABLE);
        i.setType("text/csv");
        i.putExtra(Intent.EXTRA_TITLE, name);
        return i;
    }

    /**
     * 发起导出：先暂存，再开系统选择器。没有文件选择器的 ROM（极少）就把暂存文件留在
     * files/exports/ 下并告诉用户怎么取（adb pull / 电脑端 export-logs）。
     */
    static void start(Activity a, String name, String text) {
        if (!stage(a, text)) {
            Toast.makeText(a, "写入暂存失败，导出没开始", Toast.LENGTH_LONG).show();
            return;
        }
        try {
            a.startActivityForResult(intent(name), REQ);
        } catch (ActivityNotFoundException e) {
            File f = pending(a);
            Toast.makeText(a, "这台设备没有文件选择器，已存到：\n" + f.getAbsolutePath(),
                    Toast.LENGTH_LONG).show();
        }
    }

    /** onActivityResult 里调用；返回是否写成功 */
    static boolean finish(Activity a, int req, int result, Intent data) {
        if (req != REQ) return false;
        if (result != Activity.RESULT_OK || data == null || data.getData() == null) {
            pending(a).delete();
            return false;
        }
        return copy(a, data.getData());
    }

    private static boolean copy(Context c, Uri uri) {
        File f = pending(c);
        if (!f.isFile()) return false;
        FileInputStream in = null;
        OutputStream out = null;
        try {
            in = new FileInputStream(f);
            out = c.getContentResolver().openOutputStream(uri);
            if (out == null) return false;
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            out.flush();
            return true;
        } catch (Throwable t) {
            return false;
        } finally {
            if (in != null) {
                try { in.close(); } catch (Throwable ignored) { }
            }
            if (out != null) {
                try { out.close(); } catch (Throwable ignored) { }
            }
            f.delete();
        }
    }
}
