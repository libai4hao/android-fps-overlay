package com.libai4hao.fpsoverlay;

/**
 * Shizuku「免电脑启动」在系统层面的可用性规则（纯函数，不 import android.*，可在普通 JVM 上单测）。
 *
 * 真机记录（OnePlus Ace 5 / PKG110 / Android 17 / SDK 37，Shizuku 13.1.5 与 13.6.0）：
 * Android 17 收回了 shell 的 GRANT_RUNTIME_PERMISSIONS，Shizuku 自己完成不了授权；
 * 接电脑起服务端也绕不过这一限制。这不是 ShizukuBridge.start() 里改等待时间 / 清理顺序能解决的，
 * 所以 1.8.2 外审复核收口为：Android 17+ 未授权时设置页直接标明「当前系统不支持授权」，
 * 点击不再反复弹授权 / 打开 Shizuku，而是提示走电脑端 tools/start-mobile。
 */
final class ShizukuPolicy {

    /** Android 17（API 37）起系统收回 shell 的 GRANT_RUNTIME_PERMISSIONS */
    static final int AUTH_BLOCKED_SDK = 37;

    private ShizukuPolicy() { }

    /** 该 SDK 版本上 Shizuku 授权路径是否已被系统堵死（Android 17 起） */
    static boolean authBlocked(int sdkInt) {
        return sdkInt >= AUTH_BLOCKED_SDK;
    }

    /**
     * 设置页里 Shizuku 状态行的文案：Android 17+ 且未就绪（未安装 / 未运行 / 未授权）时
     * 明确标出「当前系统不支持授权」，不让用户以为反复点就能启动。
     * 已就绪（READY）不加提示——root 等路径上 Shizuku 仍可能可用，不能替用户否定。
     */
    static String stateText(String base, boolean blocked, boolean ready) {
        if (!blocked || ready) return base;
        return base + "（当前系统不支持授权）";
    }

    /**
     * Android 17+ 未就绪时点击「用 Shizuku 启动」或状态行给出的提示；
     * 返回 null 表示照常走原流程（未受堵的系统，或已就绪）。
     */
    static String clickHint(boolean blocked, boolean ready) {
        if (!blocked || ready) return null;
        return "Android 17 起系统收回了 shell 的授权权限，Shizuku 免电脑启动在这台机器上不可用；"
                + "请用电脑端 tools/start-mobile 启动采集";
    }
}