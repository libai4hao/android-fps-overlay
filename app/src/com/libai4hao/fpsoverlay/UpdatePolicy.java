package com.libai4hao.fpsoverlay;

import java.security.MessageDigest;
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

    /** 字节数给人看：512 B / 310 KB / 1.5 MB */
    static String formatSize(long bytes) {
        if (bytes < 0) return "-";
        if (bytes < 1024) return bytes + " B";
        if (bytes < 1024L * 1024L) return String.format(Locale.US, "%.0f KB", bytes / 1024.0);
        return String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0));
    }
}