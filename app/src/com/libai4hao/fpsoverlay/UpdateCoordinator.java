package com.libai4hao.fpsoverlay;

/**
 * 应用内更新状态机与决策（1.8.5 从 SettingsActivity 抽出的 UpdateCoordinator）。
 * 纯 Java，不 import android.*，普通 JVM 可单测（tests/java）。
 * Activity 只保留线程/Handler/系统安装器调用；状态名、点击语义、检查结果与缓存同步
 * 的状态迁移都在这里，避免 UI 代码里散落隐式分支。
 */
final class UpdateCoordinator {

    private UpdateCoordinator() { }

    static final int IDLE = 0;
    static final int CHECKING = 1;
    static final int LATEST = 2;
    static final int FOUND = 3;
    static final int DOWNLOADING = 4;
    static final int DOWNLOADED = 5;
    static final int ERROR = 6;
    static final int BLOCKED = 7;
    static final String MSG_ALLOW_INSTALL = "请先允许「帧率浮层」安装未知应用，返回后再点安装";

    enum ClickAction { CANCEL_DOWNLOAD, START_DOWNLOAD, INSTALL, NONE, CHECK }

    static ClickAction clickAction(int state) {
        switch (state) {
            case DOWNLOADING: return ClickAction.CANCEL_DOWNLOAD;
            case FOUND: return ClickAction.START_DOWNLOAD;
            case DOWNLOADED: return ClickAction.INSTALL;
            case CHECKING: return ClickAction.NONE;
            default: return ClickAction.CHECK;
        }
    }

    static boolean canStartCheck(boolean busy, boolean installing) {
        return !busy && !installing;
    }

    static boolean canStartDownload(boolean busy, boolean installing, boolean hasRelease) {
        return !busy && !installing && hasRelease;
    }

    /** 检查 / 缓存同步后的状态迁移结果；cachedVersion 为 null 表示不改动现有缓存标记 */
    static final class Outcome {
        final int state;
        final String msg;
        final String cachedVersion;
        final boolean newerRelease;

        Outcome(int state, String msg, String cachedVersion, boolean newerRelease) {
            this.state = state;
            this.msg = msg;
            this.cachedVersion = cachedVersion;
            this.newerRelease = newerRelease;
        }
    }

    /** startCheck 后台线程拿到检查失败后的迁移：有已下载新包仍可安装，否则报错 */
    static Outcome afterCheckFailure(String err, boolean hasCached, String cached) {
        return afterCheckFailure(err, hasCached, cached, false);
    }

    /** 1.8.20：cachedBlocked 时已下载的 APK 签名校验被拒，检查失败也不能回退成可安装 */
    static Outcome afterCheckFailure(String err, boolean hasCached, String cached, boolean cachedBlocked) {
        if (hasCached && cachedBlocked) {
            return new Outcome(BLOCKED,
                    "检查失败：" + err + "；已下载的 " + cached + " 安装包签名校验未通过，不能安装", cached, false);
        }
        if (hasCached) {
            return new Outcome(DOWNLOADED, "检查失败：" + err + "；已下载的 " + cached + " 仍可安装", cached, false);
        }
        return new Outcome(ERROR, "检查失败：" + err, null, false);
    }

    /** #10：setUpdateState(CHECKING) 会覆盖 BLOCKED，必须在切状态前捕获被拒缓存标记 */
    static boolean isCachedBlocked(int state, String cur, String cached) {
        return state == BLOCKED && cached != null && cached.length() > 0 && cached.equals(cur);
    }

    /**
     * startCheck 后台线程拿到最新 Release 后的迁移：
     * 最新版比本机新 → 已下载同一版本且 APK 在 → DOWNLOADED，否则 FOUND；
     * 最新版不比本机新 → 缓存里有更新的已下载包 → DOWNLOADED，否则 LATEST。
     */
    static Outcome afterCheckSuccess(String localVersion, String latestVersion, String latestTag, long size,
                                     String cached, boolean hasCached, boolean apkCached) {
        return afterCheckSuccess(localVersion, latestVersion, latestTag, size, cached, hasCached, apkCached, false);
    }

    /** 1.8.20：cachedBlocked 标记缓存里的 APK 已被签名拒（BLOCKED），不能再被认成可安装。 */
    static Outcome afterCheckSuccess(String localVersion, String latestVersion, String latestTag, long size,
                                     String cached, boolean hasCached, boolean apkCached, boolean cachedBlocked) {
        if (UpdatePolicy.isNewer(latestVersion, localVersion)) {
            if (cachedBlocked && latestVersion.equals(cached)) {
                return new Outcome(BLOCKED,
                        "已下载的 " + latestVersion + " 安装包签名校验未通过，不能安装；请等待新的发布", cached, true);
            }
            if (latestVersion.equals(cached) && apkCached) {
                return new Outcome(DOWNLOADED,
                        "已下载 " + latestVersion + "（sha256 校验通过），点下面安装", cached, true);
            }
            return new Outcome(FOUND,
                    "发现新版本 " + latestTag + "（" + UpdatePolicy.formatSize(size) + "）", null, true);
        }
        if (hasCached) {
            return new Outcome(DOWNLOADED,
                    "已下载 " + cached + "（sha256 校验通过；最新发布 " + latestTag + "）", cached, false);
        }
        return new Outcome(LATEST,
                "已是最新版本（当前 " + localVersion + "，最新发布 " + latestTag + "）", null, false);
    }

    /**
     * 进入/回到设置页且没有后台任务时的缓存同步：
     * 有比本机新的已下载包就切到「安装」；缓存被清（或版本已追上）就退回空闲。
     * 不覆盖 FOUND（已发现比缓存更新的 Release）与 BLOCKED（签名被拦的包不能再认成可安装）；
     * DOWNLOADED 状态下若从系统授权页返回，过期的权限引导换回常规已下载提示（1.8.3）。
     */
    static Outcome afterCacheSync(int state, String cur, String cached, boolean newer, boolean canInstall,
                                  String msg) {
        String outCached = "";
        String outMsg = msg;
        int outState = state;
        if (newer) {
            outCached = cached;
            String readyMsg = "已下载 " + cached + "（sha256 校验通过），点下面安装";
            if (state == IDLE || state == LATEST || state == ERROR) {
                outState = DOWNLOADED;
                outMsg = readyMsg;
            } else if (state == DOWNLOADED) {
                String refreshed = UpdatePolicy.grantedResumeMsg(canInstall, msg, MSG_ALLOW_INSTALL, readyMsg);
                if (refreshed != null) outMsg = refreshed;
            }
        } else {
            if (state == DOWNLOADED) {
                outState = IDLE;
                outMsg = "当前版本 " + cur + "，点下面检查 GitHub 最新发布";
            }
        }
        if (outState == IDLE && (outMsg == null || outMsg.length() == 0)) {
            outMsg = "当前版本 " + (cur.length() > 0 ? cur : "未知") + "，点下面检查 GitHub 最新发布";
        }
        return new Outcome(outState, outMsg, outCached, outState == FOUND);
    }
}
