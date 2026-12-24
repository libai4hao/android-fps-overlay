package com.libai4hao.fpsoverlay;

import java.security.MessageDigest;
import java.util.List;
import java.util.Locale;

/**
 * 应用内更新的纯规则：版本号比较、sha256 校验和解析、大小格式化。
 * 不 import 任何 android.*，可以在普通 JVM 上直接跑单测（见 tests/java）；
 * 网络、下载、安装器由 AppUpdate 与 SettingsActivity 负责。
 */
final class UpdatePolicy {

    /** 发布仓库：与 tools 脚本的 -Repo 默认值一致 */
    static final String REPO = "libai4hao/android-fps-overlay";
    static final String API_LATEST = "https://api.github.com/repos/" + REPO + "/releases/latest";
    static final String APK_ASSET = "app.apk";
    static final String SHA_ASSET = "app.apk.sha256";

    /**
     * 官方发布证书的 SHA-256 指纹（证书 DER 的摘要，小写十六进制）。
     * 来源：发布 keystore（alias=fps）的证书，与 tools/build-apk.ps1 -Release / release.yml 用的是同一把钥匙。
     * 1.8.2 加固：应用内更新不能只比"下载包签名 == 本机已装签名"——本机装的是别人签的包时
     * 这个基准就失效了；先要求下载包恰好由官方发布证书签名，再比本机。换发布 keystore 时
     * 必须同步改这里（以及 docs/build.md 的说明），否则旧版本 App 无法应用内升级到新钥匙签的包。
     */
    static final String RELEASE_CERT_SHA256 =
            "2357e8869fabf168020f52a0cf639f9738f18be27cb522a05bc173a3a24a8a29";

    private UpdatePolicy() { }

    /**
     * 发布标签 → 版本号：`v1.8.0` → `1.8.0`。不带 v 也认；
     * 不是纯数字点分（v1、v1.x、v1.8.0-rc1、空）一律返回 ""，调用方按"认不出来"处理。
     */
    static String versionFromTag(String tag) {
        if (tag == null) return "";
        String s = tag.trim();
        if (s.startsWith("v") || s.startsWith("V")) s = s.substring(1);
        return isVersion(s) ? s : "";
    }

    /** 纯数字点分版本：至少一段，每段都是 1 个以上数字（1 / 1.8 / 1.7.11） */
    static boolean isVersion(String s) {
        if (s == null || s.length() == 0) return false;
        String[] parts = s.split("\\.", -1);
        for (String p : parts) {
            if (p.length() == 0) return false;
            for (int i = 0; i < p.length(); i++) {
                char ch = p.charAt(i);
                if (ch < '0' || ch > '9') return false;
            }
        }
        return true;
    }

    /**
     * 按数字段比较 versionName：a 比 b 新返回 1，相同 0，更旧 -1。
     * 任一侧不是合法版本号（空、v 前缀混进来、带后缀）返回 0 —— "比不出来"，
     * 调用方必须按"不算新版本"处理，不能因为猜错就弹更新。
     */
    static int compareVersion(String a, String b) {
        if (!isVersion(a) || !isVersion(b)) return 0;
        String[] x = a.trim().split("\\.", -1);
        String[] y = b.trim().split("\\.", -1);
        int n = Math.max(x.length, y.length);
        for (int i = 0; i < n; i++) {
            String xa = i < x.length ? x[i] : "0";
            String ya = i < y.length ? y[i] : "0";
            int c = compareSegment(xa, ya);
            if (c != 0) return c;
        }
        return 0;
    }

    /** 按数值比一段：去前导零后先比长度再字典序，避免超长数字段 parseInt 溢出 */
    private static int compareSegment(String a, String b) {
        String x = stripLeadingZeros(a);
        String y = stripLeadingZeros(b);
        if (x.length() != y.length()) return x.length() < y.length() ? -1 : 1;
        int c = x.compareTo(y);
        if (c < 0) return -1;
        if (c > 0) return 1;
        return 0;
    }

    private static String stripLeadingZeros(String s) {
        int i = 0;
        while (i < s.length() - 1 && s.charAt(i) == '0') i++;
        return s.substring(i);
    }

    /** 远端版本严格大于本机才提示更新；比不出来（compareVersion 为 0）不算 */
    static boolean isNewer(String remoteVersion, String localVersion) {
        return compareVersion(remoteVersion, localVersion) > 0;
    }

    /**
     * app.apk.sha256 的内容是 `sha256sum` 的格式：`<64 位十六进制>  app.apk`。
     * 取首 token 并校验必须是 64 位十六进制；格式不对返回 ""（调用方必须拒绝安装）。
     */
    static String parseSha256(String sidecar) {
        if (sidecar == null) return "";
        String s = sidecar.trim();
        if (s.length() == 0) return "";
        String[] parts = s.split("\\s+");
        String first = parts[0];
        if (first.length() != 64) return "";
        for (int i = 0; i < 64; i++) {
            char c = first.charAt(i);
            boolean hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
            if (!hex) return "";
        }
        return first.toLowerCase(Locale.US);
    }

    /** 下载内容的 SHA-256（小写十六进制）；下载完成后与 parseSha256 的结果逐字比对 */
    static String sha256Hex(byte[] data) {
        try {
            return toHex(MessageDigest.getInstance("SHA-256").digest(data));
        } catch (Throwable t) {
            return "";
        }
    }

    static String toHex(byte[] b) {
        StringBuilder sb = new StringBuilder(b.length * 2);
        for (int i = 0; i < b.length; i++) {
            int v = b[i] & 0xFF;
            if (v < 16) sb.append('0');
            sb.append(Integer.toHexString(v));
        }
        return sb.toString();
    }

    /**
     * 下载包的签名证书必须恰好只有一张，且等于官方发布证书指纹。
     * 返回 null 表示通过；否则返回直接给用户看的原因。多签名（一张官方 + 一张别的）也拒绝，
     * 避免把"包含官方证书"误当成"由官方单独签名"。
     */
    static String releaseSignerProblem(List<String> digests) {
        if (digests == null || digests.size() != 1) {
            return "安装包签名证书数量异常，已拒绝安装（请改用电脑端 tools/update.ps1）";
        }
        String d = digests.get(0);
        if (d == null || !RELEASE_CERT_SHA256.equalsIgnoreCase(d.trim())) {
            return "安装包不是官方发布证书签的（调试包或被改过的包），已拒绝安装";
        }
        return null;
    }

    /**
     * 下载包的身份核对（1.8.2 外审复核：同签名不代表一定是同一个应用 / 同一版本）：
     *   1) 包名必须等于本应用包名；
     *   2) versionName 必须等于本次 Release 声明的版本（下载时写入 version.txt 的远端 tag 版本）；
     *   3) versionCode 必须严格大于本机已装（同号重装 / 降级包都不放行）。
     * 通过返回 null，否则返回直接给用户看的原因。签名核对在 releaseSignerProblem 里另做。
     */
    static String packageProblem(String expectedPkg, String apkPkg,
                                 String expectedVersion, String apkVersion,
                                 long currentCode, long apkCode) {
        if (expectedPkg == null || expectedPkg.length() == 0
                || apkPkg == null || apkPkg.length() == 0) {
            return "安装包包名读不出来，已拒绝安装（请重新下载或改用电脑端 tools/update.ps1）";
        }
        if (!expectedPkg.equals(apkPkg)) {
            return "安装包包名与本应用不一致（" + apkPkg + "），已拒绝安装";
        }
        if (!isVersion(expectedVersion) || apkVersion == null || !isVersion(apkVersion)) {
            return "安装包版本号读不出来，已拒绝安装（请重新下载）";
        }
        if (!apkVersion.equals(expectedVersion)) {
            return "安装包版本（" + apkVersion + "）与本次发布声明（" + expectedVersion
                    + "）不一致，已拒绝安装（请重新下载）";
        }
        if (apkCode <= currentCode) {
            return "安装包版本号（" + apkCode + "）不高于本机已装（" + currentCode
                    + "），不能覆盖升级，已拒绝安装";
        }
        return null;
    }

    /**
     * 下载包的完整判定：先包身份（{@link #packageProblem}），再签名（{@link #releaseSignerProblem}
     * 钉官方证书 + 与本机同签名）。任何一步不过返回给用户看的原因，全过返回 null。
     * AppUpdate.signatureProblem 只负责取 Android 侧的 PackageInfo 数据，判定逻辑都在这里（可 JVM 单测）。
     */
    static String checkDownloadedApk(String expectedPkg, String apkPkg,
                                     String expectedVersion, String apkVersion,
                                     long currentCode, long apkCode,
                                     java.util.List<String> apkSigners,
                                     java.util.List<String> localSigners) {
        String pkg = packageProblem(expectedPkg, apkPkg, expectedVersion, apkVersion, currentCode, apkCode);
        if (pkg != null) return pkg;
        if (apkSigners == null || apkSigners.isEmpty()
                || localSigners == null || localSigners.isEmpty()) {
            return "读不到签名信息，无法确认能否覆盖安装";
        }
        String pin = releaseSignerProblem(apkSigners);
        if (pin != null) return pin;
        if (!localSigners.equals(apkSigners)) {
            return "安装包签名与本机版本不一致，系统会拒绝覆盖安装（调试包或改过的包）。"
                    + "请改用电脑端 tools/install.ps1";
        }
        return null;
    }

    /**
     * Release 必须同时带 app.apk 与 app.apk.sha256，缺任一个都没法校验，返回给人看的原因；
     * 都在返回 null。AppUpdate.fetchLatest 据此拒绝不完整的发布。
     */
    static String assetPickProblem(String apkUrl, String shaUrl) {
        if (apkUrl == null || apkUrl.length() == 0) return "这个发布里没有 app.apk";
        if (shaUrl == null || shaUrl.length() == 0) {
            return "这个发布缺少 app.apk.sha256，没法校验，已放弃";
        }
        return null;
    }

    /** 期望的 sha256（小写或大写十六进制）是否等于 data 的实际摘要；期望为空一律不匹配 */
    static boolean sha256Matches(String expectedHex, byte[] data) {
        if (expectedHex == null || expectedHex.length() == 0) return false;
        return expectedHex.equalsIgnoreCase(sha256Hex(data));
    }

    /**
     * 从「安装未知应用」系统设置页返回后的提示刷新（1.8.3）：
     * 已下载状态的提示如果还停在权限引导上，而权限现在已经允许，就换回常规的「已下载…点下面安装」；
     * 其他情况返回 null，保持原提示不动（未授权保留引导，错误/进度文案不覆盖）。
     */
    static String grantedResumeMsg(boolean canInstallNow, String currentMsg, String allowHint, String downloadedMsg) {
        if (!canInstallNow) return null;
        if (currentMsg == null || allowHint == null || !currentMsg.equals(allowHint)) return null;
        return downloadedMsg;
    }

    /** 字节数给人看：512 B / 310 KB / 1.5 MB */
    static String formatSize(long bytes) {
        if (bytes < 0) return "-";
        if (bytes < 1024) return bytes + " B";
        if (bytes < 1024L * 1024L) return String.format(Locale.US, "%.0f KB", bytes / 1024.0);
        return String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0));
    }
}
