package com.libai4hao.fpsoverlay;

import android.content.ClipData;
import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageInfo;
import android.content.pm.PackageManager;
import android.content.pm.Signature;
import android.content.pm.SigningInfo;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.SocketTimeoutException;
import java.net.URL;
import java.net.UnknownHostException;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;

import javax.net.ssl.SSLException;

/**
 * 应用内更新：检查 GitHub 最新 Release → 下载 app.apk 与 app.apk.sha256 → 校验 → 交给系统安装器。
 *
 * 只用手动触发（设置页点「检查更新」才联网），不轮询、不背影检查。
 * 纯规则（版本比较、sha256 解析）在 UpdatePolicy，这里只做网络与 Android 侧的壳。
 *
 * 签名一致才允许覆盖安装：系统安装器本来也会拒签名不同的包，但那时用户只看到一句
 * INSTALL_FAILED_UPDATE_INCOMPATIBLE；这里提前比一遍，能直接说清"该用 PC 端 install.ps1"。
 */
final class AppUpdate {

    /** 一次 Release 里我们关心的字段 */
    static final class Release {
        final String tag;
        final String version;
        final String apkUrl;
        final String shaUrl;
        final String publishedAt;
        final long size;

        Release(String tag, String version, String apkUrl, String shaUrl, String publishedAt, long size) {
            this.tag = tag;
            this.version = version;
            this.apkUrl = apkUrl;
            this.shaUrl = shaUrl;
            this.publishedAt = publishedAt;
            this.size = size;
        }
    }

    interface Progress {
        void onProgress(int percent, long done, long total);
    }

    interface Cancel {
        boolean cancelled();
    }

    /** 用户取消下载（不是错误，调用方回到空闲状态） */
    static final class Cancelled extends Exception {
        Cancelled() { super("cancelled"); }
    }

    private static final int MAX_JSON = 1024 * 1024;
    private static final int MAX_SHA = 4096;
    private static final long MAX_APK = 32L * 1024 * 1024;

    private AppUpdate() { }

    static File updateDir(Context c) {
        return new File(c.getCacheDir(), "update");
    }

    static File apkFile(Context c) {
        return new File(updateDir(c), UpdatePolicy.APK_ASSET);
    }

    private static File partFile(Context c) {
        return new File(updateDir(c), UpdatePolicy.APK_ASSET + ".part");
    }

    private static File versionFile(Context c) {
        return new File(updateDir(c), "version.txt");
    }

    static String currentVersion(Context c) {
        try {
            return c.getPackageManager().getPackageInfo(c.getPackageName(), 0).versionName;
        } catch (Throwable t) {
            return "";
        }
    }

    /** 缓存里已经下载并校验通过的版本；没有、或安装包被系统清掉了，返回 "" */
    static String downloadedVersion(Context c) {
        if (!apkFile(c).isFile()) return "";
        String v = readSmall(versionFile(c), 64).trim();
        return UpdatePolicy.isVersion(v) ? v : "";
    }

    /** 查询 GitHub 最新正式版（未登录，60 次/小时/IP 限额；手动点一次绰绰有余） */
    static Release fetchLatest() throws Exception {
        HttpURLConnection conn = openHttps(UpdatePolicy.API_LATEST, 10000, 15000);
        String text;
        try {
            text = readText(conn, MAX_JSON);
        } finally {
            conn.disconnect();
        }
        JSONObject root = new JSONObject(text);
        String tag = root.optString("tag_name", "");
        String version = UpdatePolicy.versionFromTag(tag);
        if (version.length() == 0) throw new IOException("发布标签格式不认识：" + tag);
        String apkUrl = null;
        String shaUrl = null;
        long size = 0;
        JSONArray assets = root.optJSONArray("assets");
        if (assets != null) {
            for (int i = 0; i < assets.length(); i++) {
                JSONObject a = assets.optJSONObject(i);
                if (a == null) continue;
                String name = a.optString("name", "");
                String url = a.optString("browser_download_url", "");
                if (UpdatePolicy.APK_ASSET.equals(name)) {
                    apkUrl = url;
                    size = a.optLong("size", 0);
                } else if (UpdatePolicy.SHA_ASSET.equals(name)) {
                    shaUrl = url;
                }
            }
        }
        if (apkUrl == null || apkUrl.length() == 0) throw new IOException("这个发布里没有 app.apk");
        if (shaUrl == null || shaUrl.length() == 0) {
            throw new IOException("这个发布缺少 app.apk.sha256，没法校验，已放弃");
        }
        return new Release(tag, version, apkUrl, shaUrl, root.optString("published_at", ""), size);
    }

    /**
     * 下载并校验：先取 app.apk.sha256，再流式下到 app.apk.part 并同步算 SHA-256，
     * 对不上就删掉半成品报错；对上了才改名成 app.apk 并写 version.txt。
     * 任何失败/取消都不会在缓存里留下半个"可安装"的包。
     *
     * 进程级单飞：同一时刻只允许一个下载写 app.apk.part（设置页里 updBusy 是第一道闸，
     * 这里是兜底，任何调用方都不会把同一个 .part 写坏）。
     */
    private static volatile boolean downloading;

    static void download(Context c, Release r, Progress p, Cancel cancel) throws Exception {
        synchronized (AppUpdate.class) {
            if (downloading) throw new IOException("已有更新包正在下载，请等它结束");
            downloading = true;
        }
        try {
            downloadInternal(c, r, p, cancel);
        } finally {
            synchronized (AppUpdate.class) {
                downloading = false;
            }
        }
    }

    private static void downloadInternal(Context c, Release r, Progress p, Cancel cancel) throws Exception {
        String expected = fetchExpectedSha(r.shaUrl);
        File dir = updateDir(c);
        if (!dir.exists() && !dir.mkdirs()) throw new IOException("无法创建缓存目录");
        File part = partFile(c);
        part.delete();
        HttpURLConnection conn = openHttps(r.apkUrl, 15000, 30000);
        InputStream in = null;
        FileOutputStream out = null;
        boolean done = false;
        try {
            long total = conn.getContentLengthLong();
            if (total <= 0) total = r.size;
            if (total > MAX_APK) throw new IOException("安装包大小异常");
            in = conn.getInputStream();
            out = new FileOutputStream(part);
            java.security.MessageDigest md = java.security.MessageDigest.getInstance("SHA-256");
            byte[] buf = new byte[16384];
            long got = 0;
            int lastPct = -1;
            int n;
            while ((n = in.read(buf)) > 0) {
                if (cancel != null && cancel.cancelled()) throw new Cancelled();
                out.write(buf, 0, n);
                md.update(buf, 0, n);
                got += n;
                if (got > MAX_APK) throw new IOException("安装包超过大小上限");
                if (p != null && total > 0) {
                    int pct = (int) (got * 100 / total);
                    if (pct != lastPct) {
                        lastPct = pct;
                        p.onProgress(pct, got, total);
                    }
                }
            }
            out.flush();
            out.getFD().sync();
            String actual = UpdatePolicy.toHex(md.digest());
            if (!expected.equals(actual)) {
                throw new IOException("安装包 sha256 与发布值不一致，已丢弃");
            }
            out.close();
            out = null;
            File apk = apkFile(c);
            apk.delete();
            if (!part.renameTo(apk)) throw new IOException("保存安装包失败");
            // version.txt 是把这份缓存认成"已下载可安装"的唯一凭据：写失败时把 apk 一起删掉，
            // 不能留下一个没有版本标记的包（否则设置页认不出它，下次下载还会和旧文件抢路径）。
            if (PosFile.save(dir, "version.txt", r.version) != PosFile.Result.OK) {
                apk.delete();
                throw new IOException("保存版本信息失败");
            }
            done = true;
        } finally {
            if (in != null) {
                try { in.close(); } catch (Throwable ignored) { }
            }
            if (out != null) {
                try { out.close(); } catch (Throwable ignored) { }
            }
            conn.disconnect();
            if (!done) part.delete();
        }
    }

    /** 本机是否已允许"安装未知应用"（Android 8+ 每个应用各自一项） */
    static boolean canInstall(Context c) {
        try {
            return c.getPackageManager().canRequestPackageInstalls();
        } catch (Throwable t) {
            // 个别 ROM 缺少这个查询接口：不拦，交给系统安装器自己判
            return true;
        }
    }

    static Intent unknownSourcesIntent(Context c) {
        return new Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                Uri.parse("package:" + c.getPackageName()));
    }

    /**
     * 下载包交给系统安装器之前的统一校验（1.8.2 外审复核补齐身份核对）：
     *   1) 身份：包名 = 本应用；versionName = 本次 Release 声明（下载时落盘的 version.txt）；
     *      versionCode 严格大于本机已装（同号重装、降级包都拒绝，避免交给系统安装器才报错）；
     *   2) 签名：恰好由写死的官方发布证书签名（防止本机已装的是别人签的包时"同签名"比较失去基准），
     *      再要求与本机已装版本同签名以允许覆盖安装。
     * 通过返回 null，否则返回给用户看的说明。
     */
    static String signatureProblem(Context c, File apk) {
        try {
            PackageManager pm = c.getPackageManager();
            int flags = Build.VERSION.SDK_INT >= 28
                    ? PackageManager.GET_SIGNING_CERTIFICATES
                    : PackageManager.GET_SIGNATURES;
            PackageInfo mine = pm.getPackageInfo(c.getPackageName(), flags);
            PackageInfo theirs = pm.getPackageArchiveInfo(apk.getAbsolutePath(), flags);
            if (theirs == null) return "安装包读不出来（文件损坏），请重新下载";
            long mineCode = Build.VERSION.SDK_INT >= 28 ? mine.getLongVersionCode() : mine.versionCode;
            long theirCode = Build.VERSION.SDK_INT >= 28 ? theirs.getLongVersionCode() : theirs.versionCode;
            String pkg = UpdatePolicy.packageProblem(c.getPackageName(), theirs.packageName,
                    downloadedVersion(c), theirs.versionName, mineCode, theirCode);
            if (pkg != null) return pkg;
            List<String> a = signerDigests(mine);
            List<String> b = signerDigests(theirs);
            if (a.isEmpty() || b.isEmpty()) return "读不到签名信息，无法确认能否覆盖安装";
            String pin = UpdatePolicy.releaseSignerProblem(b);
            if (pin != null) return pin;
            if (!a.equals(b)) {
                return "安装包签名与本机版本不一致，系统会拒绝覆盖安装（调试包或改过的包）。"
                        + "请改用电脑端 tools/install.ps1 安装";
            }
            return null;
        } catch (Throwable t) {
            return "安装包校验出错：" + describe(t);
        }
    }

    private static List<String> signerDigests(PackageInfo pi) {
        List<String> out = new ArrayList<String>();
        Signature[] sigs = null;
        if (Build.VERSION.SDK_INT >= 28) {
            SigningInfo si = pi.signingInfo;
            if (si != null) sigs = si.getApkContentsSigners();
        } else {
            sigs = pi.signatures;
        }
        if (sigs != null) {
            for (Signature s : sigs) {
                if (s != null) out.add(UpdatePolicy.sha256Hex(s.toByteArray()));
            }
        }
        Collections.sort(out);
        return out;
    }

    /** 交给系统安装器的 Intent：只把自己缓存里的安装包通过 UpdateProvider 临时只读授权出去 */
    static Intent installIntent() {
        Uri uri = UpdateProvider.uriFor();
        Intent i = new Intent(Intent.ACTION_VIEW);
        i.setDataAndType(uri, "application/vnd.android.package-archive");
        i.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        i.setClipData(ClipData.newRawUri("apk", uri));
        return i;
    }

    static String describe(Throwable t) {
        if (t == null) return "未知错误";
        if (t instanceof UnknownHostException) return "连不上 GitHub（网络不通或 DNS 失败）";
        if (t instanceof SocketTimeoutException) return "连接 GitHub 超时";
        if (t instanceof SSLException) return "HTTPS 握手失败（检查系统时间或网络）";
        String m = t.getMessage();
        if (m == null || m.length() == 0) return t.getClass().getSimpleName();
        return m.length() > 120 ? m.substring(0, 120) + "…" : m;
    }

    // ---- 网络小工具 ----

    private static String fetchExpectedSha(String url) throws Exception {
        HttpURLConnection conn = openHttps(url, 10000, 15000);
        try {
            String text = readText(conn, MAX_SHA);
            String h = UpdatePolicy.parseSha256(text);
            if (h.length() == 0) throw new IOException("发布页的校验和文件格式不对");
            return h;
        } finally {
            conn.disconnect();
        }
    }

    /**
     * 只允许 https；手动跟重定向（最多 5 跳），每一跳都重新校验协议，
     * 防 GitHub 的 302 被劫持成明文 http 或被引到别处。
     */
    private static HttpURLConnection openHttps(String url, int connectMs, int readMs) throws IOException {
        String cur = url;
        for (int hop = 0; hop < 6; hop++) {
            URL u = new URL(cur);
            if (!"https".equalsIgnoreCase(u.getProtocol())) throw new IOException("只允许 https 下载");
            HttpURLConnection c = (HttpURLConnection) u.openConnection();
            c.setInstanceFollowRedirects(false);
            c.setConnectTimeout(connectMs);
            c.setReadTimeout(readMs);
            c.setRequestProperty("User-Agent", "FpsOverlay-Android");
            c.setRequestProperty("Accept", "application/vnd.github+json, */*");
            int code = c.getResponseCode();
            if (code == 301 || code == 302 || code == 303 || code == 307 || code == 308) {
                String loc = c.getHeaderField("Location");
                c.disconnect();
                if (loc == null || loc.length() == 0) throw new IOException("重定向缺少目标地址");
                cur = new URL(u, loc).toString();
                continue;
            }
            if (code != 200) {
                c.disconnect();
                // GitHub API 未登录限额 60 次/小时/IP，共享出口 IP 或反复点「检查更新」时很容易撞上：
                // 只显示 "HTTP 403" 用户看不出该等一等还是该换电脑端，这里给一句人话
                if (code == 403 || code == 429) {
                    throw new IOException("HTTP " + code + "（可能是 GitHub 未登录访问限额，每小时 60 次；稍后再试，或改用电脑端 tools/update.ps1）");
                }
                throw new IOException("HTTP " + code);
            }
            return c;
        }
        throw new IOException("重定向次数过多");
    }

    private static String readText(HttpURLConnection c, int max) throws IOException {
        InputStream in = c.getInputStream();
        try {
            ByteArrayOutputStream bo = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            while ((n = in.read(buf)) > 0) {
                if (bo.size() + n > max) throw new IOException("响应内容过大");
                bo.write(buf, 0, n);
            }
            return new String(bo.toByteArray(), "UTF-8");
        } finally {
            try { in.close(); } catch (Throwable ignored) { }
        }
    }

    private static String readSmall(File f, int max) {
        FileInputStream in = null;
        try {
            in = new FileInputStream(f);
            ByteArrayOutputStream bo = new ByteArrayOutputStream();
            byte[] buf = new byte[256];
            int n;
            while ((n = in.read(buf)) > 0 && bo.size() < max) {
                bo.write(buf, 0, Math.min(n, max - bo.size()));
            }
            return new String(bo.toByteArray(), "UTF-8");
        } catch (Throwable t) {
            return "";
        } finally {
            if (in != null) {
                try { in.close(); } catch (Throwable ignored) { }
            }
        }
    }
}