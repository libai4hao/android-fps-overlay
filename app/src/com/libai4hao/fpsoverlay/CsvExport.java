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

    /** 导出结果。取消与写入失败必须分开：前者没有内容可救，后者要把暂存文件留下。 */
    static final int OK = 0;
    static final int CANCELLED = 1;
    static final int FAILED = 2;

    private CsvExport() { }

    /** 生成导出文本的「活」：交给后台线程跑，UI 线程只负责弹系统选择器。 */
    interface Text { String make(); }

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
        final String fixed = text;
        startAsync(a, name, new Text() { public String make() { return fixed; } });
    }

    /**
     * 后台线程拼文本并落暂存文件，成功后回 UI 线程弹选择器。
     *
     * 为什么必须离开 UI 线程：一次导出要把整个 HistoryStore（几千行）拼成一个字符串，
     * 以前在点击事件里同步做，范围一大就卡住主线程（输入事件 5s 无响应即 ANR 判定）。
     * 落盘也在同一后台线程：FileOutputStream 写几 MB 同样不适合主线程。
     */
    static void startAsync(final Activity a, final String name, final Text text) {
        new Thread(new Runnable() {
            public void run() {
                // make() 也要兜住：拼串阶段抛异常（如并发修改）若逃出线程，staged 回调永远不到，
                // 用户点了导出既不弹选择器也不弹提示；这里按"写入暂存失败"统一收口。
                boolean ok;
                try {
                    ok = stage(a, text.make());
                } catch (Throwable t) {
                    ok = false;
                }
                final boolean staged = ok;
                a.runOnUiThread(new Runnable() {
                    public void run() {
                        if (!staged) {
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
                });
            }
        }, "csv-export").start();
    }

    /**
     * onActivityResult 里调用；返回 {@link #OK} / {@link #CANCELLED} / {@link #FAILED}。
     *
     * 用户取消才删暂存文件：写目标文件失败时文件要留着，调用方提示"内容还在哪个路径"，
     * 否则一次写失败（目标位置没权限、存储满、Uri 失效）就把刚整理好的导出内容丢了。
     */
    static int finish(Activity a, int req, int result, Intent data) {
        if (req != REQ) return CANCELLED;
        if (result != Activity.RESULT_OK || data == null || data.getData() == null) {
            pending(a).delete();
            return CANCELLED;
        }
        return copy(a, data.getData()) ? OK : FAILED;
    }

    private static boolean copy(Context c, Uri uri) {
        File f = pending(c);
        if (!f.isFile()) return false;
        FileInputStream in = null;
        OutputStream out = null;
        boolean ok = false;
        try {
            in = new FileInputStream(f);
            out = c.getContentResolver().openOutputStream(uri);
            if (out == null) return false;
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) out.write(buf, 0, n);
            out.flush();
            ok = true;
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
            if (ok) f.delete();
        }
    }
}
