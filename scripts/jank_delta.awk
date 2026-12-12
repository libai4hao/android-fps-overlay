# 算"这一秒"的卡顿帧数：先对相邻两拍的 present2present 累计直方图求差，再对这个增量套阈值。
#
# 用法：awk -v id=<图层id> -f jank_delta.awk < $HIST（每行 "<图层id> <p2p 稀疏串> <d2p 稀疏串>"，
#        最后一行是本拍，前面是最多 HIST_MAX 拍的窗口；文件由 fpsd.sh 维护，换层时会清空）
# 输出：<卡顿帧> <这一秒新增帧数> <基准帧周期ms>；无法判定时输出 `-`。
#
# 为什么不能像 1.7.6–1.7.8 那样"用累计直方图套阈值、再按拍相减"：
# 阈值取 1.5 × 实际帧周期，而帧周期是从累计 averageFPS 推的，累计均值一直在漂。
# 阈值跨过某个桶的边界时，这个桶里**整局历史帧**会一次性算进或踢出卡顿，
# 两拍相减就凭空冒出一大坨卡顿（30fps 锁帧场景实测：29.9→30.1 那一拍报 40 帧，
# 133% 卡顿，实际一帧没卡）。正确做法是先差后套：先得到这一秒新增的分布，再判谁超阈值。
#
# 基准取"这一秒自己的中位数"而不是 10 秒窗口的中位数：窗口里混着 120Hz 和 60Hz 两段时，
# 换成 60Hz 的那一秒会把所有 16ms 帧都判成卡顿。只有这一秒帧数太少（< 3）时，才退回
# 用整个窗口的中位数估一个。阈值仍是 1.5 × 基准。
#
# 帧数太少、直方图缺失、换层（首尾 id 不同）、计数被 -clear 重置（增量为负）时输出 `-`：
# 未知就是未知，不能用 0 冒充"确实没卡"。

BEGIN {
    n = 0
}

{
    sub(/\r$/, "")
    if (NF < 2) next
    if (id != "" && $1 != id) next
    n++
    lids[n] = $1
    m = split($2, parts, ",")
    for (i = 1; i <= m; i++) {
        if (split(parts[i], kv, ":") < 2) continue
        b = kv[1] + 0
        cnt[n, b] = kv[2] + 0
        bucket[b] = 1
    }
}

# 加权中位数：按桶值升序累加，越过半数就给这个桶
function wmedian(arr, tot,   m, keys, i, j, t, acc, b) {
    m = 0
    for (b in arr) if (arr[b] + 0 > 0) keys[m++] = b + 0
    for (i = 1; i < m; i++) {
        t = keys[i]
        j = i - 1
        while (j >= 0 && keys[j] + 0 > t) { keys[j + 1] = keys[j]; j-- }
        keys[j + 1] = t
    }
    acc = 0
    for (i = 0; i < m; i++) {
        acc += arr[keys[i]] + 0
        if (acc * 2 >= tot) return keys[i] + 0
    }
    return 0
}

END {
    if (n < 2) { print "-"; exit }
    if (lids[n] != lids[n - 1]) { print "-"; exit }

    cur = 0; now = 0; win = 0; neg = 0
    for (b in bucket) {
        c = ((n, b) in cnt ? cnt[n, b] : 0)
        p = ((n - 1, b) in cnt ? cnt[n - 1, b] : 0)
        f = ((1, b) in cnt ? cnt[1, b] : 0)
        d = c - p
        if (d < 0) { neg = 1; d = 0 }
        w = c - f
        if (w < 0) w = 0
        dnow[b] = d
        dwin[b] = w
        cur += c
        now += d
        win += w
    }
    if (neg || cur <= 0) { print "-"; exit }

    # 这一秒自己的分布估基准；帧数太少时退回窗口分布
    base = 0
    if (now >= 3) base = wmedian(dnow, now)
    else if (win >= 3) base = wmedian(dwin, win)
    if (base <= 0) { print "-"; exit }

    thr = 1.5 * base
    j = 0
    for (b in dnow) if (b + 0 > thr) j += dnow[b] + 0
    printf "%d %d %.1f\n", j, now, base
}
