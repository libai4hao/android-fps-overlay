package com.libai4hao.fpsoverlay;

/**
 * 浮层服务生命周期/恢复策略的纯逻辑（1.8.5 外审治理）：
 * 不 import android.*，普通 JVM 可单测。Service 用它决定 addView 重试动作；
 * guard 的恢复矩阵用同一套枚举在契约测试里钉住（docs/contracts/runtime-protocol.md）。
 */
final class OverlayLifecycle {

    private OverlayLifecycle() { }

    /** addRetryTask 的下一动作：继续重试 / 无权限原地等授权 / 到上限自停 */
    enum AddAction { RETRY, WAIT_PERMISSION, STOP_SELF }

    static AddAction addAction(boolean hasOverlayPermission, int failedCount, int max) {
        if (!hasOverlayPermission) return AddAction.WAIT_PERMISSION;
        if (failedCount >= max) return AddAction.STOP_SELF;
        return AddAction.RETRY;
    }

    /** 位置命令：只有显式 off 才 stopSelf，其它（含 null）保持 START_STICKY */
    static boolean shouldShutdownOnCommand(String pos) {
        return "off".equals(pos);
    }

    /** guard 恢复到"服务在跑"时的动作预期（与 scripts/fpsd_guard.sh 分支一一对应） */
    enum GuardRecovery {
        SKIP_OFF,                    // pos=off：用户显式关闭，不拉起
        START_SERVICE_FOCUSLESS,     // 无焦点启动前台服务（对局中/冻结/失联统一走这里）
        WAIT_RETRY_GAP,              // 距上次尝试不足 SERVICE_RETRY_GAP，退避
        START_NON_GAME_RECOVERY,     // 进程不在且不在对局：先试服务，服务未导出/权限拒绝再退回 WakeActivity
        NOTHING,                     // 冻结但无读数：对局外无需动作
        STATE_UNKNOWN,               // 无 overlay.state（老版本 App）：不当作已死
        NONE,                        // 心跳新鲜：健康
        STOPPED_BY_COMMAND,          // state.stopping=1：已按命令停止
        SKIP_PERMISSION,             // 悬浮窗权限未授：拉起只会再自停
        WAIT_FOR_GAME                // 游戏不在前台：等进游戏那一拍再恢复
    }

    /**
     * @param appAlive         pidof 是否找到 App 进程
     * @param frozen           进程在但 cgroup.freeze=1
     * @param posOff           pos.txt == off
     * @param readingActive    读数新鲜且有效（guard reading_active）
     * @param stateAgeSec      overlay.state 心跳年龄（秒）；-1 表示文件缺失/读不出
     * @param stopping         overlay.state stopping=1
     * @param permissionDenied 悬浮窗权限被拒（dumpsys appops）
     * @param retryGapElapsed  距上次拉起是否已过 SERVICE_RETRY_GAP
     */
    static GuardRecovery recovery(boolean appAlive, boolean frozen, boolean posOff, boolean readingActive,
                                  int stateAgeSec, boolean stopping, boolean permissionDenied,
                                  int staleSec, boolean retryGapElapsed) {
        if (!appAlive) {
            if (posOff) return GuardRecovery.SKIP_OFF;
            if (readingActive) {
                return retryGapElapsed ? GuardRecovery.START_SERVICE_FOCUSLESS : GuardRecovery.WAIT_RETRY_GAP;
            }
            return GuardRecovery.START_NON_GAME_RECOVERY;
        }
        if (frozen) {
            if (posOff) return GuardRecovery.SKIP_OFF;
            if (!readingActive) return GuardRecovery.NOTHING;
            return retryGapElapsed ? GuardRecovery.START_SERVICE_FOCUSLESS : GuardRecovery.WAIT_RETRY_GAP;
        }
        if (posOff) return GuardRecovery.SKIP_OFF;
        if (stateAgeSec < 0) return GuardRecovery.STATE_UNKNOWN;
        if (stateAgeSec <= staleSec) return GuardRecovery.NONE;
        if (stopping) return GuardRecovery.STOPPED_BY_COMMAND;
        if (permissionDenied) return GuardRecovery.SKIP_PERMISSION;
        if (!readingActive) return GuardRecovery.WAIT_FOR_GAME;
        if (!retryGapElapsed) return GuardRecovery.WAIT_RETRY_GAP;
        return GuardRecovery.START_SERVICE_FOCUSLESS;
    }
}
