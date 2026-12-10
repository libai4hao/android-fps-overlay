# 从滑动窗口里算帧间隔 / 上屏延迟的 P95。
#
# 用法：awk -f frame_pct.awk < 窗口文件
# 窗口文件每行：<图层id> <present2present 直方图> <desired2present 直方图>
#   直方图是 timestats 的累计值，稀疏编码成 `16:2692,33:22437`（单位 ms，只含非零桶）。
# 输出：`<帧间隔 P95> <上屏延迟 P95>`，单位 ms；算不出来时输出 `- -`，完全不可用时无输出。
#
# 为什么必须差分：timestats 的直方图是自统计开始起的累计值，直接读会得到"从开机到现在的
# 分布"，看不出这一局的变化。窗口首末两拍相减，才是这 10 秒内真实落下的帧。
#
# 为什么不用 1 秒窗口：1 秒只有 30–120 帧，除以 100 选第 95 帧，抖动一帧就差一个桶；
# 10 秒窗口有几百到上千帧，P95 才稳定。

BEGIN { P = 95; MIN_FRAMES = 20 }

function parse_hist(s, arr,   n, i, kv) {
    n = split(s, kv, ",")
    for (i = 1; i <= n; i++) {
        split(kv[i], x, ":")
        if (x[2] + 0 > 0) arr[x[1] + 0] = x[2] + 0
    }
}

function pct(first, last,   fa, la, k, d, tot, keys, nk, i, j, t) {
    if (first == "-" || last == "-" || first == "" || last == "") return "-"
    parse_hist(first, fa)
    parse_hist(last, la)

    tot = 0
    nk = 0
    for (k in la) {
        d = la[k] - ((k in fa) ? fa[k] : 0)
        # 负数说明计数器被 -clear 重置过，首末两拍不是同一条累计曲线
        if (d < 0) return "-"
        if (d > 0) { keys[nk++] = k + 0; tot += d }
    }
    # 只遍历末拍会漏掉"整桶消失"：直方图是稀疏编码，计数器重置后首拍有的桶可能一条都不剩，
    # 末拍根本不会出现这个键。那样旧桶的消失被当成"没发生过"，新桶的累计值被当成整段增量，
    # 算出来的 P95 完全不对（首拍 16ms/33ms 各 100 多帧、末拍只剩 50ms 桶，会得出 50 而不是无效）。
    # 所以按两份直方图键的并集判：存在首拍有、末拍没有的桶，就不是同一条累计曲线。
    for (k in fa) {
        if (k in la) continue
        if (fa[k] + 0 > 0) return "-"
    }
    # 窗口内帧太少（换了图层、刚重启、长时间卡死），百分位没有意义
    if (tot < MIN_FRAMES) return "-"

    # 桶最多 80 个，插入排序按毫秒升序；桶边界本身就有 1ms 精度，够用
    for (i = 1; i < nk; i++) {
        t = keys[i]
        j = i - 1
        while (j >= 0 && keys[j] > t) { keys[j + 1] = keys[j]; j-- }
        keys[j + 1] = t
    }

    cum = 0
    for (i = 0; i < nk; i++) {
        k = keys[i]
        cum += la[k] - ((k in fa) ? fa[k] : 0)
        if (cum * 100 >= tot * P) return k
    }
    return keys[nk - 1]
}

{
    n++
    if (n == 1) { fid = $1; f_p2p = $2; f_d2p = $3 }
    lid = $1; l_p2p = $2; l_d2p = $3
}

END {
    # 少于 3 拍时窗口太短；窗口内换过图层时两次直方图不是同一条曲线
    if (n < 3 || fid != lid) exit 0
    print pct(f_p2p, l_p2p), pct(f_d2p, l_d2p)
}
