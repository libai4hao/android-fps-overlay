package com.libai4hao.fpsoverlay;

import java.util.ArrayList;
import java.util.List;

/**
 * 历史目录的纯选择逻辑：#9 把 {@link HistorySource} 里"哪些文件算这段区间、单文件读多少行、
 * 同一天的文件怎么凑成一组"这几件纯判断抽出来，好让占用风险最高的读历史分片在普通 JVM 上单测
 * （HistorySource 自身 import android.*，进不了 tests/java 白名单）。
 *
 * 不 import android.*，纯字符串/列表运算。
 */
final class HistorySelect {

    /** 单文件行数保护：一天最多 86400 行，读到这个数说明文件不对，别把内存吃光（与 HistorySource 同步） */
    static final int MAX_LINES_PER_FILE = 40000;

    private HistorySelect() { }

    /** 文件名日期是否落在 [from,to]（闭区间，纯 yyyyMMdd 字符串比较；date 为空视为不选） */
    static boolean inRange(String date, String from, String to) {
        if (date == null) return false;
        return date.compareTo(from) >= 0 && date.compareTo(to) <= 0;
    }

    /** 已读到这么多行时到达单文件上限，需要标记截断（记进 failed，界面提示"部分读取"） */
    static boolean exceedsCap(int lines) {
        return lines >= MAX_LINES_PER_FILE;
    }

    /**
     * 把已按文件名排序的历史文件名按"同一天一组"切开，丢弃不在区间或不是历史文件的项。
     * 输入顺序原样保留：同一天的 -2.csv / -v1.csv 相邻聚成一组，跨天另起一组。
     */
    static List<List<String>> groupByDate(List<String> names, String from, String to) {
        List<List<String>> groups = new ArrayList<List<String>>();
        List<String> cur = null;
        String curDate = null;
        for (String name : names) {
            String date = HistoryNaming.dateOf(name);
            if (!inRange(date, from, to)) continue;
            if (cur == null || !date.equals(curDate)) {
                cur = new ArrayList<String>();
                groups.add(cur);
                curDate = date;
            }
            cur.add(name);
        }
        return groups;
    }
}
