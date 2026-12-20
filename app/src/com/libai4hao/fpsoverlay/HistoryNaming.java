package com.libai4hao.fpsoverlay;

/** 历史文件名约定（1.8.5 从 HistorySource 抽出的纯函数，SettingsRepository 与 HistorySource 共用） */
final class HistoryNaming {

    private HistoryNaming() { }

    /** fps-YYYYMMDD.csv / fps-YYYYMMDD-2.csv / fps-YYYYMMDD-v1.csv → YYYYMMDD；不是历史文件返回 null */
    static String dateOf(String name) {
        if (name == null || !name.startsWith("fps-") || !name.endsWith(".csv")) return null;
        if (name.length() < 12) return null;
        String d = name.substring(4, 12);
        for (int i = 0; i < d.length(); i++) {
            if (d.charAt(i) < '0' || d.charAt(i) > '9') return null;
        }
        return d;
    }
}