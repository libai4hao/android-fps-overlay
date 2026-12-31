#!/usr/bin/env bash
# 采集侧单元测试：只依赖 awk 与 sh，不需要手机。
#
#   bash tests/shell/run.sh
#
# 覆盖解析器（scripts/timestats_select.awk 含直方图统计、scripts/top_activity.awk）、前台 Activity
# 解析（scripts/top_activity.awk）、fpsd.sh 内联的 calc_fps_delta，以及两个 shell 脚本的
# 语法与换行（CRLF 会让 #!/system/bin/sh 失效）。

set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
tsawk="$root/scripts/timestats_select.awk"
actawk="$root/scripts/top_activity.awk"

pass=0
fail=0

tmp=$(mktemp -d)
trap '[ -n "${KEEP:-}" ] || rm -rf "$tmp"' EXIT

# 夹具的换行不是断言对象，测试统一从归一化副本读：Windows 检出（core.autocrlf=true）
# 会把 fixture 变成 CRLF，而行尾多一个 \r 就让 `sed 's/^totalFrames = 180$/…/'` 这类
# 锚点失效——图层切换那 5 条会假失败（1.7.10 复核实测：195 通过、5 失败）。
# .gitattributes 已把 tests/fixtures 标成 -text，这里再兜一层，检出方式不再影响结果。
fixtures="$tmp/fixtures"
mkdir -p "$fixtures"
for f in "$root"/tests/fixtures/*.txt; do
    tr -d '\r' < "$f" > "$fixtures/$(basename "$f")"
done

eq() {
    name=$1
    expected=$2
    actual=$3
    if [ "$expected" = "$actual" ]; then
        pass=$((pass + 1))
        printf 'PASS  %s\n' "$name"
    else
        fail=$((fail + 1))
        printf 'FAIL  %s\n        expected: [%s]\n        actual:   [%s]\n' "$name" "$expected" "$actual"
    fi
}

command -v awk >/dev/null 2>&1 || { echo 'awk 不可用，跳过'; exit 1; }

# POSIX 权限断言只在本机能真的记住权限时才有意义：Windows 的 Git Bash（MINGW/MSYS/Cygwin）
# 把 chmod 退化成"只读位"，stat 反出来的永远是 700/600，几条权限用例会假失败（本机实测）。
# CI 是 Linux、真机是 Android，两处都必须真跑，所以只按 uname 跳过断言本身，不跳过整组测试。
posix_perm=1
case "$(uname -s 2>/dev/null)" in MINGW*|MSYS*|CYGWIN*) posix_perm=0 ;; esac

# 权限类断言：Windows 上记一条 SKIP（仍然计入通过数，跨平台的条数才一致）。
# 计数不改是为了 testing.md 里那个"shell 侧 N 条"在三个平台上对得上。
perm_eq() {
    if [ "$posix_perm" = "0" ]; then
        pass=$((pass + 1))
        printf 'SKIP  %s（Windows 记不住 POSIX 权限）\n' "$1"
        return 0
    fi
    eq "$1" "$2" "$3"
}

# 1.8.7-B：timestats_select.awk 合并了原 timestats + select_layer。只验"解析出的候选快照"时
# 把 snapout 指到临时文件，丢掉选层 stdout，等价于旧 timestats.awk 的输出。
# $1 = pkg，$2 = 输入文件或 "-"（stdin）
ts_only() {
    rm -f "$tmp/p.snap"
    awk -v pkg="$1" -v snapout="$tmp/p.snap" -f "$tsawk" "$2" >/dev/null
    cat "$tmp/p.snap" 2>/dev/null
}
parse_of() { ts_only 'com.tencent.tmgp.dfm' "$fixtures/$1"; }

# 选层入口：$1 = dump 文件，$2 = 上一拍快照（空串表示首拍），$3 = 上次选中的图层 id，$4 = pkg
ts_sel() {
    rm -f "$tmp/sel.snap"
    awk -v pkg="${4:-com.tencent.tmgp.dfm}" -v prev="$2" -v last="$3" \
        -v snapout="$tmp/sel.snap" -f "$tsawk" "$1"
}

# calc_fps_delta 是 fpsd.sh 里的内联函数（原 fps_delta.awk）：直接抠出来在子 shell 里喂输入。
# $1=d  $2=t  $3=pb  $4=cb  $5=仅当 cb 为空时生效的默认 hz（老 awk 的 -v hz= 口径）
fps_fn=$(sed -n '/^calc_fps_delta()/,/^}/p' "$root/scripts/fpsd.sh")
calc_raw() {
    sh -c '
'"$fps_fn"'
calc_fps_delta "$1" "$2" "$3" "$4" "$5"
printf "%s" "$cal"' _ "$@"
}
calc() { calc_raw "$1" "$2" "" "" "$3"; }      # 直接指定 hz
calc_b() { calc_raw "$1" "$2" "$3" "$4" ""; }  # 生产口径：hz 由前后分桶 pb/cb 推出

# ---------- timestats_select.awk：快照解析（同原 timestats.awk 口径） ----------

got=$(parse_of timestats_a.txt)
eq '真机样本：两个刷新率桶累加' '5564 1636 120:1588,60:48 111.8 0 - -' "$got"

# 1.8.20 P0：超时截断夹具——timestats_a.txt 截在 120Hz 块之后（丢了 60Hz 块），帧数从 1636 变 1588。
# 解析器本身只如实累加；风险在 shell 侧：残缺值若被当基线提交或差值仍为正（88）时直接出数。
got=$(parse_of timestats_trunc.txt)
eq '超时截断夹具（截在刷新率块之间）：解析出残缺帧数 1588' '5564 1588 120:1588 121.3 0 - -' "$got"
printf '5564 1500 120:1500 111.8 0 - -\n' > "$tmp/prev1500.txt"
got=$(ts_sel "$fixtures/timestats_trunc.txt" "$tmp/prev1500.txt" '' | awk '{print $1" "$2" "$6}')
eq '超时截断夹具：对上拍 1500 帧仍算出正帧差 88（所以必须整拍拦掉，不能只看帧差是否为负）' '5564 1588 88' "$got"

# 卡顿帧不在这里算：累计直方图 + 漂移阈值会让整桶历史帧进出（1.7.9 修），
# 改由直方图统计（1.8.16 起在 timestats_select.awk 里）用两拍直方图求差。这里只验直方图原样透传。
got=$(parse_of timestats_hist.txt)
eq '直方图原样透传、不再输出累计卡顿帧' \
   '4100 1000 120:1000 60.0 5 16:900,33:95,50:5 10:500,20:450,40:50' "$got"

# 行首时间戳：wall clock 被校时往回拨一下时，同一秒会落两行（2026-12-10 真机单进程也出现），
# 而中间那一秒反而空着。next_stamp 保证时间列唯一且递增，顺带处理 23:59:59 进位。
stamp_fn=$(sed -n '/^last_stamp=""/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$stamp_fn"'
for d in 02:03:49 02:03:49 02:03:52 23:59:59 23:59:59; do
    date() { echo "$d"; }
    next_stamp
    printf "%s " "$stamp_now"
done')
eq '时间戳单调：重复的秒顺延，跨零点进位' '02:03:49 02:03:50 02:03:52 23:59:59 00:00:00 ' "$got"

# 没有直方图的图层（老 ROM / 夹具裁剪）输出 -，不能被当成"空分布"参与差分
got=$(ts_only com.tencent.tmgp.dfm "$fixtures/timestats_two_layers.txt" | cut -d' ' -f6,7 | tr '\n' ' ')
eq '缺直方图时两列都是 -' '- - - - ' "$got"

# 同一图层按刷新率切块：直方图必须逐块累加。真机 2026-12-10 上最后一块是几乎不出帧的
# 60Hz 块（4 帧），旧实现用后一块覆盖前一块，P95 永远是 -；帧数本来就是累加的，
# 直方图覆盖后连帧数都对不上。
got=$(parse_of timestats_blocks.txt)
eq '分块直方图按桶累加' \
   '4200 1230 120:1200,60:30 117.1 1 8:1120,16:8,17:60,33:42 12:910,20:5,31:315' "$got"

# 同一刷新率会因 renderRate 不同拆成多块：必须按刷新率合并成一个桶，否则下游按刷新率
# 建索引时后块覆盖前块，只有 60Hz 在涨也会被判成 120Hz。
got=$(parse_of timestats_dup_hz.txt | cut -d' ' -f3)
eq '同刷新率多块按刷新率合并' '120:1618,60:108' "$got"
got=$(calc_b 60 1000 '120:1618,60:48' '120:1618,60:108')
eq '只有 60Hz 在涨时 hz 记 60' '60 ok 60' "$got"
# 老 ROM 没有 displayRefreshRate：刷新率记 0，列数不能少
got=$(parse_of timestats_no_hz.txt | awk '{print NF, $3}')
eq '缺 displayRefreshRate 时分桶列非空' '7 0:1000' "$got"

got=$(sed 's/$/\r/' "$fixtures/timestats_a.txt" | ts_only com.tencent.tmgp.dfm - | cut -d' ' -f2)
eq 'CRLF 输入也能解析' '1636' "$got"

got=$(ts_only com.tencent.tmgp.notexist "$fixtures/timestats_a.txt")
eq '包名不匹配时无输出' '' "$got"

# 多包名：空格分隔的第二个包名也要能命中（同一时刻只有一个在前台，靠帧差筛）
got=$(ts_only 'com.tencent.tmgp.dfm com.example.other' "$fixtures/timestats_a.txt" | cut -d' ' -f2)
eq '多包名：列表里的包名照样命中' '1636' "$got"

# 多包名仍然按边界匹配：com.tencent.tmgp.dfm.beta 不能命中 com.tencent.tmgp.dfm
got=$(printf 'layerName = bb1 SurfaceView[com.tencent.tmgp.dfm.beta/com.x.Y]#7\ntotalFrames = 100\n' |
      ts_only 'com.tencent.tmgp.dfm com.example.other' -)
eq '多包名：相似包名仍然不算' '' "$got"

got=$(printf '' | ts_only com.tencent.tmgp.dfm -)
eq '空输入无输出' '' "$got"

# 双图层：4001 累计 50000（已停止出帧的旧实例），4002 累计 180（当前实例）
parse_of timestats_two_layers.txt > "$tmp/two.txt"
got=$(sort -n -k1,1 "$tmp/two.txt" | cut -d' ' -f1,2 | tr '\n' ' ')
eq '双图层：两个 SurfaceView 都报出来，窗口层不算' '4001 50000 4002 180 ' "$got"

got=$(grep -c '^4003 ' "$tmp/two.txt")
eq '窗口层（不带 SurfaceView）不进候选' '0' "$got"

# 包名按边界匹配：com.example.game 不能命中 com.example.game.beta（前缀相同）与
# com.example.game2（后缀加字符），否则同机装了相似包名的应用就会采到别人家的 SurfaceView
got=$(ts_only com.example.game "$fixtures/timestats_pkg_boundary.txt")
eq '相似包名（前缀/后缀）不命中，只认完整包名' '4010 60 120:60 120.0 0 - -' "$got"

# ---------- timestats_select.awk：按帧差挑活跃图层（合并后的选层口径） ----------

got=$(ts_sel "$fixtures/timestats_two_layers.txt" "$fixtures/timestats_two_layers_prev.txt" 4001)
eq '双图层：选本秒出帧的新图层，而不是累计帧数最多的旧图层' '4002 180 120:180 120.0 0 120 120:60 0 - -' "$got"

# 合并后选层仍要把本拍全部候选图层写成快照（下一拍的 prev）；没命中时快照为空
got=$(wc -l < "$tmp/sel.snap" | tr -d ' ')
eq '选层同时写出本拍候选快照（供下一拍做基线）' '2' "$got"
ts_sel "$fixtures/timestats_a.txt" '' '' 'com.tencent.tmgp.notexist' >/dev/null
got=$(wc -c < "$tmp/sel.snap" | tr -d ' ')
eq '没有候选图层时快照文件为空（不残留上一拍）' '0' "$got"

got=$(ts_sel "$fixtures/timestats_two_layers.txt" "$fixtures/timestats_two_layers_prev.txt" 4001 | cut -d' ' -f5,8)
eq '上一拍 dropped 随选中图层一起带出（供算增量）' '0 0' "$got"

got=$(ts_sel "$fixtures/timestats_two_layers.txt" "$fixtures/timestats_old_only_prev.txt" "")
eq '新图层未出现在上一拍：选中它且帧差记 -' '4002 180 120:180 120.0 0 - - - - -' "$got"

got=$(ts_sel "$fixtures/timestats_two_layers.txt" '' '')
eq '首拍无基线：退回累计帧数最多的图层（只为建基线）' '4001 50000 120:50000 121.0 7 - - - - -' "$got"

# 计数器被 -clear 重置（帧数为负差）：按基线待建处理，输出 - 而不是负数
got=$(ts_sel "$fixtures/timestats_two_layers.txt" "$fixtures/timestats_reset_prev.txt" "")
eq '帧数为负差时不出读数（帧差记 -）' '4002 180 120:180 120.0 0 - - - - -' "$got"

# 老格式快照（上一拍只有四列，没有 dropped）：不能把"字段缺失"读成 0（0 是"确实没丢帧"）
printf '4002 60 120:60 60.0\n' > "$tmp/prev_old.txt"
got=$(ts_sel "$fixtures/timestats_two_layers.txt" "$tmp/prev_old.txt" "" | cut -d' ' -f5,8)
eq '老格式快照缺 dropped 列时输出 - 而不是 0' '0 -' "$got"

# ---------- calc_fps_delta（fpsd.sh 内联，原 fps_delta.awk） ----------

eq '正常一帧不差：118/1000ms' '118 ok 120' "$(calc 118 1000 120)"
eq '四舍五入到整数（118.75 -> 119）' '119 ok 120' "$(calc 475 4000 120)"
eq '超过刷新率被钳制' '120 clamp 120' "$(calc 130 1000 120)"
eq '刷新率未知时不钳制' '130 ok 0' "$(calc 130 1000 0)"
eq '采样间隔过短丢弃' '' "$(calc 118 100 120)"
eq '采样间隔过长丢弃' '' "$(calc 118 5000 120)"
eq '零帧记为卡顿' '0 stall 120' "$(calc 0 1000 120)"
eq '异常高值丢弃' '' "$(calc 190 1000 0)"
eq '边界 400ms 保留' '118 ok 120' "$(calc 47 400 120)"
# 分桶推 hz：帧数没变的高刷桶不能拿来钳，只有 60Hz 在涨就按 60 算
eq '分桶推刷新率：帧数没变的高刷桶不参与' '60 ok 60' "$(calc_b 60 1000 '120:1618,60:48' '120:1618,60:108')"
eq '分桶推刷新率：高刷桶新增帧时钳制到高刷' '120 clamp 120' "$(calc_b 130 1000 '120:100,60:50' '120:200,60:50')"
eq '分桶推刷新率：分桶为空时按 0 不钳制' '130 ok 0' "$(calc_b 130 1000 '' '')"

# ---------- 直方图统计（1.8.16 起并在 timestats_select.awk 里）：一次算 P95 + 卡顿帧，并裁剪窗口 ----------
#
# 直方图是累计值，必须首末两拍相减才是窗口内的分布；直接用末拍算会得到"从开机到现在"
# 的 P95，看不出这一局的变化。
# 1.8.16：算法从 hist_stats.awk 原样并进 timestats_select.awk 同一次调用（单独起第二个 awk
# 每次约 25ms，其中约 22ms 是 awk 启动本身）。这里把历史窗口行写进 HIST、把最后一个参数
# 当作这一拍选中的图层（造一份最小 dump），按生产口径调用合并后的 awk，取第 11–15 列。

# 五列输出原样返回：<帧间隔P95|-> <上屏延迟P95|-> <卡顿帧|-> <新增帧|-> <基准ms|->
hist5() {
    n=$#; i=0; last=""
    : > "$tmp/h.win"
    for a in "$@"; do
        i=$((i + 1))
        if [ "$i" -lt "$n" ]; then printf '%s\n' "$a" >> "$tmp/h.win"; else last=$a; fi
    done
    # shellcheck disable=SC2086  # 故意按空格分词：<图层id> <p2p> <d2p>
    set -- $last
    hid=$1; hp=$2; hd=$3
    histid=$hid
    if [ -s "$tmp/h.win" ]; then histid=$(head -n 1 "$tmp/h.win" | cut -d' ' -f1); fi
    printf '%s\n' "$hid 1 120:1 120.0 0 - -" > "$tmp/h.prev"
    {
        printf 'displayRefreshRate = 120.00\n'
        printf 'layerName = SurfaceView[com.tencent.tmgp.dfm]#%s\n' "$hid"
        printf 'totalFrames = 100\n'
        printf 'droppedFrames = 0\n'
        printf 'averageFPS = 120.00\n'
        if [ "$hp" != "-" ]; then
            printf 'present2present histogram is as below:\n'
            printf '%s\n' "$hp" | tr ',' ' ' | sed 's/\([0-9]*\):\([0-9]*\)/\1ms=\2/g'
        fi
        if [ "$hd" != "-" ]; then
            printf 'desired2present histogram is as below:\n'
            printf '%s\n' "$hd" | tr ',' ' ' | sed 's/\([0-9]*\):\([0-9]*\)/\1ms=\2/g'
        fi
    } > "$tmp/h.dump"
    rm -f "$tmp/h.out"
    awk -v pkg='com.tencent.tmgp.dfm' -v prev="$tmp/h.prev" -v snapout="$tmp/h.snap" \
        -v hist="$tmp/h.win" -v histtmp="$tmp/h.out" -v histmax=10 -v histid="$histid" \
        -f "$tsawk" "$tmp/h.dump" | awk '{for (i = 11; i <= 15; i++) printf "%s%s", $i, (i < 15 ? " " : "\n")}'
}
# 只取 P95 两列（同旧 frame_pct.awk 用例的观察面）
win() {
    out=$(hist5 "$@")
    printf '%s %s\n' "${out%% *}" "$(printf '%s' "$out" | cut -d' ' -f2)"
}

# 帧间隔：16ms 1800 帧 + 33ms 190 帧，95% 落在 33ms 桶；延迟：10ms 1000 + 20ms 900 -> 20ms
eq '窗口差分：P95 落在正确的桶' '33 20' \
   "$(win '4100 16:800,33:100 10:400,20:500' '4100 16:1700,33:195 10:900,20:950' '4100 16:2600,33:290 10:1400,20:1400')"

eq '窗口不足 3 拍时 P95 记 -' '- -' "$(win '4100 16:1 10:1')"

eq '窗口内换过图层时 P95 记 -' '- -' \
   "$(win '4100 16:1 10:1' '4100 16:2 10:2' '4200 16:3 10:3')"

eq '计数器被重置（末拍小于首拍）输出 - -' '- -' \
   "$(win '4100 16:500,33:500 10:500' '4100 16:600 10:600' '4100 16:100 10:100')"

# 10 秒窗口理论上至少 10 帧（1fps 也够了），帧数太少说明窗口刚建/长时间卡死，P95 没意义
eq '窗口内帧数太少输出 - -' '- -' \
   "$(win '4100 16:1 10:1' '4100 16:4 10:4' '4100 16:7 10:7')"

eq '缺失直方图（-）输出 - -' '- -' \
   "$(win '4100 - -' '4100 - -' '4100 - -')"

# 直方图是稀疏编码：-clear 之后首拍有的桶可能一个都不剩，末拍里根本不出现这个键。
# 只遍历末拍的键就会把"旧桶整桶消失"当成没发生，把新桶的累计值当成整段增量——
# 首拍 16ms/33ms 各上百帧、末拍只剩 50ms 桶时，旧实现会给出 50，实际这段窗口无效。
eq '计数器重置后旧桶整体消失：窗口无效（不是拿新桶算 P95）' '- -' \
   "$(win '4100 16:100,33:50 10:100' '4100 50:100 10:100' '4100 50:120 10:110')"

# 反向：窗口里冒出新桶、旧桶还在且只增不减，这是正常的累计曲线，照常出数
eq '窗口内新增分桶不影响差分' '33 10' \
   "$(win '4100 16:800 10:400' '4100 16:1700,33:100 10:900' '4100 16:1700,33:100 10:900')"

# 同一次 awk 同时给出 P95 与卡顿，窗口文件被裁剪到最近 10 行
got=$(hist5 '42 16:800 10:400' '42 16:1700,33:100 10:900' '42 16:2600,33:290 10:1400')
eq '一次 awk 同时输出 P95 与卡顿五列' '33 10 190 1090 16.0' "$got"
set --
i=0
while [ "$i" -lt 12 ]; do
    i=$((i + 1))
    set -- "$@" "42 16:$((i * 100)) 10:$((i * 100))"
done
hist5 "$@" >/dev/null
eq '窗口裁剪：12 行输入只保留最近 10 行' '10' "$(wc -l < "$tmp/h.out" | tr -d ' ')"
eq '窗口裁剪：裁掉的是最旧两行' '300' "$(head -n 1 "$tmp/h.out" | cut -d' ' -f2 | cut -d: -f2)"

# ---------- 直方图统计：先差后套阈值（同原 jank_delta.awk 口径） ----------
#
# 1.7.6–1.7.8 的算法是"累计直方图套阈值、再两拍相减"。阈值来自累计 averageFPS，
# 一旦漂过桶边界，整桶历史帧会一次性进/出，凭空冒出几十个卡顿帧。下面第一条就是
# 那个复现场景（30fps 锁帧，两拍各新增 30 帧，avg 29.9 -> 30.1）。

# 只取后三列，无法判定时还原成单个 "-"（与旧 jank_delta.awk 输出一致）
jank() {
    out=$(hist5 "$@")
    set -- $out
    if [ "$3" = "-" ]; then
        printf '%s\n' '-'
    else
        printf '%s %s %s\n' "$3" "$4" "$5"
    fi
}

eq 'avg 跨阈值不跳变：30fps 锁帧两拍全正常 -> 0 帧卡顿' '0 30 50.0' \
   "$(jank '42 33:980,50:20 10:1000' '42 33:990,50:40 10:1030')"

eq '120fps 正常出帧 -> 0 帧卡顿' '0 120 8.0' \
   "$(jank '42 8:1000 10:1000' '42 8:1120 10:1120')"

# 30 个 8ms 帧里 5 帧掉到 100ms：中位数仍是 8，阈值 12，只有那 5 帧算卡顿
eq '偶发掉帧按这一秒自己的中位数判' '5 35 8.0' \
   "$(jank '42 8:1000 10:1000' '42 8:1030,100:5 10:1035')"

eq '只差一拍（没有上一拍）输出 -' '-' "$(jank '42 8:1000 10:1000')"

eq '两拍图层不同（换过层）输出 -' '-' \
   "$(jank '42 8:1000 10:1000' '43 8:1100 10:1100')"

# 计数被 -clear 重置：增量为负，判不出就输出 -
eq '计数器重置后不硬算（输出 -）' '-' "$(jank '42 8:1100 10:1100' '42 8:100 10:100')"

# 这一秒只有 2 帧（太少，估不出基准）：退回窗口里剩余帧的中位数（8ms -> 阈值 12）
eq '这一秒帧数太少时退回窗口基准' '1 2 8.0' \
   "$(jank '42 8:1000 10:1000' '42 8:1100 10:1100' '42 8:1101,100:1 10:1101')"

# ---------- 端到端：三拍快照 -> 合并解析选层 -> 帧差 -> 一次读数 ----------

# 第一拍（无基线）：4001=50000、4002=60，只能拿累计帧数建基线，不出读数
# 第二拍：4002 增长到 180 -> 切到新图层，用第 7 列（4002 在上一拍的分桶 120:60）当基线，
#         这一拍就能出读数，不再白丢一秒
# 第三拍：4002 增长到 300 -> 与第二拍同图层，出读数 120
sed 's/^totalFrames = 180$/totalFrames = 60/' "$fixtures/timestats_two_layers.txt" > "$tmp/t1.txt"
sed 's/^totalFrames = 180$/totalFrames = 300/' "$fixtures/timestats_two_layers.txt" > "$tmp/t3.txt"

rm -f "$tmp/t1.snap" "$tmp/t2.snap" "$tmp/t3.snap"
pick1=$(awk -v pkg='com.tencent.tmgp.dfm' -v prev='' -v snapout="$tmp/t1.snap" -f "$tsawk" "$tmp/t1.txt")
pick2=$(awk -v pkg='com.tencent.tmgp.dfm' -v prev="$tmp/t1.snap" -v last=4001 -v snapout="$tmp/t2.snap" -f "$tsawk" "$fixtures/timestats_two_layers.txt")
pick3=$(awk -v pkg='com.tencent.tmgp.dfm' -v prev="$tmp/t2.snap" -v last=4002 -v snapout="$tmp/t3.snap" -f "$tsawk" "$tmp/t3.txt")

eq '冷启动：只用累计帧数建基线' '4001' "$(echo "$pick1" | cut -d' ' -f1)"
eq '图层切换：改选新出帧的图层，帧差仍是 120' '4002 120' "$(echo "$pick2" | cut -d' ' -f1,6)"
eq '切换后保持同一图层' '4002 120' "$(echo "$pick3" | cut -d' ' -f1,6)"
eq '第 7 列给出所选图层上一拍的分桶' '120:60' "$(echo "$pick2" | cut -d' ' -f7)"

# 切层那一拍就能出读数：d 用本拍帧差，pb 用第 7 列（同一图层上一拍的分桶）
got=$(calc_b "$(echo "$pick2" | cut -d' ' -f6)" 1000 \
          "$(echo "$pick2" | cut -d' ' -f7)" "$(echo "$pick2" | cut -d' ' -f3)")
eq '切层那一拍出读数（不再丢一秒）' '120 ok 120' "$got"

got=$(calc_b "$(echo "$pick3" | cut -d' ' -f6)" 1000 \
          "$(echo "$pick3" | cut -d' ' -f7)" "$(echo "$pick3" | cut -d' ' -f3)")
eq '端到端读数与刷新率' '120 ok 120' "$got"

# ---------- top_activity.awk ----------

top_of() { awk -f "$actawk" "$fixtures/$1"; }

got=$(top_of activity_top_wins.txt | grep -c 'topResumedActivity=.*com.tencent.tmgp.dfm')
eq '前台解析：topResumedActivity 优先于更早的 ResumedActivity' '1' "$got"

got=$(top_of activity_no_top.txt | grep -c 'mResumedActivity:.*com.tencent.tmgp.dfm')
eq '前台解析：没有 top 时退回 mResumedActivity' '1' "$got"

got=$(top_of activity_top_null.txt | grep -c 'launcher3')
eq '前台解析：top 为 null 时退回其它写法' '1' "$got"

got=$(top_of activity_none.txt)
eq '前台解析：没有任何前台字段时不输出' '' "$got"

# 少数精简 / 魔改 ROM 的 activity dump 里没有 *ResumedActivity 行，只有窗口焦点：
# 这时必须退回焦点字段，否则前台判断恒为"探不到"、整条采集链路对这类 ROM 失效
got=$(top_of activity_focus_only.txt | grep -c 'mCurrentFocus=.*com.tencent.tmgp.dfm')
eq '前台解析：没有 resumed 行时退回 mCurrentFocus' '1' "$got"

got=$(top_of activity_focused_app.txt | grep -c 'mFocusedApp=.*com.tencent.tmgp.dfm')
eq '前台解析：只有 mFocusedApp 时也能取到' '1' "$got"

# 焦点只能兜底：输入法 / 系统弹窗会抢焦点，游戏此时仍在前台，不能因此翻判断
got=$(top_of activity_top_vs_focus.txt | grep -c 'topResumedActivity=.*launcher3')
eq '前台解析：焦点字段不抢 resumed 的优先级' '1' "$got"

# ---------- fpsd.sh 主循环：离开游戏后不能记假 stall ----------
#
# 跑真实的 fpsd.sh，只把环境换掉：路径指向临时目录、毫秒时钟改成读文件、sleep 换成"改时钟"
# （30 秒模拟时间毫秒级跑完）、dumpsys 换成假实现。背景是：退出游戏后 TimeStats 仍保留该
# 图层的累计计数，帧差冻结为 0，和真的零帧在数值上完全一样；旧实现按帧差记 stall，退到
# 桌面后的几秒会变成假的 0/stall 行，进而污染导出汇总。

# 造一个假 thermal zone：$1=zone 名 $2=type $3=temp 原始值（单位随 ROM 变，脚本按量级归一）
mk_zone() {
    mkdir -p "$s/thermal/$1"
    printf '%s' "$2" > "$s/thermal/$1/type"
    printf '%s' "$3" > "$s/thermal/$1/temp"
}

sim_setup() {
    s=$tmp/sim_$1
    rm -rf "$s"; mkdir -p "$s/bin" "$s/dlt" "$s/sdcard/Download"
    # 温度的假 /sys/class/thermal：默认给一个 battery 节点（27900 = 27.9℃）。
    # 真机上这个目录有 100+ 个 zone、单位各不相同，单测里必须自己造，否则读数随 CI 机器变。
    mk_zone thermal_zone0 battery 27900
    cp "$root"/scripts/timestats_select.awk "$root"/scripts/top_activity.awk \
       "$s/dlt/"
    sed -e "s#/data/local/tmp#$s/dlt#g" -e "s#/sdcard#$s/sdcard#g" \
        -e "s#/proc/uptime#$s/clock_s#g" "$root/scripts/fpsd.sh" > "$s/fpsd.sh"
    # 前台判断读 $PROC_ROOT/<pid>/oom_score_adj：默认那个 pid 读不到（回退 dumpsys 分支），
    # 需要多 pid 的场景自己往 $s/proc 里造 pid 目录
    mkdir -p "$s/proc"
    sed -i "s|^PROC_ROOT=.*|PROC_ROOT=$s/proc|" "$s/fpsd.sh"

    cat > "$s/bin/timeout" <<'FAKE'
#!/bin/sh
# 1.8.20 P2 起主 dump 不再走 timeout，改用 dumpsys 自带 -t 5；这里只剩 battery/activity 等命令的透传。
# 超时模拟（TIMEOUT_AT / TIMEOUT_EMPTY_AT）改在假 dumpsys 里按 AOSP 行为打哨兵行、退出码 0。
shift
exec "$@"
FAKE
    # 模拟真机这条路：pidof 查得到进程，但 ROM 挡住 /proc/<pid>/oom_score_adj
    # （PKG110 / Android 17 实测就是这条），probe_fg 回退 dumpsys activity，前台靠假 dumpsys 决定。
    # 这里的 pid 必然读不到 oom_score_adj，所以 any 为空、found 非空，走回退分支。
    cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && echo 999999
FAKE
    chmod +x "$s/bin/pidof"
    cat > "$s/bin/sleep" <<'FAKE'
#!/bin/sh
n=$(cat "$SIMROOT/n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$SIMROOT/n"
d=$1
# SLOW_AT：模拟"脚本自己被挂住"——设备整体卡了 4 秒，不是游戏不出帧。
# 只发生一次：这一拍之后 dump_at 比上一拍晚了 4 秒，帧差跨过了 3 秒以上的空档。
if [ -n "$SLOW_AT" ] && [ "$SLOW_AT" != "-" ] && [ ! -f "$SIMROOT/slowed" ]; then
    cms=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
    if [ "$cms" -ge "$SLOW_AT" ]; then d=4; : > "$SIMROOT/slowed"; fi
fi
echo "$d" >> "$SIMROOT/sleep_d"
printf '%.3f' "$(awk -v c="$(cat "$SIMROOT/clock_s")" -v d="$d" 'BEGIN { print c + d }')" \
    > "$SIMROOT/clock_s"
# ADJ_SWITCH_AT：模拟 /proc 快路径下游戏进程从后台(455)切回前台(0)，验证空闲探测提速
if [ -n "${ADJ_SWITCH_AT:-}" ] && [ "$ADJ_SWITCH_AT" != "-" ] && [ -d "$SIMROOT/proc/4101" ]; then
    cms=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
    [ "$cms" -ge "$ADJ_SWITCH_AT" ] && echo "${ADJ_NEW:-0}" > "$SIMROOT/proc/4101/oom_score_adj"
fi
# PID_SWITCH_AT：模拟启动时游戏进程还未起，第 N 毫秒才出现（验证启动即走 /proc 快路径的空闲 2s 探测）
if [ -n "${PID_SWITCH_AT:-}" ] && [ "$PID_SWITCH_AT" != "-" ] && [ ! -f "$SIMROOT/pid_on" ]; then
    cms=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
    [ "$cms" -ge "$PID_SWITCH_AT" ] && : > "$SIMROOT/pid_on"
fi
# TEMP_SWITCH_AT / TEMP_NEW：模拟空闲期电池温度节点变化，用于验证重新进入游戏首拍重读温度
if [ -n "${TEMP_SWITCH_AT:-}" ] && [ "$TEMP_SWITCH_AT" != "-" ] && [ -f "$SIMROOT/thermal/thermal_zone0/temp" ]; then
    cms=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
    [ "$cms" -ge "$TEMP_SWITCH_AT" ] && printf '%s' "${TEMP_NEW:-31500}" > "$SIMROOT/thermal/thermal_zone0/temp"
fi
# RATE_SWITCH_AT / RATE_NEW：1.8.20 省电档热切换——到模拟毫秒后改写 files/rate.txt（1 → 2 或 2 → 1）
if [ -n "${RATE_SWITCH_AT:-}" ] && [ "$RATE_SWITCH_AT" != "-" ] && [ ! -f "$SIMROOT/rate_sw" ]; then
    cms=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
    if [ "$cms" -ge "$RATE_SWITCH_AT" ]; then
        printf '%s\n' "${RATE_NEW:-2}" > "$SIMROOT/sdcard/Android/data/com.libai4hao.fpsoverlay/files/rate.txt"
        : > "$SIMROOT/rate_sw"
    fi
fi
# STOP_AT：按模拟毫秒收摊（如 STOP_AT=1025000 停在 1025 秒这一拍开始前），
# 用于"只看重新进入后最初几拍"的场景，不依赖睡了几拍的计数
if [ -n "${STOP_AT:-}" ] && [ "$STOP_AT" != "-" ]; then
    cms2=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
    [ "$cms2" -ge "$STOP_AT" ] && kill -TERM "$PPID" 2>/dev/null
fi
# 真实的 sleep 被换掉了，靠这个让脚本在第 ${LIMIT:-30} 拍收摊
[ "$n" -ge "${LIMIT:-30}" ] && kill -TERM "$PPID" 2>/dev/null
exit 0
FAKE
    cat > "$s/bin/dumpsys" <<'FAKE'
#!/bin/sh
# 1.8.21 复审：启动探测 `dumpsys -t 1 -l`（不记入 dumpsys_calls，断言的是主流程调用）。
# 老 ROM 场景（$SIMROOT/old_dumpsys）模拟 dumpsys 不认 -t：报 Can't find service: -t 后仍列出服务、退出码 0。
if [ "$1" = "-t" ] && [ "$2" = "1" ] && [ "$3" = "-l" ]; then
    if [ -f "$SIMROOT/old_dumpsys" ]; then
        echo "Can't find service: -t" >&2
        echo "Can't find service: 1" >&2
    fi
    echo "Currently running services:"
    echo "  SurfaceFlinger"
    exit 0
fi
echo "$*" >> "$SIMROOT/dumpsys_calls"
# 1.8.20 P2：主 dump 形如 `dumpsys -t 5 SurfaceFlinger --timestats -dump`；剥掉 -t <秒> 再按服务分发
if [ "$1" = "-t" ]; then shift 2; fi
now=$(awk '{ printf "%.0f", $1 * 1000 }' "$SIMROOT/clock_s")
# 当前前台的目标包：默认 GAME_PKG；给了 GAME_PKG2 且过了 SWITCH_PKG_AT 就换成第二个
# （多包名 A→B：前台始终是"目标游戏"，不会经过桌面，所以没有 leave / exit_game）
fgp=${GAME_PKG:-com.tencent.tmgp.dfm}
if [ -n "${GAME_PKG2:-}" ] && [ "${SWITCH_PKG_AT:--}" != "-" ] && [ "$now" -ge "$SWITCH_PKG_AT" ]; then
    fgp=$GAME_PKG2
fi
# NOLAYER_AT：模拟这一拍 dump 里没有目标图层（画面被系统弹窗/切屏事件吞掉、或图层重建的
# 空档），fpsd.sh 会走"没选出图层"的无效采样分支。只持续 1 秒，下一拍恢复正常。
if [ -n "${NOLAYER_AT:-}" ] && [ "$NOLAYER_AT" != "-" ] && [ "$now" -ge "$NOLAYER_AT" ] && [ "$now" -lt $((NOLAYER_AT + 500)) ]; then
    exit 0
fi
if [ "$1" = "SurfaceFlinger" ]; then
    # 1.8.7-C：假 TimeStats 默认关闭（与真机启动时常关一致），只有 -enable 后才吐图层、
    # -disable 后立即停；这样任何"没开统计就采样"的回归都会直接表现为 dump 为空。
    case "$*" in
        # TS_ENABLE_FAIL / TS_CLEAR_FAIL / TS_DISABLE_FAIL：模拟 dumpsys 对应命令返回非 0（1.8.9 状态记账）
        *-enable*) [ -n "${TS_ENABLE_FAIL:-}" ] && exit 1; : > "$SIMROOT/ts_on"; exit 0 ;;
        *-disable*) [ -n "${TS_DISABLE_FAIL:-}" ] && exit 1; rm -f "$SIMROOT/ts_on"; exit 0 ;;
        *-clear*) [ -n "${TS_CLEAR_FAIL:-}" ] && exit 1; exit 0 ;;
        *-dump*) [ -f "$SIMROOT/ts_on" ] || exit 0 ;;
    esac
    case "$*" in
        *-dump*)
            # 1.8.20 P2：dumpsys -t 超时的模拟——一次性的 to_once / err_once 场景文件（dumpto / dumperr 用例）。
            # -t 到点时 AOSP 只打哨兵行且退出码仍为 0（由 awk 识别并改写成 124）；err_once 模拟其它非 0 退出。
            if [ -f "$SIMROOT/to_once" ] && [ ! -f "$SIMROOT/to_once_done" ]; then
                : > "$SIMROOT/to_once_done"
                echo "*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***"
                exit 0
            fi
            if [ -f "$SIMROOT/err_once" ] && [ ! -f "$SIMROOT/err_once_done" ]; then
                : > "$SIMROOT/err_once_done"
                exit 3
            fi
            echo "$now" >> "$SIMROOT/dump_times"
            f=$(cat "$SIMROOT/frames")
            # 帧是否还在涨：FREEZE_AT 之前涨，之后冻结；RETURN_AT 之后（切回游戏）恢复
            alive=0
            [ "$now" -lt "$FREEZE_AT" ] && alive=1
            if [ -n "$RETURN_AT" ] && [ "$RETURN_AT" != "-" ] && [ "$now" -ge "$RETURN_AT" ]; then
                alive=1
            fi
            if [ "$alive" = "1" ]; then
                f=$((f + 110)); echo "$f" > "$SIMROOT/frames"
            fi
            # 换图层：Activity 重建后旧图层不再出现在 dump 里，新图层另行计数
            # 换目标包同理——另一款游戏的 SurfaceView 是另一条图层
            lid=4002
            [ "$fgp" != "${GAME_PKG:-com.tencent.tmgp.dfm}" ] && lid=4003
            if [ -n "$SWITCH_AT" ] && [ "$SWITCH_AT" != "-" ] && [ "$now" -ge "$SWITCH_AT" ]; then
                lid=4003
            fi
            # 1.8.20 P0/P2：dumpsys -t 超时截断的 dump——TIMEOUT_EMPTY_AT 只剩全局段（截在图层块之前）；
            # TIMEOUT_AT 少输出 TRUNC_DROP 帧（截在第二个刷新率块中间）。两者末尾都补 AOSP 哨兵行、
            # 退出码仍为 0，由 timestats_select.awk 改写成 rc=124（与旧 timeout 124 同口径）。
            to=""
            if [ -n "${TIMEOUT_EMPTY_AT:-}" ] && [ "$TIMEOUT_EMPTY_AT" != "-" ] && [ "$now" -ge "$TIMEOUT_EMPTY_AT" ] && [ "$now" -lt $((TIMEOUT_EMPTY_AT + 500)) ]; then
                to=empty
            fi
            if [ -n "${TIMEOUT_AT:-}" ] && [ "$TIMEOUT_AT" != "-" ] && [ "$now" -ge "$TIMEOUT_AT" ] && [ "$now" -lt $((TIMEOUT_AT + 500)) ]; then
                to=part
            fi
            if [ "$to" = "empty" ]; then
                echo "displayRefreshRate = 120 fps"
                echo "*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***"
                exit 0
            fi
            tsp=$f
            if [ "$to" = "part" ]; then tsp=$((f - ${TRUNC_DROP:-30})); fi
            cat <<SNAP
displayRefreshRate = 120 fps
layerName = bb12000 SurfaceView[$fgp/com.epicgames.ue4.GameActivity](BLAST)#$lid
totalFrames = $tsp
droppedFrames = 0
averageFPS = 120.000
present2present histogram is as below:
16ms=$tsp 33ms=0
desired2present histogram is as below:
20ms=$tsp 40ms=0
SNAP
            [ "$to" = "part" ] && echo "*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***"
            ;;
    esac
    exit 0
fi
if [ "$1" = "battery" ]; then
    # 温度兜底源的模拟值：0.1℃ 口径（279 = 27.9℃）。batt_temp 写 "-" 表示这台机器没有传感器
    t=$(cat "$SIMROOT/batt_temp" 2>/dev/null || echo 279)
    [ "$t" = "-" ] && exit 0
    echo "Current Battery Service state:"
    echo "  AC powered: false"
    echo "  temperature: $t"
    exit 0
fi
if [ "$1" = "activity" ]; then
    # NO_ACTIVITY：模拟 dumpsys activity 被限流/超时（首轮探测失败回退路径）
    [ -n "${NO_ACTIVITY:-}" ] && exit 0
    # 相似包名场景：同机装 com.tencent.tmgp.dfm.beta 并把它切到前台
    if [ -f "$SIMROOT/decoy" ]; then
        echo "      topResumedActivity=ActivityRecord{7f19aa u0 com.tencent.tmgp.dfm.beta/com.tencent.tmgp.dfm.beta.MainActivity t9}"
        exit 0
    fi
    if [ "$LEAVE_AT" = "-" ] || [ "$now" -lt "$LEAVE_AT" ]; then
        echo "      topResumedActivity=ActivityRecord{2e1b7c3 u0 $fgp/com.epicgames.ue4.GameActivity t123}"
    elif [ -n "$RETURN_AT" ] && [ "$RETURN_AT" != "-" ] && [ "$now" -ge "$RETURN_AT" ]; then
        echo "      topResumedActivity=ActivityRecord{2e1b7c3 u0 $fgp/com.epicgames.ue4.GameActivity t123}"
    else
        echo "      topResumedActivity=ActivityRecord{92aa11 u0 com.miui.home/.launcher.Launcher t5}"
    fi
    exit 0
fi
FAKE
    chmod +x "$s/bin/timeout" "$s/bin/sleep" "$s/bin/dumpsys"
}

# $1 名字，$2 离开游戏的模拟毫秒（"-" 表示一直在游戏里），$3 帧数冻结的模拟毫秒，
# $4 模拟时钟起点（秒，默认 1000.000），$5 跑多少拍（默认 30），$6 换图层的模拟毫秒，
# $7 目标包名，$8 切回游戏的模拟毫秒（"-"/空 表示不回来），$9 脚本被挂住一次的模拟毫秒，
# $10 第二个目标包（给了才算多包名切换），$11 切到第二个包的模拟毫秒，
# $12 这一拍 dump 里没有目标图层的模拟毫秒（"-"/空 表示不丢图层）
sim_run() {
    printf '%s' "${4:-1000.000}" > "$s/clock_s"
    echo 0 > "$s/frames"
    ( cd "$s" && SIMROOT="$s" LEAVE_AT="$2" FREEZE_AT="$3" LIMIT="${5:-30}" SWITCH_AT="${6:--}" \
        GAME_PKG="${7:-com.tencent.tmgp.dfm}" RETURN_AT="${8:--}" SLOW_AT="${9:--}" \
        GAME_PKG2="${10:-}" SWITCH_PKG_AT="${11:--}" NOLAYER_AT="${12:--}" \
        RATE_SWITCH_AT="${RATE_SWITCH_AT:--}" RATE_NEW="${RATE_NEW:-2}" \
        TEMP_ROOT="$s/thermal" PATH="$s/bin:$PATH" sh ./fpsd.sh >/dev/null 2>&1 ) 2>/dev/null
    sim_csv=$(ls "$s"/sdcard/Download/DFM-FPS/*.csv)
}

# 路径替换失效时（脚本改了读取时钟/路径的写法），下面几条会退化成"什么都没跑"，先说清楚
sim_setup leave
got=$(grep -c '/proc/uptime' "$s/fpsd.sh")
eq '采集模拟：路径与时钟替换生效（否则下面的用例无意义）' '0' "$got"

# 模拟时钟从 1000.000s 起（= 1000000ms）：第 8 秒退出游戏，计数同时冻结
sim_run leave 1008000 1008000
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 5 ] && got='>=5'
eq '采集模拟：在游戏里照常出读数' '>=5' "$got"
got=$(grep -c ',stall,' "$sim_csv")
eq '退出游戏后不记假 stall' '0' "$got"
got=$(head -1 "$s/dlt/fps.txt")
eq '退出游戏后浮层读到 --' '-- 0' "$got"

got=$(grep -c ',leave,' "$sim_csv")
eq '离开游戏那一刻补一条 leave' '1' "$got"

# 1.8.7-C TimeStats 生命周期：进入时 -enable -clear 一次；离开只 -disable（AOSP disable
# 不清计数），空闲期保持关闭；清零留到下次进入再做（不确认是否有别的工具共用时不在离开时清）。
got=$(grep -c 'timestats -clear' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '离开游戏：进入时清一次 TimeStats，离开不再 -clear' '1' "$got"
got=$(grep -c 'timestats -enable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '离开游戏：只在进入时 -enable 一次' '1' "$got"
got=$(grep -c 'timestats -disable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '离开游戏：退出时 -disable 恰好一次' '1' "$got"
got=$([ -f "$s/ts_on" ] && echo on || echo off)
eq '离开游戏后 TimeStats 保持关闭' 'off' "$got"

# v4 表头是十二列（v3 十列末尾追加 mono_ms/session），数据行宽度必须与表头一致（exit_game 行也要补齐）
V4_HEADER='time,fps,hz,sf_avg,note,dropped,jank,interval_p95,latency_p95,pkg,mono_ms,session'
got=$(head -1 "$sim_csv")
eq 'CSV 表头带丢帧/P95/pkg/mono_ms/session' "$V4_HEADER" "$got"
got=$(awk -F, 'NR>1{print NF}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '数据行宽度与表头一致（十二列）' '12 ' "$got"
got=$(awk -F, 'NR>1{ if ($11 !~ /^[0-9]+$/) bad=1; if ($12 !~ /^[0-9]+-[0-9]+$/) bad=1; s[$12]=1 }
              END{ n=0; for (k in s) n++; print (bad ? "bad" : (n == 1 ? "ok" : "multi-session")) }' "$sim_csv")
eq 'v4：mono_ms 是数字毫秒、session 同一进程内一致' 'ok' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" {print $11}' "$sim_csv" | awk 'NR==1{p=$1} {if ($1 < p) bad=1; p=$1} END{print (bad ? "回退" : "递增")}')
eq 'v4：mono_ms 随样本单调不减' '递增' "$got"

# 窗口满 3 拍后 P95 出数：假 dump 里所有帧都落在 16ms/20ms 桶
got=$(grep -c ',16,20,com.tencent.tmgp.dfm,[0-9]' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '帧间隔/上屏延迟 P95 从滑动窗口算出' '>=3' "$got"

# 1.8.7-A：离开游戏时结算不足 60 秒的残窗（1000s 进游戏；1008s 帧数冻结触发 stall 补探发现已离开，
# 这一拍不出版：8s 窗口、9 拍采样、8 拍有基线、7 拍出数）
got=$(grep ' stat 8000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' n=9 exp=8 valid=7 ' || true)
eq '采集统计：离开游戏时结算残窗（不足 60 秒也落一行）' '1' "$got"
got=$(grep ' stat 8000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' valid=7 pub_tmp_ok=7 pub_ext_ok=7 pub_all_fail=0 ' || true)
eq '发布统计：正常两路发布成功时 valid 与 pub_tmp_ok / pub_ext_ok 同步增长' '1' "$got"

# 退出后长时间空闲（模拟 3 分钟）：exit_game 是切局标记，离开时一条就够，
# 旧版每分钟写一条，几小时堆出几千行空记录。
sim_setup longidle
sim_run longidle 1008000 1008000 1000.000 100
got=$(grep -c ',exit_game,' "$sim_csv")
eq '离开对局只写一条 exit_game（空闲不重复）' '1' "$got"
got=$(grep -c ',leave,' "$sim_csv")
eq '离开对局 leave 仍只有一条' '1' "$got"

# ---------- 停止采集（collect.txt=off）与「游戏没起」不再空转 ----------
# 这两组各自重跑一次模拟并换掉 $sim_csv，所以必须排在 leave 那轮的断言之后。

# pos=off 只隐藏浮层、采集照常；collect=off 才是"真的停"：清显示、关 TimeStats、退出，
# 守护脚本也不会再拉起（1.7.9 修：此前点「关闭浮层」后仍每秒 dump、每秒写两份 CSV）。
sim_setup collectoff
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
printf 'off\n' > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/collect.txt"
sim_run collectoff - 999999999
got=$(head -1 "$s/dlt/fps.txt")
eq 'collect=off：先把浮层显示清成 --' '-- 0' "$got"
got=$(grep -c 'timestats -disable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq 'collect=off：关掉 TimeStats（只关一次，cleanup 不重复）' '1' "$got"
got=$(grep -c 'timestats -enable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq 'collect=off：启动时不再无条件 -enable' '0' "$got"
got=$(grep -c 'timestats -dump' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq 'collect=off：一拍 SurfaceFlinger 都不 dump' '0' "$got"
got=$(grep -c 'collect=off' "$s/dlt/fpsd.log" 2>/dev/null | tr -d ' ')
eq 'collect=off：日志里留一条停止记录' '1' "$got"
got=$(cat "$s/n" 2>/dev/null || echo 0)
[ "$got" -le 2 ] && got='<=2'
eq 'collect=off：首拍就收摊（不是跑满 LIMIT 拍）' '<=2' "$got"

# 开关文件带 CRLF（Windows 侧编辑过 / adb push 带了 \r）也要认成 off（1.8.12）
sim_setup collectoffcrlf
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
printf 'off\r\n' > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/collect.txt"
sim_run collectoffcrlf - 999999999
got=$(head -1 "$s/dlt/fps.txt")
eq 'collect.txt 带 CRLF 也按 off 处理（清显示后退出）' '-- 0' "$got"

# 1.8.7-C：首轮探测失败回退（fg=-1→1）必须显式 -enable + -clear，否则启动不再无条件开启后
# 会一拍图层都采不到、空转到 30 拍 nolayer 才重开。dumpsys activity 始终无输出模拟探测失败。
sim_setup probefail
NO_ACTIVITY=1 sim_run probefail - 99999999999999 1000.000 12
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '首轮探测失败回退：仍能照常出读数' '>=3' "$got"
got=$(grep -c 'timestats -enable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '首轮探测失败回退：显式 -enable 恰好一次' '1' "$got"
got=$(grep -c 'timestats -clear' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '首轮探测失败回退：显式 -clear 恰好一次' '1' "$got"

# 1.8.7-C：/proc 快路径确认可用（PIDOF_OK=1 且 oom_score_adj 可读）时，空闲探测从 10s 提速到 2s。
# 进程初始在后台（adj=455），第 5 秒切成前台（adj=0）：按 10s 节拍最快要 1011 才首次 dump，
# 2s 节拍应在 1008 之前就探到并开始采样。
sim_setup fastidle
cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && echo 4101
FAKE
chmod +x "$s/bin/pidof"
mkdir -p "$s/proc/4101"
echo 455 > "$s/proc/4101/oom_score_adj"
ADJ_SWITCH_AT=1005000 ADJ_NEW=0 sim_run fastidle - 99999999999999 1000.000 20
first_dump=$(head -1 "$s/dump_times" 2>/dev/null)
if [ -n "$first_dump" ] && [ "$first_dump" -lt 1008000 ]; then got='提前探到'; else got="延迟(${first_dump:-无})"; fi
eq '空闲探测提速：/proc 可用时 2s 内重新进入游戏' '提前探到' "$got"
got=$(head -1 "$s/sleep_d")
eq '空闲探测：游戏进程在后台时保持 2 秒节拍' '2' "$got"
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '空闲探测提速：切回游戏后照常出读数' '>=3' "$got"

# 启动时游戏还没起、之后第 5 秒才出现：/proc 快路径可用时，进程不存在按 5 秒节拍探测
# （1.8.13 起；不是退回 dumpsys 的 10 秒）。第 5 秒出现恰好落在下一拍，验证仍能及时出数。
sim_setup fastidle0
ln -s /proc/self "$s/proc/self"
mkdir -p "$s/proc/4101"
echo 0 > "$s/proc/4101/oom_score_adj"
cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && [ -f "$SIMROOT/pid_on" ] && echo 4101
FAKE
chmod +x "$s/bin/pidof"
PID_SWITCH_AT=1005000 sim_run fastidle0 - 99999999999999 1000.000 20
first_dump=$(head -1 "$s/dump_times" 2>/dev/null)
if [ -n "$first_dump" ] && [ "$first_dump" -lt 1008000 ]; then got='提前探到'; else got="延迟(${first_dump:-无})"; fi
eq '空闲探测：启动空闲期进程不存在时按 5 秒节拍发现游戏启动' '提前探到' "$got"
got=$(head -1 "$s/sleep_d")
eq '空闲探测：游戏进程不存在时放慢到 5 秒节拍' '5' "$got"
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '空闲探测提速：启动后首次进入游戏照常出读数' '>=3' "$got"

# 1.8.13：进程不存在时按 5 秒探测——第 1006 秒进程才出现时，要等 5 秒节拍的下一拍 1010 秒才发现
# （旧的 2 秒节拍会在 1008 秒前发现，这条用例钉住 5 秒退避的代价）
sim_setup fastidle5
ln -s /proc/self "$s/proc/self"
mkdir -p "$s/proc/4101"
echo 0 > "$s/proc/4101/oom_score_adj"
cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && [ -f "$SIMROOT/pid_on" ] && echo 4101
FAKE
chmod +x "$s/bin/pidof"
PID_SWITCH_AT=1006000 sim_run fastidle5 - 99999999999999 1000.000 20
got=$(head -2 "$s/sleep_d" | tr '\n' ' ')
eq '空闲探测：进程缺席时连续按 5 秒节拍（不因进程出现提前）' '5 5 ' "$got"
first_dump=$(head -1 "$s/dump_times" 2>/dev/null)
eq '空闲探测：第 1006 秒启动的游戏在 1010 秒这一拍被发现' '1010000' "$first_dump"

# 1.8.13：reset_baseline 只在离开游戏那一刻清一次，空闲期不再每拍 fork rm
sim_setup resetonce
cat > "$s/bin/rm" <<'FAKE'
#!/bin/sh
echo "$*" >> "$SIMROOT/rm_calls"
exec /bin/rm "$@"
FAKE
chmod +x "$s/bin/rm"
sim_run resetonce 1008000 1008000 1000.000 20
got=$(grep -c 'fpsd-snap.txt' "$s/rm_calls" 2>/dev/null | tr -d ' ')
eq '空闲期基线清理：启动与离开各一次，不再每拍 rm' '2' "$got"

# 1.8.13：温度只在游戏内读，空闲期 tickn 不递增；重新进入游戏首拍必须立即重读，
# 不能先显示空闲前/上一局的旧温度（这里空闲前 27℃，空闲期电池节点变成 31℃，进游戏首拍就该是 31）。
# 默认模拟走 dumpsys 回退，空闲探测 10 秒一拍：1007 离开，1012 空闲期升温，1017 探到切回游戏。
sim_setup tempidle
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery 27900
TEMP_SWITCH_AT=1012000 TEMP_NEW=31500 STOP_AT=1019000 \
    sim_run tempidle 1007000 1007000 1000.000 200 - com.tencent.tmgp.dfm 1012000
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '长时空闲后重新进入游戏：首拍重读电池温度' '31' "$got"

# ---------- 1.8.20 P0：超时/残缺 dump 整拍跳过，不提交残缺基线 ----------
# 第 5 拍（sim 1004s）timeout 124：假 dumpsys 只吐出本拍新帧的一部分（少 30 帧，520 vs 实际 550）。
# 旧行为：520-440=80 仍为正 → 当拍直接发布 80fps，并把基线写成 520，下一拍 660-520=140 被钳成 clamp。
# 新行为：这一拍不出数、不提交基线；下一拍按原基线 440 算：660-440=220 / 2000ms = 110fps。
sim_setup p0part
TIMEOUT_AT=1004000 TRUNC_DROP=30 sim_run p0part - 99999999999999 1000.000 8
got=$(grep -c ',ok,' "$sim_csv")
eq '超时残缺 dump（帧差仍为正）：这一拍不出读数' '6' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" {print $2}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '超时残缺 dump：不发残差值（80），恢复拍按原基线算 110fps' '110 ' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" {print $11}' "$sim_csv" | awk 'NR>1{d=$1-p; if(d>m)m=d} {p=$1} END{print m}')
eq '超时残缺 dump：恢复拍与上一拍的 mono_ms 间隔是两拍（2000ms）' '2000' "$got"
got=$(awk -F, 'NR>1 {print $5}' "$sim_csv" | grep -c 'clamp\|resume' || true)
eq '超时残缺 dump：不出现 clamp/resume 误标' '0' "$got"

# 截断在目标图层块之前（dump 空输出 + rc=124）：旧行为落进"无图层"分支 reset_baseline + nolayer++，
# 下一拍要重建基线白丢一拍；新行为同样整拍跳过、保留基线。
# 同样 8 拍：旧行为 ok 只有 5 条且 1005s 那条不存在；新行为 6 条、1005s（mono_ms=1005000）出 110fps。
sim_setup p0nolayer
TIMEOUT_EMPTY_AT=1004000 sim_run p0nolayer - 99999999999999 1000.000 8
got=$(grep -c ',ok,' "$sim_csv")
eq '超时截断到无图层：不走无图层分支（不 reset_baseline、不丢下一拍）' '6' "$got"
got=$(awk -F, '$11=="1005000" {print $2" "$5}' "$sim_csv")
eq '超时截断到无图层：下一拍沿用原基线正常出数' '110 ok' "$got"
got=$(grep -c 'SurfaceView（已连续' "$s/dlt/fpsd.log" 2>/dev/null || true)
eq '超时截断到无图层：不记 nolayer 日志' '0' "$got"

# ---------- 1.8.20 省电档（rate.txt = 2 秒）与热切换 ----------
# calc_fps_delta 的上限：1 秒档 4000ms，2 秒档放宽到 7000ms（漏一拍约 4 秒不能被当脏数据丢掉）
eq '1 秒档 t=4001ms 超上限丢弃' '' "$(calc 475 4001 120)"
eq '2 秒档（CALC_MAX_MS=7000）t=4001ms 仍接受' '119 ok 120' "$(CALC_MAX_MS=7000 calc 475 4001 120)"
eq '2 秒档 t=7001ms 超上限丢弃' '' "$(CALC_MAX_MS=7000 calc 800 7001 120)"

# 全程 2 秒档：假 dumpsys 每拍 +110 帧，2 秒一拍应是 55fps（不是 110），mono_ms 间隔 2000ms，
# 2 秒的正常拍距不能被当成 resume/clamp（resume 阈值在 2 秒档放宽到 5000ms）。
sim_setup rate2
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
printf '2\n' > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/rate.txt"
sim_run rate2 - 99999999999999 1000.000 10
got=$(awk -F, 'NR>1 && $5=="ok" {print $2}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '2 秒档：帧差按 2 秒折算（110 帧 / 2s = 55fps）' '55 ' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" {print $11}' "$sim_csv" | awk 'NR>1{print $1-p} {p=$1}' | sort -u | tr '\n' ' ')
eq '2 秒档：相邻样本 mono_ms 间隔都是 2000ms' '2000 ' "$got"
got=$(awk -F, 'NR>1 {print $5}' "$sim_csv" | grep -c 'resume\|clamp' || true)
eq '2 秒档：正常 2 秒间隔不标 resume/clamp' '0' "$got"

# 1.8.21：rate.txt 改内建 read + 手工去 \r（不再每 5 秒 fork 两个 tr）。带 CRLF 的值必须是 "2" 而不是
# "2\r"（否则会被当成非法值悄悄退回 1 秒档），行为与改前 tr -d '\r' 一致。
sim_setup rate2crlf
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
printf '2\r\n' > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/rate.txt"
sim_run rate2crlf - 99999999999999 1000.000 10
got=$(awk -F, 'NR>1 && $5=="ok" {print $2}' "$sim_csv" | sort -u | tr '\n' ' ')
eq 'rate.txt 带 CRLF 也按 2 秒档折算（55fps）' '55 ' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" {print $11}' "$sim_csv" | awk 'NR>1{print $1-p} {p=$1}' | sort -u | tr '\n' ' ')
eq 'rate.txt 带 CRLF：相邻样本 mono_ms 间隔都是 2000ms' '2000 ' "$got"

# 热切换：rate.txt 初始 1，第 4 秒改成 2；5 秒检查点切到 2 秒档（保留基线、清直方图窗口）。
# 切换当拍仍按上一拍基线（1 秒）出 110fps；之后的拍间隔 2 秒出 55fps，且不产生 resume。
sim_setup ratelive
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
printf '1\n' > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/rate.txt"
RATE_SWITCH_AT=1004000 RATE_NEW=2 sim_run ratelive - 99999999999999 1000.000 14
got=$(grep -c '采样周期切换为 2 秒' "$s/dlt/fpsd.log" 2>/dev/null || true)
eq '热切换：日志记一次采样周期切换' '1' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" && $11<1005000 {print $2}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '热切换前：1 秒档仍出 110fps' '110 ' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" && $11>1005000 {print $2}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '热切换后：2 秒档出 55fps' '55 ' "$got"
got=$(awk -F, 'NR>1 && $11>1005000 {print $11}' "$sim_csv" | awk 'NR>1{d=$1-p; if(d!=2000)bad=1} {p=$1} END{print (bad?"坏":"2000")}')
eq '热切换后：相邻样本间隔 2000ms' '2000' "$got"
got=$(awk -F, 'NR>1 {print $5}' "$sim_csv" | grep -c 'resume\|clamp' || true)
eq '热切换：保留基线，不出现 resume/clamp' '0' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" {n++} END{print (n>=8?"ok":"少")}' "$sim_csv")
eq '热切换：切换前后都持续出读数' 'ok' "$got"

# 1.8.7-C：cleanup 只在 PIDF 仍指向自己且本进程持有 TimeStats 时才 -disable。
# 接管场景下新进程已把 PIDF 改写成自己并开启统计，旧进程收到 TERM 时绝不能代为关闭。
tsd_fn=$(sed -n '/^stats_disable()/,/^}/p' "$root/scripts/fpsd.sh")
cleanup_fn=$(sed -n '/^cleanup()/,/^}/p' "$root/scripts/fpsd.sh")
cleanup_case() {
    d=$(mktemp -d)
    mkdir -p "$d/bin" "$d/dlt"
    cat > "$d/bin/timeout" <<'FAKE'
#!/bin/sh
shift
exec "$@"
FAKE
    cat > "$d/bin/dumpsys" <<'FAKE'
#!/bin/sh
echo "$*" >> "$CLROOT/calls"
FAKE
    chmod +x "$d/bin/timeout" "$d/bin/dumpsys"
    ( cd "$d" && CLROOT="$d" TSMARK="$d/dlt/fpsd.ts_owned" PATH="$d/bin:$PATH" OWNED="$2" MODE="$1" sh -c '
'"$tsd_fn"'
'"$cleanup_fn"'
PIDF="$CLROOT/dlt/fpsd.pid"
if [ "$MODE" = "self" ]; then echo $$ > "$PIDF"; else echo 999999 > "$PIDF"; fi
: > "$TSMARK"
ts_owned="$OWNED"; SLOG=/dev/null
cleanup
[ -f "$PIDF" ] && echo pid=keep || echo pid=gone
[ -f "$TSMARK" ] && echo tsmark=keep || echo tsmark=gone
if [ -f "$CLROOT/calls" ]; then echo "disable=$(grep -c "timestats -disable" "$CLROOT/calls")"; else echo disable=0; fi
' ) 2>/dev/null | tr '\n' ' '
    rm -rf "$d"
}
eq 'cleanup：PID 属自己且持有统计时 -disable 一次并删 pid' 'pid=gone tsmark=gone disable=1 ' "$(cleanup_case self 1)"
eq 'cleanup：pid 已被新进程接管时不误关 TimeStats、不动 pid' 'pid=keep tsmark=keep disable=0 ' "$(cleanup_case other 1)"
eq 'cleanup：未持有统计时只删自己的 pid、不 -disable' 'pid=gone tsmark=keep disable=0 ' "$(cleanup_case self 0)"

# 1.8.9：TimeStats 开启/清零按 dumpsys 的返回码记账，不再"命令发出去了就算持有"。
# 参数：$1 = -enable 退出码，$2 = -clear 退出码，$3 = 调用前是否已持有（默认 0）；
# 输出 enable_ok clear_ok ready owned exit_cleared 标记存在 日志行数
te_fn=$(sed -n '/^stats_enable()/,/^}/p' "$root/scripts/fpsd.sh")
ts_rc_case() {
    d=$(mktemp -d); mkdir -p "$d/bin"
    cat > "$d/bin/timeout" <<'FAKE'
#!/bin/sh
shift
exec "$@"
FAKE
    cat > "$d/bin/dumpsys" <<'FAKE'
#!/bin/sh
case "$*" in
    *-enable*) exit "$ENABLE_RC" ;;
    *-clear*) exit "$CLEAR_RC" ;;
esac
exit 0
FAKE
    chmod +x "$d/bin/timeout" "$d/bin/dumpsys"
    ( cd "$d" && TSMARK="$d/tsmark" ENABLE_RC="$1" CLEAR_RC="$2" OWNED0="${3:-0}" SLOG="$d/slog" PATH="$d/bin:$PATH" sh -c '
'"$te_fn"'
ts_owned="$OWNED0"; ts_enable_ok=0; ts_clear_ok=0; ts_ready=0; exit_cleared=1; idle_published=1
: > "$SLOG"
[ "$OWNED0" = "1" ] && : > "$TSMARK"
stats_enable
printf "%s %s %s %s %s " "$ts_enable_ok" "$ts_clear_ok" "$ts_ready" "$ts_owned" "$exit_cleared"
[ -f "$TSMARK" ] && printf "1 " || printf "0 "
grep -c "TimeStats 部分失败" "$SLOG" || true' ) 2>/dev/null
    rm -rf "$d"
}
eq 'TimeStats 状态：enable/clear 都成功才全 1，并重置 exit_cleared' '1 1 1 1 0 1 0' "$(ts_rc_case 0 0)"
eq 'TimeStats 状态：-enable 失败不算持有/就绪，写部分失败日志' '0 1 0 0 0 0 1' "$(ts_rc_case 1 0)"
eq 'TimeStats 状态：-clear 失败仍可就绪并持有（开启成功），单独记日志' '1 0 1 1 0 1 1' "$(ts_rc_case 0 1)"
# 1.8.17：此前已持有（上一局 -disable 失败 / A→B 切换二次开启）时，本次 -enable 失败不能清零 ts_owned，
# 否则离开与 cleanup 都不再 -disable，统计一直开着。
eq 'TimeStats 持有：此前已持有且本次 -enable 失败时不清 ts_owned、保留归属标记' '0 1 0 1 0 1 1' "$(ts_rc_case 1 0 1)"

# 1.8.17：nolayer 30 拍后的重试开启抽成 ts_reenable：成功要记持有并补归属标记（进入那拍 -enable 失败时没建过），
# 失败只写日志、不持有不建标记。输出 enable_ok ready owned 标记存在 失败日志行数
re_fn=$(sed -n '/^ts_reenable()/,/^}/p' "$root/scripts/fpsd.sh")
ts_re_case() {
    d=$(mktemp -d); mkdir -p "$d/bin"
    cat > "$d/bin/timeout" <<'FAKE'
#!/bin/sh
shift
exec "$@"
FAKE
    cat > "$d/bin/dumpsys" <<'FAKE'
#!/bin/sh
exit "$ENABLE_RC"
FAKE
    chmod +x "$d/bin/timeout" "$d/bin/dumpsys"
    ( cd "$d" && TSMARK="$d/tsmark" ENABLE_RC="$1" SLOG="$d/slog" PATH="$d/bin:$PATH" sh -c '
'"$re_fn"'
ts_owned=0; ts_enable_ok=0; ts_ready=0
: > "$SLOG"
ts_reenable
printf "%s %s %s " "$ts_enable_ok" "$ts_ready" "$ts_owned"
[ -f "$TSMARK" ] && printf "1 " || printf "0 "
grep -c "重新 -enable 失败" "$SLOG" || true' ) 2>/dev/null
    rm -rf "$d"
}
eq 'TimeStats 重试：nolayer 重试 -enable 成功记持有并补归属标记' '1 1 1 1 0' "$(ts_re_case 0)"
eq 'TimeStats 重试：nolayer 重试 -enable 失败只写日志、不持有不建标记' '0 0 0 0 1' "$(ts_re_case 1)"

# -enable 失败：进入、离开、cleanup 都不应替别的使用者 -disable；第 30 拍 nolayer 回退重试也要看返回码
sim_setup tsenablefail
TS_ENABLE_FAIL=1 sim_run tsenablefail 1008000 1008000 1000.000 12
got=$(grep -c 'TimeStats 部分失败：-enable rc=1' "$s/dlt/fpsd.log")
eq 'TimeStats：-enable 失败写部分失败日志' '1' "$got"
got=$(grep -c 'timestats -disable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq 'TimeStats：-enable 失败时离开与 cleanup 都不 -disable' '0' "$got"
sim_setup tsenablefail2
TS_ENABLE_FAIL=1 sim_run tsenablefail2 - 99999999999999 1000.000 32
got=$(grep -c '重新 -enable 失败 rc=1' "$s/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq 'TimeStats：nolayer 回退重试 -enable 失败也记账' '>=1' "$got"
# -clear 失败：统计仍可用（-enable 成功），照常采样；离开时按持有者正常 -disable
sim_setup tsclearfail
TS_CLEAR_FAIL=1 sim_run tsclearfail 1008000 1008000 1000.000 12
got=$(grep -c 'TimeStats 部分失败：-enable rc=0（ok=1） -clear rc=1（ok=0）' "$s/dlt/fpsd.log")
eq 'TimeStats：-clear 失败单独记账' '1' "$got"
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 5 ] && got='>=5'
eq 'TimeStats：-clear 失败时仍照常出读数' '>=5' "$got"
got=$(grep -c 'timestats -disable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq 'TimeStats：-clear 失败但 -enable 成功，离开仍正常 -disable' '1' "$got"

# -disable 失败：离开时保留持有状态（exit_cleared 仍置位，空闲期不每拍重试），由 cleanup 再试一次并记日志
sim_setup tsdisablefail
TS_DISABLE_FAIL=1 sim_run tsdisablefail 1008000 1008000
got=$(grep -c 'timestats -disable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq 'TimeStats：-disable 失败后 cleanup 再试一次（共两次）' '2' "$got"
got=$(grep -c -- '-disable 失败 rc=1' "$s/dlt/fpsd.log")
eq 'TimeStats：离开时 -disable 失败写日志并保留持有' '1' "$got"
got=$(grep -c -- '-disable 失败（cleanup, rc=1）' "$s/dlt/fpsd.log")
eq 'TimeStats：cleanup 重试 -disable 失败也写日志' '1' "$got"
got=$([ -f "$s/ts_on" ] && echo on || echo off)
eq 'TimeStats：-disable 两次都失败时统计状态不被谎报为已关' 'on' "$got"
got=$([ -f "$s/dlt/fpsd.ts_owned" ] && echo keep || echo gone)
eq '1.8.15 TimeStats 残留：-disable 两次都失败时归属标记保留（下次启动再补）' 'keep' "$got"

# 1.8.15：T 进程被 kill -9（cleanup 没跑）时归属标记留在设备上；下次启动见到标记先补一次 -disable。
sim_setup tsmarkleft
: > "$s/dlt/fpsd.ts_owned"
sim_run tsmarkleft 1008000 1008000 1000.000 12
got=$(head -n 1 "$s/dumpsys_calls" 2>/dev/null | grep -c 'timestats -disable')
eq '1.8.15 TimeStats 残留：启动见到归属标记时第一条 dumpsys 就是补 -disable' '1' "$got"
got=$(grep -c '发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记' "$s/dlt/fpsd.log")
eq '1.8.15 TimeStats 残留：补 -disable 成功写日志' '1' "$got"
got=$([ -f "$s/dlt/fpsd.ts_owned" ] && echo keep || echo gone)
eq '1.8.15 TimeStats 残留：离开正常 -disable 后归属标记被删' 'gone' "$got"
# 再走一遍：上一次（TS_DISABLE_FAIL）留下标记，这一次启动补关后照常进入/离开
sim_setup tsmarkres
TS_DISABLE_FAIL=1 sim_run tsmarkres 1008000 1008000 1000.000 12
got=$([ -f "$s/dlt/fpsd.ts_owned" ] && echo keep || echo gone)
eq '1.8.15 TimeStats 残留：-disable 失败（含 cleanup 重试）后标记留在盘上' 'keep' "$got"
: > "$s/dumpsys_calls"
sim_run tsmarkres 1008000 1008000 1000.000 12
got=$(head -n 1 "$s/dumpsys_calls" 2>/dev/null | grep -c 'timestats -disable')
eq '1.8.15 TimeStats 残留：标记残留后下次启动先补 -disable' '1' "$got"
got=$(grep -c '发现上次残留的 TimeStats 归属标记，已补 -disable 并清理标记' "$s/dlt/fpsd.log")
eq '1.8.15 TimeStats 残留：补关写日志（两次运行共用一份日志）' '1' "$got"

# 游戏没起时 pidof 一条都不给：直接判"不在游戏"，不能再回退 dumpsys activity，
# 否则手机醒着的整段时间每 10 秒 dump 一次（1.7.9 修，与文档"不在桌面空转"对齐）。
sim_setup nogame
cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
exit 0
FAKE
chmod +x "$s/bin/pidof"
sim_run nogame - 999999999
got=$(grep -c 'activity activities' "$s/dumpsys_calls" 2>/dev/null || true)
eq '游戏没起：不再 dump activity（也不碰 SurfaceFlinger）' '0' "${got:-0}"
got=$(head -1 "$s/dlt/fps.txt")
eq '游戏没起：浮层仍是 --（不是空白）' '-- 0' "$got"

# pidof 一次给出多个 pid：只要有一个 oom_score_adj ≤ 0 就算这个包在前台。
# 只读第一个时，副实例（双开 / :push）恰好排在前面就会把正在玩的游戏判成后台，
# 那一整段不采样（1.7.10 复查修）。
sim_setup multipid
cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && echo "4101 4102"
FAKE
chmod +x "$s/bin/pidof"
mkdir -p "$s/proc/4101" "$s/proc/4102"
echo 455 > "$s/proc/4101/oom_score_adj"
echo 0 > "$s/proc/4102/oom_score_adj"
sim_run multipid - 99999999999999 1000.000 10
got=$(grep -c 'activity activities' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '多 pid：第二个进程在前台时不再回退 dumpsys' '0' "$got"
got=$(awk '{print $1}' "$s/dlt/fps.txt")
case "$got" in ''|*[!0-9]*) got='非法' ;; *) [ "$got" -gt 0 ] && got='有读数' || got='零' ;; esac
eq '多 pid：照常出读数' '有读数' "$got"

# 全部 pid 都读不到 oom_score_adj（ROM 限制 /proc）：仍要回退 dumpsys，不能直接判后台
sim_setup multipidopaque
cat > "$s/bin/pidof" <<'FAKE'
#!/bin/sh
[ -n "$1" ] && echo "4201 4202"
FAKE
chmod +x "$s/bin/pidof"
sim_run multipidopaque - 99999999999999 1000.000 10
got=$(grep -c 'activity activities' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
[ "$got" -ge 1 ] && got='>=1'
eq '多 pid 但都读不到 adj 时回退 dumpsys' '>=1' "$got"

# 目录被系统清掉（换签名重装后 App 只重建 files/，history/ 没人建）时，
# csv_ensure 必须自己把目录补出来，否则每拍都写不出 CSV、日志刷屏
csv_fn=$(sed -n '/^csv_ensure()/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$csv_fn"'
CSV_HEADER="time,fps,hz"; CSV_MAX=2097152; SLOG=/dev/null
t=$(mktemp -d)
csv_ensure "$t/history/fps-20261211.csv" && head -1 "$t/history/fps-20261211.csv"
rm -rf "$t"')
eq 'CSV 目录被删掉后自动重建并写表头' 'time,fps,hz' "$got"

# App 与脚本不是同一个 uid，而 /sdcard/Android/data 在 ColorOS / Android 17 上走 unix 权限：
# 目录 2770 / 文件 660 会让 App 进不去 history、读不了 CSV，历史页永远是空的（1.7.3 真机踩过）
got=$(sh -c '
'"$csv_fn"'
CSV_HEADER="time,fps,hz"; CSV_MAX=2097152; SLOG=/dev/null
t=$(mktemp -d)
umask 077
csv_ensure "$t/history/fps-20261212.csv" >/dev/null
stat -c "%a" "$t/history" "$t/history/fps-20261212.csv" | tr "\n" " "
rm -rf "$t"')
perm_eq 'CSV 目录与文件的权限放开给 App（2775 / 664）' '2775 664 ' "$got"

# 1.8.9：表头核对缓存。首次遇到文件、换日/换路径、新建、轮转、迁移以及每分钟的大小检查
# 这拍才读首行；常规拍命中缓存直接追加，不再每秒对两份 CSV 各 open+read 一次。
# 外部把当天文件首行换成老表头时，缓存期内不凭猜测迁移，分钟级复核发现后才留档重建。
got=$(sh -c '
'"$csv_fn"'
CSV_HEADER="a,b,c"; CSV_MAX=2097152; SLOG=/dev/null
t=$(mktemp -d); LOGDIR="$t/dl"; HISTDIR="$t/hist"; mkdir -p "$LOGDIR" "$HISTDIR"
f="$LOGDIR/fps-20261221.csv"; now=1000000
csv_ensure "$f" || echo E1
now=1001000
printf "OLD,H\n" > "$f"
csv_ensure "$f" || echo E2
r1=$(head -1 "$f")
now=1060000
csv_ensure "$f" || echo E3
r2=$(head -1 "$f"); r3=$(head -1 "$t/dl/fps-20261221-v1.csv" 2>/dev/null)
printf "%s|%s|%s" "$r1" "$r2" "$r3"
rm -rf "$t"')
eq 'CSV 表头缓存：常规拍不读首行，分钟级复核发现老表头才留档重建' 'OLD,H|a,b,c|OLD,H' "$got"

# 换日（路径变了）缓存自然失效：新一天的文件不存在就新建表头；已存在老表头则照旧迁移
got=$(sh -c '
'"$csv_fn"'
CSV_HEADER="a,b,c"; CSV_MAX=2097152; SLOG=/dev/null
t=$(mktemp -d); LOGDIR="$t/dl"; HISTDIR="$t/hist"; mkdir -p "$LOGDIR" "$HISTDIR"
now=1000000
csv_ensure "$LOGDIR/fps-20261221.csv" >/dev/null
now=1001000
csv_ensure "$LOGDIR/fps-20261222.csv" || echo E1
printf "OLD,H\n" > "$LOGDIR/fps-20261223.csv"
now=1002000
csv_ensure "$LOGDIR/fps-20261223.csv" || echo E2
printf "%s|%s|%s" "$(head -1 "$LOGDIR/fps-20261222.csv")" "$(head -1 "$LOGDIR/fps-20261223.csv")" "$(head -1 "$LOGDIR/fps-20261223-v1.csv" 2>/dev/null)"
rm -rf "$t"')
eq 'CSV 表头缓存：换日新路径重新核对/新建，老表头照样迁移' 'a,b,c|a,b,c|OLD,H' "$got"

# 存量文件的启动修复：1.7.3 之前写下的目录是 2770、CSV 是 660，App 至今读不到。
# 这段以前只写在脚本顶层（除了整跑一遍模拟采集没有别的验证手段），现在提取成 perm_fix()。
perm_fn=$(sed -n '/^perm_fix()/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$perm_fn"'
t=$(mktemp -d)
mkdir -p "$t/history"
: > "$t/history/fps-20261212.csv"
: > "$t/fps.txt"
chmod 2770 "$t/history"; chmod 660 "$t/history/fps-20261212.csv"; chmod 660 "$t/fps.txt"
HISTDIR="$t/history"; OUT="$t/fps.txt"
perm_fix && stat -c "%a" "$t/history" "$t/history/fps-20261212.csv" "$t/fps.txt" | tr "\n" " "
rm -rf "$t"')
perm_eq '存量 2770/660 的目录与 CSV 在启动时被修成 2775/664' '2775 664 664 ' "$got"

# 权限改不动时（只读挂载 / FUSE 拒绝 / 目录不存在）必须静默返回成功：
# 采集与 /data/local/tmp 镜像都不依赖这些文件，不能因为 chmod 失败把进程带崩
got=$(sh -c '
'"$perm_fn"'
t=$(mktemp -d)
HISTDIR="$t/no_such_dir"; OUT="$t/no_such_dir/fps.txt"
perm_fix; echo "rc=$?"
rm -rf "$t"')
eq '权限修复失败不报错、不中断' 'rc=0' "$got"

# external 那份写不进去（Android 11+ 上 shell 进不去别的 App 的 Android/data 是常见形态）时，
# /data/local/tmp 的镜像必须照样供数——否则浮层完全没有读数，日志里只看得到 CSV 报错
pub_fn=$(printf 'mvf() { mv -f "$1" "$2"; }\n'; sed -n '/^publish()/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$pub_fn"'
SLOG=/dev/null; now=1; pubfail_at=0
t=$(mktemp -d)
OUT2="$t/fps.txt"; TMP2="$t/fps.txt.tmp"
OUT="$t/no_such_dir/fps.txt"; TMP="$t/no_such_dir/fps.txt.tmp"
publish "120 120 8.0 0.0 33"
cat "$OUT2"
rm -rf "$t"')
eq 'external 写不进去时镜像仍然供数' '120 120 8.0 0.0 33' "$got"

# 对局中切到别的应用再切回来（回个消息）：离开记一条 leave，回来第一拍记 resume。
# 那一拍的帧差跨了整个离开时间，算出来必然是假的低帧率与大卡顿，所以帧间隔与卡顿
# 必须写 "-"，事后按 note 过滤掉，不进卡顿率统计。
sim_setup resume
sim_run resume 1008000 1008000 1000.000 40 - com.tencent.tmgp.dfm 1015000
got=$(grep -c ',leave,' "$sim_csv")
eq '切屏：离开时记且只记一条 leave' '1' "$got"
got=$(grep -c ',resume,' "$sim_csv")
[ "$got" -ge 1 ] && got='>=1'
eq '切屏：切回后的第一拍记 resume' '>=1' "$got"
got=$(awk -F, '$5=="resume"{print $7 "|" $8}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '切屏：resume 的卡顿留空、帧间隔写 -' '|- ' "$got"
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '切屏：回到游戏后读数恢复正常' '>=3' "$got"
got=$(grep -c ',stall,' "$sim_csv")
eq '切屏：全程不记假 stall' '0' "$got"
# 1.8.7-C：离开 -disable 一次，切回来重新进入必须 -enable + -clear 一次
got=$(grep -c 'timestats -disable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
# 离开时一次 + 模拟跑完发 TERM 时 cleanup 发现仍持有统计再关一次
eq '切屏：离开时 -disable 一次，结束 cleanup 再关一次' '2' "$got"
got=$(grep -c 'timestats -enable' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '切屏：首次进入与切回各 -enable 一次' '2' "$got"
got=$(grep -c 'timestats -clear' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '切屏：首次进入与切回各 -clear 一次' '2' "$got"

# 设备整体卡了 4 秒（脚本自己被挂住，前台一直是游戏）：探针看不到"离开"，但这一拍的帧差
# 确实跨了 3 秒以上的空档，帧间隔与卡顿都不可信，同样要按 resume 处理——否则 4 秒里攒的
# 帧数会被算成 27fps 进卡顿率。
sim_setup gap
sim_run gap - 99999999999999 1000.000 20 - com.tencent.tmgp.dfm - 1006000
got=$(grep -c ',leave,' "$sim_csv")
eq '脚本挂住：探不到离开，不写 leave' '0' "$got"
got=$(grep -c ',resume,' "$sim_csv")
eq '脚本挂住 4 秒后的那一拍记 resume' '1' "$got"
got=$(awk -F, '$5=="resume"{print $7 "|" $8}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '脚本挂住：resume 的卡顿留空、帧间隔写 -' '|- ' "$got"
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 10 ] && got='>=10'
eq '脚本挂住：其余拍照常出 ok' '>=10' "$got"

# ---------- 连续零帧计数：无效采样必须打断"连续" ----------
# 帧差 df 只有字面量 0 才算零帧；空串 / "-" / unknown 是无效采样（没选出图层、还没基线），
# 不代表"仍然零帧"。旧实现无效采样不清零，0,0,unknown,0 会被拼成"连续 3 秒零帧"，
# 触发 need_clear 重建基线并白丢样本（1.8.1 外审报告 P2）。
uz_fn=$(sed -n '/^update_zeros()/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$uz_fn"'
zeros=0
for d in 0 0 unknown 0; do update_zeros "$d"; done
echo "$zeros"')
eq '零帧：0,0,unknown,0 不凑成连续 3 秒（无效采样清零）' '1' "$got"
got=$(sh -c '
'"$uz_fn"'
zeros=0
for d in 0 0 0; do update_zeros "$d"; done
echo "$zeros"')
eq '零帧：0,0,0 连续 3 秒触发' '3' "$got"
got=$(sh -c '
'"$uz_fn"'
zeros=2
for d in "" "-" 118; do update_zeros "$d"; done
echo "$zeros"')
eq '零帧：空串 / "-" / 正数都清零连续计数' '0' "$got"
got=$(grep -c 'update_zeros "\$df"' "$root/scripts/fpsd.sh")
eq '零帧：不再在合法基线分支内直接传 df' '0' "$got"
got=$(grep -c '\[ "\$df" -eq 0 \]' "$root/scripts/fpsd.sh")
eq '零帧：不再保留旧的算术比较写法' '0' "$got"
got=$(grep -c 'update_zeros "\$zarg"' "$root/scripts/fpsd.sh")
eq '零帧：主循环经 update_zeros 更新计数' '1' "$got"

# 真实主循环里验证上面的"无效采样清零"：1.8.2 虽然给 update_zeros 加了清零逻辑，但调用点仍留在
# "有上一拍基线"分支内部，没选出图层 / 没基线的无效采样根本走不到它，0,0,无效,0 依旧会拼成
# 连续 3 秒并触发 need_clear（白丢样本）。这里冻结帧数后让其中一拍 dump 丢图层：
#   1003、1004 两拍 delta=0（zeros=2）→ 1005 丢图层（无效采样，应清零）→ 1006 重建基线（-）→
#   1007、1008 再零帧（修好后 zeros 只到 2，永远到不了 3；旧实现从 2 接着数，1007 就到 3 并触发）。
# 只跑 9 拍（到 1008 为止）——冻结不解除，再多跑一拍两边都会真的连续 3 秒零帧。
sim_setup zerosinvalid
sim_run zerosinvalid - 1003000 1000.000 9 - com.tencent.tmgp.dfm - - - - 1005000
got=$(grep -c ',stall,' "$sim_csv")
[ "$got" -ge 2 ] && got='>=2'
eq '零帧主循环：冻结期间照常出 stall 行（前提成立）' '>=2' "$got"
got=$(grep -c 'need_clear' "$s/dlt/fpsd.log" 2>/dev/null | tr -d ' ')
eq '零帧主循环：无效采样打断连续计数，不触发 need_clear' '0' "$got"

# ---------- 温度列：机型差异全在这一列上 ----------
#
# 同一台真机的 100+ 个 zone 里，type=battery 给 27900（毫摄氏度）、socd 给 12（哨兵值）、
# cpuss-0 给 33500。脚本按 type 认节点、一律按 milli-degree 归一、1–120℃ 之外写 "-"；
# 白名单与 *batt* 都没命中时再问 dumpsys battery（0.1℃，四舍五入到整度）。

sim_setup temp
rm -rf "$s/thermal"; mk_zone thermal_zone80 battery 27900; mk_zone thermal_zone57 socd 12
sim_run temp - 99999999999999 1000.000 12
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '温度取电池节点，毫摄氏度归一成整数' '27' "$got"
got=$(awk '{print $6}' "$s/dlt/fps.txt")
eq '电池节点的来源标 BAT' 'BAT' "$got"

# 列数不能变：App 靠列数取数，多一列少一列都会错位（1.7.7 起第 6 列是温度来源）
got=$(awk '{print NF}' "$s/dlt/fps.txt")
eq '读数是六列' '6' "$got"

# 低温：8500 = 8.5℃。旧版按量级猜单位（>=1000 就当百分之一度）会算成 85℃，
# 冬天 / 空调房 / 室外导航整屏假高温——这条用例就是为了钉住"只按 milli-degree 解释"。
sim_setup templow
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery 8500
sim_run templow - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '低温 8.5℃ 不会被放大成 85℃' '8' "$got"

# 一个 thermal 节点都没有：退到 dumpsys battery（0.1℃）。279 → 27.9℃ → 27（截断）
sim_setup tempds
rm -rf "$s/thermal"; echo 279 > "$s/batt_temp"
sim_run tempds - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '没有 thermal 节点时退到 dumpsys battery' '27' "$got"
got=$(awk '{print $6}' "$s/dlt/fps.txt")
eq '兜底源也是电池温度，标 BAT' 'BAT' "$got"

# 兜底源也没有传感器（0）：不能显示成 0℃
sim_setup tempdszero
rm -rf "$s/thermal"; echo 0 > "$s/batt_temp"
sim_run tempdszero - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq 'dumpsys 给 0 时写 -' '-' "$got"
got=$(awk '{print $6}' "$s/dlt/fps.txt")
eq '没有温度时来源也是 -' '-' "$got"

# 白名单全没命中（其他厂商给电池温度起别的名字）时退到带 batt 的节点
sim_setup tempfuzzy
rm -rf "$s/thermal"; mk_zone thermal_zone3 batt_therm 31500
sim_run tempfuzzy - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '白名单没命中时退回 *batt* 节点' '31' "$got"
got=$(awk '{print $6}' "$s/dlt/fps.txt")
eq '*batt* 兜底也标 BAT' 'BAT' "$got"

# 没有电池 thermal 节点、但 dumpsys battery 读得到：电池温度是这一栏的本意，
# 比 SoC / CPU 节点更贴题，所以 dumpsys 先于 SoC 兜底（1.7.7 的取值顺序）。
sim_setup tempsoc
rm -rf "$s/thermal"; mk_zone thermal_zone12 cpuss-0 45000; mk_zone thermal_zone13 skin-msm-therm 41000
echo 315 > "$s/batt_temp"
sim_run tempsoc - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '有 dumpsys 电池温度时优先用它，不拿 CPU 节点顶' '31 BAT' "$got"

# 电池什么都读不到、只剩 CPU 节点：值可以显示，但必须标 CPU（不冒充电池）
sim_setup tempsocnone
rm -rf "$s/thermal"; mk_zone thermal_zone12 cpuss-0 45000
echo '-' > "$s/batt_temp"
sim_run tempsocnone - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '只有 CPU 节点时显示 CPU 温度并标 CPU' '45 CPU' "$got"

sim_setup tempsoconly
rm -rf "$s/thermal"; mk_zone thermal_zone57 socd 46000
echo '-' > "$s/batt_temp"
sim_run tempsoconly - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '只有 socd 节点时标 SOC' '46 SOC' "$got"

# 精确名会漏：PKG110 的 CPU 节点是 cpu-0-0-0 这种四段写法，厂商还会用 SoC_therm1 之类。
# 精确名全不命中时按名字里带 soc / cpu 再兜一层，标签照旧。
sim_setup tempcpu4
rm -rf "$s/thermal"; mk_zone thermal_zone20 cpu-0-0-0 45000
echo '-' > "$s/batt_temp"
sim_run tempcpu4 - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '四段式 cpu-0-0-0 也能认，并标 CPU' '45 CPU' "$got"

sim_setup tempsocfuzzy
rm -rf "$s/thermal"; mk_zone thermal_zone60 SoC_therm1 47000
echo '-' > "$s/batt_temp"
sim_run tempsocfuzzy - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '名字里带 SoC 的节点也能认，并标 SOC' '47 SOC' "$got"

# 电池节点与 SoC 节点同时在：电池优先，SoC 只在没有电池节点时才用
sim_setup tempboth
rm -rf "$s/thermal"; mk_zone thermal_zone80 battery 27900; mk_zone thermal_zone57 socd 46000
sim_run tempboth - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '电池节点优先于 SoC 节点' '27 BAT' "$got"

# 电池节点存在、但读数本身无效（-273000 传感器未接 / 0 / 空文件）：不能就此收摊。
# 1.7.10 复查修：旧版只要找到节点就不再看 dumpsys battery 与 SoC，明明有可信读数却显示 "-"。
sim_setup tempbadzone
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery -273000; echo 315 > "$s/batt_temp"
sim_run tempbadzone - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '电池节点读数无效时继续回退 dumpsys battery' '31 BAT' "$got"

sim_setup tempemptyzone
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery ''; echo 279 > "$s/batt_temp"
sim_run tempemptyzone - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '电池节点读不到（空文件）时退 dumpsys battery' '27 BAT' "$got"

sim_setup tempbadboth
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery 0; mk_zone thermal_zone12 cpuss-0 45000
echo '-' > "$s/batt_temp"
sim_run tempbadboth - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '电池节点与 dumpsys 都无效时退 CPU 并标来源' '45 CPU' "$got"

# 皮肤温度不是 SoC / CPU，也不是电池：不认，宁缺毋滥（标错来源等于没说真话）
sim_setup tempskin
rm -rf "$s/thermal"; mk_zone thermal_zone13 skin-msm-therm 41000
echo '-' > "$s/batt_temp"
sim_run tempskin - 99999999999999 1000.000 8
got=$(awk '{print $5, $6}' "$s/dlt/fps.txt")
eq '只有皮肤温度节点时写 -，不当成任何来源' '- -' "$got"

# 传感器没接：0 与 -273000 都不能显示成 0℃ / -273℃（比不显示更误导）。
# 这里把 dumpsys battery 也设成读不到，隔离出"没有任何可用来源"这一条；
# "电池节点无效但 dumpsys 有值"的情形由上面 tempbadzone 覆盖。
sim_setup tempzero
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery 0; echo '-' > "$s/batt_temp"
sim_run tempzero - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '0℃ 当无效读数写 -' '-' "$got"

sim_setup tempsentinel
rm -rf "$s/thermal"; mk_zone thermal_zone0 battery -273000; echo '-' > "$s/batt_temp"
sim_run tempsentinel - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '-273℃ 哨兵值写 -' '-' "$got"

# 一个 zone 都没有（部分模拟器 / 精简 ROM）：温度缺席不许连累 FPS
sim_setup tempmiss
rm -rf "$s/thermal"; echo '-' > "$s/batt_temp"
sim_run tempmiss - 99999999999999 1000.000 8
got=$(awk '{print $5}' "$s/dlt/fps.txt")
eq '没有 thermal 节点时温度写 -，读数照常' '-' "$got"
got=$(awk '{print NF}' "$s/dlt/fps.txt")
eq '没有温度时仍是六列' '6' "$got"

# ---------- 换游戏：脚本里除部署时写入的包名，没有第二处认某款游戏 ----------
#
# start-mobile.ps1 -Package 只替换 `TARGET_PKG=` 这一行；图层靠
# `SurfaceView[pkg/Activity]#id` 的包名边界匹配，前台靠 oom_score_adj / topResumedActivity。

sim_setup othergame
sed -i 's|^TARGET_PKG=.*$|TARGET_PKG=com.example.other|' "$s/fpsd.sh"
sim_run othergame - 99999999999999 1000.000 12 - com.example.other
got=$(awk -F, 'NR>1{print $10}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '换游戏：CSV 的 pkg 列跟着换' 'com.example.other ' "$got"
got=$(awk '{print $1}' "$s/dlt/fps.txt")
case "$got" in ''|*[!0-9]*) got='非法' ;; *) [ "$got" -gt 0 ] && got='有读数' || got='零' ;; esac
eq '换游戏：浮层照常出读数' '有读数' "$got"

# 多包名：一台机器上想同时看两个游戏，前台是哪个就采哪个，CSV 的 pkg 列写命中的那个
sim_setup multipkg
sed -i 's|^TARGET_PKG=.*$|TARGET_PKG="com.example.other com.tencent.tmgp.dfm"|' "$s/fpsd.sh"
sim_run multipkg - 99999999999999 1000.000 12 - com.tencent.tmgp.dfm
got=$(awk -F, 'NR>1{print $10}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '多包名：前台是列表里的第二个包，pkg 列写它' 'com.tencent.tmgp.dfm ' "$got"
got=$(awk '{print $1}' "$s/dlt/fps.txt")
case "$got" in ''|*[!0-9]*) got='非法' ;; *) [ "$got" -gt 0 ] && got='有读数' || got='零' ;; esac
eq '多包名：照常出读数' '有读数' "$got"

# 多包名也不许因为"列表里有它"就把不在前台的包采进来：前台换成列表外的应用
sim_setup multipkg2
sed -i 's|^TARGET_PKG=.*$|TARGET_PKG="com.example.other com.tencent.tmgp.dfm"|' "$s/fpsd.sh"
sim_run multipkg2 1008001 99999999999999 999.000 10 - com.miui.home
got=$(grep -c ',ok,' "$sim_csv" 2>/dev/null | tr -d ' ')
eq '多包名：前台是列表外的应用时不采样' '0' "$got"

# 多包名里两款游戏连着玩（A → B，中间不回桌面）：前台判断一直是"在游戏里"，
# 既没有 leave 也没有 exit_game。这一段必须自己切局、留一条 switch 标记，
# 否则历史侧只按 exit_game / 断档切局，两款游戏会被合成一局、包名记成先玩的那个。
sim_setup switchpkg
sed -i 's|^TARGET_PKG=.*$|TARGET_PKG="com.tencent.tmgp.dfm com.example.other"|' "$s/fpsd.sh"
sim_run switchpkg - 99999999999999 1000.000 40 - com.tencent.tmgp.dfm - - com.example.other 1012000
got=$(grep -c ',switch,' "$sim_csv")
eq '换游戏：A→B 直接切换写且只写一条 switch 标记' '1' "$got"
got=$(awk -F, '$5=="switch"{print $10}' "$sim_csv")
eq '换游戏：switch 标记记离开的那个包' 'com.tencent.tmgp.dfm' "$got"
got=$(awk -F, '$5=="switch"{s=1; next} $5=="ok"{ if (s) b[$10]++; else a[$10]++ }
              END{ for (k in a) printf "A:%s ", k; for (k in b) printf "B:%s ", k }' "$sim_csv")
eq '换游戏：switch 之前标旧包、之后标新包' 'A:com.tencent.tmgp.dfm B:com.example.other ' "$got"
got=$(grep -c 'timestats -clear' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '换游戏：切换时也清一次 TimeStats（进入 + 切换）' '2' "$got"
got=$(awk -F, '$5=="switch"{s=1; next} s && $5=="ok"{n++} END{print n+0}' "$sim_csv")
[ "$got" -ge 5 ] && got='>=5'
eq '换游戏：切换后重建基线、照常出数' '>=5' "$got"
got=$(grep -c '切换目标' "$s/dlt/fpsd.log")
eq '换游戏：切换写进 fpsd.log' '1' "$got"

# 窗口文件不能无限增长：连续跑 30 拍，只留最近 10 拍（退游戏时会被 reset_baseline 清掉，
# 所以这条要单独跑一局不离开游戏的）
sim_setup histwin
sim_run histwin - 99999999999999
got=$(wc -l < "$s/dlt/fpsd-hist.txt" 2>/dev/null | tr -d ' ')
eq '直方图窗口只保留 10 拍' '10' "$got"

# 一直在游戏里时不重复清理：只在开局清一次，对局中绝不 -clear（会丢 3–4 秒样本）
got=$(grep -c 'timestats -clear' "$s/dumpsys_calls" 2>/dev/null | tr -d ' ')
eq '全程在游戏里时只在开头清理一次' '1' "$got"

# 丢帧列：假 dump 的 droppedFrames 恒定，增量应为 0
got=$(awk -F, 'NR>1 && $5=="ok" && $6 != "" {print $6}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '丢帧增量按同图层累计值差分' '0 ' "$got"
# 卡顿列（1.7.9 起改成"两拍直方图差 + 这一秒自己的中位数阈值"）：给假 dump 的 p2p 直方图
# 加一个每拍涨几帧、远超 1.5×16ms 的 50ms 桶，端到端必须算出非 0 的卡顿帧。
# 只看最后三条 ok：前两条 HIST 还没攒够两行，按设计留空（"不知道"不能写 0）。
sim_setup janky
sed -i 's|16ms=$tsp 33ms=0|16ms=$tsp 33ms=0 50ms=$((f / 40))|' "$s/bin/dumpsys"
sim_run janky - 99999999999999
got=$(awk -F, '$5=="ok" && $7!=""{n++; v[n]=$7}
              END{ bad=0; mx=0; for(i=n-2;i<=n;i++){ if(v[i] !~ /^[0-9]+$/) bad=1; if(v[i]+0>mx) mx=v[i]+0 }
                   printf "%s %s", (bad ? "有非法" : "全数字"), (mx > 0 ? "有卡顿" : "全零") }' "$sim_csv")
eq '卡顿帧按直方图差算（整数、确实非 0）' '全数字 有卡顿' "$got"

# 升级到十二列（v4）的第一天：当天文件还是五列表头。不能直接往后追加十二列行（同名文件两种宽度，
# Excel/pandas 会错位），旧文件改名留档，新文件从十二列表头重新开始。
sim_setup migrate
mkdir -p "$s/sdcard/Download/DFM-FPS"
today=$(date +%Y%m%d)
printf 'time,fps,hz,sf_avg,note\n00:00:01,120,120,120.0,ok\n' > "$s/sdcard/Download/DFM-FPS/fps-$today.csv"
sim_run migrate - 99999999999999
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-$today.csv")
eq '老表头文件被换成十二列表头' "$V4_HEADER" "$got"
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-$today-v1.csv")
eq '旧文件改名留档，内容不动' 'time,fps,hz,sf_avg,note' "$got"
got=$(awk -F, 'NR>1{print NF}' "$s/sdcard/Download/DFM-FPS/fps-$today.csv" | sort -u | tr '\n' ' ')
eq '迁移后数据行也是十二列' '12 ' "$got"

# 同一天迁移第二次（中途跑过老脚本、或文件被恢复）：留档名已经被占，不能把它覆盖掉
sim_setup migrate2
mkdir -p "$s/sdcard/Download/DFM-FPS"
printf 'time,fps,hz,sf_avg,note\n00:00:01,120,120,120.0,ok\n' > "$s/sdcard/Download/DFM-FPS/fps-$today.csv"
printf 'time,fps,hz,sf_avg,note\n23:00:01,90,120,90.0,ok\n' > "$s/sdcard/Download/DFM-FPS/fps-$today-v1.csv"
sim_run migrate2 - 99999999999999
got=$(sed -n 2p "$s/sdcard/Download/DFM-FPS/fps-$today-v1.csv")
eq '第二次迁移不动已有的 v1 留档' '23:00:01,90,120,90.0,ok' "$got"
got=$(sed -n 2p "$s/sdcard/Download/DFM-FPS/fps-$today-v1-2.csv" 2>/dev/null)
eq '新留档顺延到 v1-2' '00:00:01,120,120,120.0,ok' "$got"

# 改名失败时不许接着写：写表头会截断当天数据，直接追加又会让同一文件两种宽度
sim_setup migratefail
mkdir -p "$s/sdcard/Download/DFM-FPS"
printf 'time,fps,hz,sf_avg,note\n00:00:01,120,120,120.0,ok\n' > "$s/sdcard/Download/DFM-FPS/fps-$today.csv"
cat > "$s/bin/mv" <<'FAKE'
#!/bin/sh
for a in "$@"; do last=$a; done
case "$last" in *-v1.csv) echo "mv: denied" >&2; exit 1 ;; esac
exec /bin/mv "$@"
FAKE
chmod +x "$s/bin/mv"
sim_run migratefail - 99999999999999
got=$(wc -l < "$s/sdcard/Download/DFM-FPS/fps-$today.csv" | tr -d ' ')
eq '迁移失败时原文件原样保留（不截断、不混宽度）' '2' "$got"
got=$(grep -c 'csv 迁移失败' "$s/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq '迁移失败写进 fpsd.log' '>=1' "$got"

# App 侧历史（1.5.0）：同一行双写到 files/history，App 不申请任何存储权限就能读
sim_setup hist
sim_run hist - 99999999999999
hfile=$(ls "$s"/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history/*.csv 2>/dev/null | head -n 1)
got=$([ -n "$hfile" ] && echo yes || echo no)
eq '历史目录里生成了当天的 CSV' 'yes' "$got"
got=$(head -1 "$hfile" 2>/dev/null)
eq '历史文件与 Download 同表头（十二列）' "$V4_HEADER" "$got"
got=$(awk -F, 'NR>1{print NF}' "$hfile" | sort -u | tr '\n' ' ')
eq '历史文件行宽十二列（exit_game 行也补齐）' '12 ' "$got"
got=$(awk -F, 'NR>1 && $5=="ok"{print $10}' "$hfile" | sort -u | tr '\n' ' ')
eq '第十列是当前目标包名' 'com.tencent.tmgp.dfm ' "$got"

# 两路互不阻塞：history 建不出来（目录位置被同名文件占住）时，Download 照写、采集不许停
sim_setup histfail
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
: > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history"
sim_run histfail - 99999999999999
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 5 ] && got='>=5'
eq 'history 写入失败时 Download 照常出数' '>=5' "$got"

# 单文件 2MB 上限：撞上就换号成 -2.csv 接着写，别让单文件无限长大
sim_setup rotate
mkdir -p "$s/sdcard/Download/DFM-FPS"
rf="$s/sdcard/Download/DFM-FPS/fps-$today.csv"
printf '%s\n' "$V4_HEADER" > "$rf"
head -c 2100000 /dev/zero | tr '\0' 'x' >> "$rf"
sim_run rotate - 99999999999999 1000.000 4
got=$(ls "$s/sdcard/Download/DFM-FPS/fps-$today-2.csv" 2>/dev/null | wc -l | tr -d ' ')
eq '超过 2MB 的历史文件被换号成 -2.csv' '1' "$got"
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-$today.csv" 2>/dev/null)
eq '换号后新文件从十二列表头重新开始' "$V4_HEADER" "$got"

# 1.8.9：两份 CSV 的大小检查时刻各管各的。1.8.8 两份共用 csv_sz_at，先跑的 Download 刷新后
# history 永远等不到 60 秒 → history 的 2MB 换号从来没触发过。两份都超限时必须同时换号。
sim_setup rotatehist
hf="$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history/fps-$today.csv"
mkdir -p "$s/sdcard/Download/DFM-FPS" "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history"
for rf in "$s/sdcard/Download/DFM-FPS/fps-$today.csv" "$hf"; do
    printf '%s\n' "$V4_HEADER" > "$rf"
    head -c 2100000 /dev/zero | tr '\0' 'x' >> "$rf"
done
sim_run rotatehist - 99999999999999 1000.000 4
got=$(ls "$s/sdcard/Download/DFM-FPS/fps-$today-2.csv" 2>/dev/null | wc -l | tr -d ' ')
eq 'Download CSV 超过 2MB 换号成 -2.csv' '1' "$got"
got=$(ls "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history/fps-$today-2.csv" 2>/dev/null | wc -l | tr -d ' ')
eq 'history CSV 独立检查大小，超过 2MB 同样换号成 -2.csv（1.8.9）' '1' "$got"
got=$(head -1 "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history/fps-$today.csv" 2>/dev/null)
eq 'history 换号后新文件也带十二列表头' "$V4_HEADER" "$got"

# 单实例自检只认命令行对得上的 pid：/data/local/tmp 里的 pid 文件能跨重启活下来，
# 重启后同一个 pid 很可能是别的进程（guard 自己、部署用的 adb shell）。旧实现直接
# kill -9，杀的是无关进程；心跳文件缺失时还会被当成"已有采集进程"直接让位退出。
sim_setup pidreuse
sleep 30 & unrelated=$!
echo "$unrelated" > "$s/dlt/fpsd.pid"
touch -d '2026-12-09 10:00:00' "$s/dlt/fpsd.beat"
sim_run pidreuse - 99999999999999 1000.000 3
if kill -0 "$unrelated" 2>/dev/null; then got='活着'; else got='被杀了'; fi
eq 'pid 文件指向无关进程时不杀它' '活着' "$got"
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 1 ] && got='>=1'
eq 'pid 文件指向无关进程时自己接管继续采集' '>=1' "$got"
kill -9 "$unrelated" 2>/dev/null

# 换图层（Activity 重建）后窗口里不能留着上一条累计曲线：留着 frame_pct 会给 - 到窗口滚完
sim_setup layerwin
mkdir -p "$s/sdcard/Download/DFM-FPS"
: > "$s/dlt/fpsd-hist.txt"
i=0
while [ "$i" -lt 10 ]; do echo '9999 16:100 20:100' >> "$s/dlt/fpsd-hist.txt"; i=$((i + 1)); done
sim_run layerwin - 99999999999999 1000.000 3
got=$(awk '{print $1}' "$s/dlt/fpsd-hist.txt" | sort -u | tr '\n' ' ')
eq '换层后窗口只剩新图层的拍' '4002 ' "$got"

# 同样的冻结计数，但一直停在游戏前台：真卡顿必须照常记录
sim_setup stall
sim_run stall - 1008000
got=$(grep -c ',stall,' "$sim_csv")
[ "$got" -ge 3 ] && got='>=3'
eq '真卡顿（仍在游戏前台）照常记 stall' '>=3' "$got"

# ---------- 发布链路：external 写失败时不能让旧读数冒充新读数 ----------
#
# 旧 publish() 不判 mv 的退出码，接着把 $OUT（上一轮内容）复制成 $OUT2 并刷新 mtime。
# App 按 mtime 挑最新的一份，于是上一轮的读数被当成这一秒的读数一直显示。

sim_setup pubfail
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
# 1.8.10：external 改成原地覆盖（echo > fps.txt），写入失败用"目标路径是目录"模拟（EISDIR，
# root 也写不进去）；上一轮的旧读数 999 放在旁边，确认不会被当成新读数发布
mkdir "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt"
printf '999 120\n' > "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/old-999.txt"
printf '999 120\n' > "$s/dlt/fps.txt"
sim_run pubfail 1008000 1008000
got=$(head -1 "$s/dlt/fps.txt")
eq '发布失败时备用文件拿到本拍读数，而不是上一轮的 999' '-- 0' "$got"
got=$(grep -c 'publish failed' "$s/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq '发布失败写进 fpsd.log' '>=1' "$got"
# 1.8.9：发布失败不再混进 valid——采样/计算有效的 7 拍照记 valid，但 external 路径如实记 0 次成功
got=$(grep ' stat 8000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' valid=7 pub_tmp_ok=7 pub_ext_ok=0 pub_all_fail=0 ' || true)
eq '发布统计：external 失败时 valid 照记采样有效，pub_ext_ok=0、pub_all_fail=0' '1' "$got"

# 1.8.9：两条发布路径都失败（tmpfs 与 external 的原子替换都失败）：
# valid 只表示这一拍采样/计算有效，pub_all_fail 如实记录浮层这一拍拿不到任何新读数
sim_setup puballfail
mkdir -p "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
# 1.8.10：两路都写成目录——external 原地写 EISDIR；TMP2 建成目录让 echo > TMP2 直接失败
# （tmp 镜像走内建 rename 覆盖，不再依赖 mv 对"文件进目录"的语义差异）
mkdir "$s/sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt"
mkdir -p "$s/dlt/fps.txt.tmp"
sim_run puballfail 1008000 1008000
got=$(grep ' stat 8000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' valid=7 pub_tmp_ok=0 pub_ext_ok=0 pub_all_fail=7 ' || true)
eq '发布统计：两路都失败时 valid 只记采样有效，pub_all_fail=7' '1' "$got"

# ---------- 跨午夜：新一天的第一条数据必须自己补表头 ----------
#
# 旧版只在启动和前台复检（最多 10 秒一次）跑 csv_init，00:00 之后的第一条早就用 >>
# 写进新文件了；之后 csv_init 见文件已存在就跳过，那一整天都没有表头。

sim_setup midnight
cat > "$s/bin/date" <<'FAKE'
#!/bin/sh
exec /bin/date -u -d "@$(cat "$SIMROOT/clock_s")" "$@"
FAKE
chmod +x "$s/bin/date"
# 2024-01-01 23:59:56 UTC 起跑，第 5 拍跨天
sim_run midnight - 99999999999999 1704153596.000
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-20240102.csv" 2>/dev/null)
eq '跨午夜后新 CSV 带表头' "$V4_HEADER" "$got"
got=$(head -1 "$s/sdcard/Download/DFM-FPS/fps-20240101.csv" 2>/dev/null)
eq '午夜前的 CSV 也有表头' "$V4_HEADER" "$got"

# ---------- 前台判断：相似包名不能算目标游戏 ----------

sim_setup decoy
touch "$s/decoy"
sim_run decoy - 99999999999999
got=$(grep -c ',ok,' "$sim_csv")
eq '前台是 com.tencent.tmgp.dfm.beta 时不采样' '0' "$got"
got=$(head -1 "$s/dlt/fps.txt")
eq '前台是相似包名时浮层读到 --' '-- 0' "$got"

# ---------- 守护脚本：判活看采集心跳，不看单个输出文件 ----------

guard_setup() {
    g=$tmp/guard_$1
    rm -rf "$g"; mkdir -p "$g/bin" "$g/dlt" "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files"
    sed -e "s#/data/local/tmp#$g/dlt#g" -e "s#/sdcard#$g/sdcard#g" \
        "$root/scripts/fpsd_guard.sh" > "$g/guard.sh"
    # 一个真实存活的后台进程代表采集进程，活着的 pid 写进 pids；pgrep 只报还活着的，
    # 这样"杀没杀掉"能真实地反映到下一轮的计数里（静态输出会让验证永远看到 2 个）
    sleep 60 & gp=$!
    echo "$gp" > "$g/pids"
    cat > "$g/bin/pgrep" <<'FAKE'
#!/bin/sh
for p in $(cat "$GUARDROOT/pids" 2>/dev/null); do
    kill -0 "$p" 2>/dev/null && echo "$p"
done
FAKE
    # 浮层 App"在"，循环只走判活分支
    printf '#!/bin/sh\nexit 0\n' > "$g/bin/pidof"
    # 真实的 sleep 20 太慢，换成计数并在第 2 次收摊；只数循环里那 20 秒的 sleep，
    # 去重/重启路径里的 sleep 1 不能被算进去（否则第 2 次短睡就把 guard 杀了）
    cat > "$g/bin/sleep" <<'FAKE'
#!/bin/sh
[ "$1" = "20" ] || exit 0
n=$(cat "$GUARDROOT/n" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$GUARDROOT/n"
[ "$n" -ge 2 ] && kill -TERM "$PPID" 2>/dev/null
exit 0
FAKE
    chmod +x "$g/bin/pgrep" "$g/bin/pidof" "$g/bin/sleep"
}

guard_run() {
    ( cd "$g" && GUARDROOT="$g" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
    g_log=$g/dlt/fpsd.log
}

guard_cleanup() {
    kill -9 $gp 2>/dev/null
    gp=''
}

# 心跳新鲜、两份输出都停在旧时间：进程活着，不该重启（重启也治不了写不出去）
guard_setup freshbeat
touch -d '2026-12-09 10:00:00' "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt"
touch -d '2026-12-09 10:00:00' "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
guard_run
got=$(grep -cE '重启|restart' "$g_log")
eq '心跳新鲜时，输出旧也不重启' '0' "$got"
guard_cleanup

# 心跳超过 120 秒：采集循环卡死，重启
guard_setup stalebeat
touch -d '2026-12-09 10:00:00' "$g/dlt/fpsd.beat"
guard_run
got=$(grep -cE '重启|restart' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq '心跳超过 120 秒时重启采集' '>=1' "$got"
guard_cleanup

# 被 SIGSTOP 挂住的旧进程收不到 TERM：guard 要先 CONT 再杀，否则它会一直挂在进程表里，
# pgrep 计数长期为 2，guard 就卡在去重分支、不再判活（真机 2026-12-10 遇到）
guard_setup stuckdup
sleep 30 & p1=$!
sleep 30 & p2=$!
kill -STOP "$p1" 2>/dev/null
echo "$p1
$p2" > "$g/pids"
touch "$g/dlt/fpsd.beat"
guard_run
if kill -0 "$p1" 2>/dev/null; then got='仍挂在进程表里'; else got='已清掉'; fi
eq '挂起的重复进程：CONT 之后能杀掉' '已清掉' "$got"
if kill -0 "$p2" 2>/dev/null; then got='在'; else got='没了'; fi
eq '去重保留最新进程' '在' "$got"
kill -9 "$p1" "$p2" 2>/dev/null
guard_cleanup

# 真机 2026-12-10：TERM 发出去没生效，guard 连记 7 拍"保留最新"却始终两个进程并存，
# 半小时 CSV 写了 139 个重复时间戳。旧的 kill_dups 只发信号不回读，这里是回归用例：
# 进程忽略 TERM 时必须能发现残留、记下状态、补 KILL，并真的只剩一个。
# 两个进程都忽略 TERM：不依赖谁被选成保留实例——保留的那份也可能收不到 TERM，
# 用例只验证"发现残留 → 补 KILL → 最后只剩一个，且留下的正是日志里说的保留实例"。
guard_setup termfail
sh -c 'trap "" TERM; sleep 30' & p1=$!
sh -c 'trap "" TERM; sleep 30' & p2=$!
echo "$p1
$p2" > "$g/pids"
touch "$g/dlt/fpsd.beat"
guard_run
got=$(grep -c 'TERM 未生效' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq 'TERM 不生效时记一条残留（带 pid/状态）' '>=1' "$got"
keep=$(sed -n 's/.*保留 \([0-9][0-9]*\)$/\1/p' "$g_log" | tail -n 1)
alive=0
for p in $p1 $p2; do kill -0 "$p" 2>/dev/null && alive=$((alive + 1)); done
eq '补 KILL 之后只剩一个采集进程' '1' "$alive"
if [ -n "$keep" ] && kill -0 "$keep" 2>/dev/null; then got='在'; else got='没了'; fi
eq '补 KILL 时留的是日志里的保留实例' '在' "$got"
kill -9 "$p1" "$p2" 2>/dev/null
guard_cleanup

# 部署命令的命令行里也带 "sh /data/local/tmp/fpsd.sh"（setsid sh /data/local/tmp/fpsd.sh ...），
# 宽匹配会把它数成采集进程，guard 于是把正在部署的 shell 当重复进程杀掉——真机上表现为
# start-mobile.ps1 报 "启动采集与看护 失败（adb 退出码 143）"。锚定匹配只能命中采集进程本身。
deploy_line='/system/bin/sh -c setsid sh /data/local/tmp/fpsd.sh >/data/local/tmp/fpsd.out 2>&1 & echo started'
daemon_line='sh /data/local/tmp/fpsd.sh'
got=$(printf '%s\n%s\n' "$deploy_line" "$daemon_line" | grep -cE '^sh /data/local/tmp/fpsd\.sh$')
eq '锚定匹配只认采集进程本身' '1' "$got"

got=$(grep -cE '(pgrep|pkill) -f "sh \$DAEMON"' "$root/scripts/fpsd_guard.sh")
eq '守护不再用宽匹配找采集进程' '0' "$got"

got=$(grep -c 'pgrep -f "\$DAEMON_RE"' "$root/scripts/fpsd_guard.sh")
[ "$got" -ge 1 ] && got='>=1'
eq '守护用锚定模式找采集进程' '>=1' "$got"
# 所有"采集进程有几个"的判断都必须过 list_daemons（排掉它自己的管道子 shell）
got=$(grep -c 'pgrep -f "\$DAEMON_RE"' "$root/scripts/fpsd_guard.sh")
raw=$(grep -cE '(^|[^_])(n|n2|pids|newest)=\$\(pgrep' "$root/scripts/fpsd_guard.sh")
eq '判活/去重都走 list_daemons 而不是裸 pgrep' '0' "$raw"

# 真机 2026-12-10：游戏切后台再切回来，浮层一直是隐藏的。pidof 正常、服务 isForeground=true，
# 但进程被系统 freezer 冻住（cgroup.freeze=1），handler 不再回调。guard 只按 pidof 判活就漏了。
# 这里用真实进程冒充浮层 App，冻结位指向临时目录，看 guard 会不会补一次无焦点前台服务启动。
guard_setup thaw
sleep 60 & ap=$!
freeze_at() {
    uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
    mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
    printf '%s\n' "$1" > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
}
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
freeze_at 1
printf '35 120\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c '被冻结' "$g/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq '进程被冻结且游戏在前台时，补一次前台解冻' '>=1' "$got"
got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null)
[ "$got" -ge 1 ] && got='>=1'
eq '解冻改为直接拉起前台服务（1.8.4）' '>=1' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null)
eq '冻结恢复不再 am start 抢焦点' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 直接起服务就能解开冻结时：允许发 start-foreground-service，但绝不许 MainActivity。
guard_setup thawok
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
case "$*" in
    *start-foreground-service*) printf '0' > "$GUARDROOT/cg/apps/uid_$THAW_UID/pid_$THAW_PID/cgroup.freeze" ;;
esac
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 1 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
printf '35 120\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" THAW_UID="$uid" THAW_PID="$ap" \
    PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null | tr -d ' ')
[ "${got:-0}" -ge 1 ] && got='>=1'
eq '冻结时直接拉起前台服务解冻' '>=1' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '服务已解开冻结时不 am start' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 服务拉起后仍解不开冻结：对局中绝不许退回 am start（真机旧版就是这一步每 20 秒抢一次焦点），
# 并按 SERVICE_RETRY_GAP 退避——guard_run 跑两轮，只应尝试一次。
guard_setup thawstuck
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 1 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
printf '35 120\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '解不开冻时只尝试一次（按间隔退避）' '1' "${got:-0}"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '解不开冻时也绝不 am start 抢焦点' '0' "${got:-0}"
got=$(grep -c '仍被冻结' "$g/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq '解不开冻时留下仍被冻结的日志' '>=1' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 进程缺失且游戏在前台：直接起服务（不经过 Activity），服务起不来也不能 am start。
guard_setup missingactive
printf '#!/bin/sh\nexit 1\n' > "$g/bin/pidof"
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
printf '35 120\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '进程缺失时直接拉起浮层服务' '1' "${got:-0}"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '进程缺失且对局中不拉起界面' '0' "${got:-0}"
guard_cleanup

# 不在对局时兼容未导出服务的旧版本：服务拉起失败才退回 WakeActivity。
guard_setup missingidle
printf '#!/bin/sh\nexit 1\n' > "$g/bin/pidof"
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
case "$*" in
    *start-foreground-service*) echo 'Error: Requires permission not exported'; exit 1 ;;
esac
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
printf -- '-- 0\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c 'WakeActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
[ "${got:-0}" -ge 1 ] && got='>=1'
eq '不在对局时旧版本可退回 WakeActivity 解冻' '>=1' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '不在对局回退也不再拉 MainActivity' '0' "${got:-0}"
guard_cleanup

# 游戏不在前台（读数是 --）时别去解冻：否则游戏没开也每 20 秒叫醒进程一次
guard_setup thawidle
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 1 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
printf -- '-- 0\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c '被冻结' "$g/dlt/fpsd.log")
eq '游戏不在前台时不解冻' '0' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 冻结位是 0（系统没冻）时什么都不做
guard_setup thawfree
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
chmod +x "$g/bin/pidof"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 0 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
printf '35 120\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c '被冻结' "$g/dlt/fpsd.log")
eq '冻结位为 0 时不拉前台' '0' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 用户点过"关闭浮层"（pos=off）：冻住也不许拉起，否则每 20 秒空转一轮
guard_setup thawoff
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 1 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
printf '35 120\n' > "$g/dlt/fps.txt"
printf 'off' > "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/pos.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c '被冻结' "$g/dlt/fpsd.log")
eq 'pos=off 时不解冻、不拉起' '0' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 读数文件刚被 publish 截断（存在、新鲜、但是空的）不能当成"游戏在前台"
guard_setup thawempty
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 1 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
: > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c '被冻结' "$g/dlt/fpsd.log")
eq '读数文件为空（读不到内容）时不解冻' '0' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 真机 2026-12-10：guard 每 6–7 分钟"发现 2 个 fpsd"，第二次 pgrep 又只剩一个。不是第二个
# 采集进程，是采集进程自己的管道子 shell——sh 跑 `$(printf | awk)` 时 fork 的进程 argv 与父进程
# 完全一样。按 ppid 排掉：父进程也在候选里就是子 shell。不排的话 kill_dups"保留 pid 最大的"
# 保留的正是刚 fork 的子 shell，反过来把真进程杀掉。
guard_setup childskip
kill -9 "$gp" 2>/dev/null
GUARDROOT="$g" sh -c 'sleep 60 & echo $! > "$GUARDROOT/child"; exec sleep 60' & parent=$!
i=0
while [ ! -s "$g/child" ] && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
child=$(cat "$g/child")
eq '子 shell 用例：真的建出了父进程的子进程' '1' "$([ -n "$child" ] && echo 1 || echo 0)"
echo "$parent
$child" > "$g/pids"
touch "$g/dlt/fpsd.beat"
guard_run
got=$(grep -c '发现 2 个' "$g_log")
eq '采集进程自己的子 shell 不算第二个采集进程' '0' "$got"
if kill -0 "$parent" 2>/dev/null; then got='活着'; else got='被杀了'; fi
eq '子 shell 在场时不误杀真进程' '活着' "$got"
kill -9 "$parent" "$child" 2>/dev/null
gp=''
guard_cleanup

# 1.8.21：guard 每轮不再调用 awk 读 /proc（list_daemons 的 ppid/starttime、is_frozen 的 Uid），
# 也不再 fork tr 读 collect.txt / cat 读 pos.txt。把假 awk 放到 PATH 最前并记录调用：
# 改了之后调用数必须是 0，且判活/去重照常工作（采集进程仍是 1 个，不会被误重启）。
guard_setup noawk
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/awk" <<'FAKE'
#!/bin/sh
echo "$*" >> "$GUARDROOT/awk_calls"
exit 1
FAKE
chmod +x "$g/bin/pidof" "$g/bin/awk"
touch "$g/dlt/fpsd.beat"
guard_run
got=$(wc -l < "$g/awk_calls" 2>/dev/null | tr -d ' ')
eq '1.8.21 守护每轮 0 次 awk 调用（/proc 改内建 read）' '0' "${got:-0}"
got=$(grep -c 'start fpsd' "$g_log")
eq '无 awk 时判活照常：活着的采集进程不被当成缺失重启' '0' "$got"
got=$(grep -c 'guard start' "$g_log")
eq '无 awk 用例确实跑了两轮' '1' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 1.8.21：collect.txt 改内建 read + 去 CR 后，带 CRLF 的 off 仍要认出来（否则守护白拉一晚上采集）
guard_setup collectcrlf
kill -9 "$gp" 2>/dev/null
printf 'off\r\n' > "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/collect.txt"
guard_run
got=$(grep -c 'collect=off' "$g_log")
eq 'guard：collect.txt 带 CRLF 仍认成 off（内建 read 去 CR）' '1' "$got"
got=$(grep -c 'start fpsd' "$g_log")
eq 'guard：collect=off 时不拉起采集' '0' "$got"
guard_cleanup

# 日志不再无限增长：pos=off 时旧实现每 20 秒写一行"不拉起浮层"，一天 4300 行，
# 而 fpsd.log 从不轮转。现在状态没变就不落新行。
guard_setup logonce
printf '#!/bin/sh\nexit 1\n' > "$g/bin/pidof"
chmod +x "$g/bin/pidof"
echo off > "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/pos.txt"
guard_run
got=$(grep -c 'pos=off' "$g_log")
eq 'pos=off 连续两轮只记一条' '1' "$got"
got=$(grep -c 'guard start' "$g_log")
eq 'guard 启动行只记一次' '1' "$got"
guard_cleanup

# 超过 1MB 就挪成 .1。检查挂在每轮循环顶部而不是只挂在写入路径上：
# 状态稳定时根本不写日志，挂在写入路径上就永远轮转不了；fpsd 写进来的量也因此被封住。
guard_setup logrotate
head -c 1153433 /dev/zero | tr '\0' 'x' > "$g/dlt/fpsd.log"
guard_run
if [ -f "$g/dlt/fpsd.log.1" ]; then sz=$(wc -c < "$g/dlt/fpsd.log.1"); else sz=0; fi
[ "$sz" -gt 1048576 ] && got=big || got="not-big($sz)"
eq '日志超过 1MB 时轮转出 .1' 'big' "$got"
sz=$(wc -c < "$g_log")
[ "$sz" -lt 4096 ] && got=small || got="big($sz)"
eq '轮转后新日志从头写' 'small' "$got"
guard_cleanup

# 历史文件 30 天保留：按 mtime 删，App 侧与 Download 两侧都清；29 天的留着
guard_setup prune
for d in "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/history" "$g/sdcard/Download/DFM-FPS"; do
    mkdir -p "$d"
    : > "$d/fps-20260101.csv"
    touch -d '31 days ago' "$d/fps-20260101.csv"
    : > "$d/fps-20261210.csv"
    touch -d '2 days ago' "$d/fps-20261210.csv"
done
guard_run
got=$(find "$g/sdcard" -name 'fps-20260101.csv' | wc -l | tr -d ' ')
eq '30 天前的历史文件被清掉（两侧都清）' '0' "$got"
got=$(find "$g/sdcard" -name 'fps-20261210.csv' | wc -l | tr -d ' ')
eq '保留期内的历史文件不动' '2' "$got"
guard_cleanup



# 双读数：guard 挑哪一份必须和 App 一致（按 mtime 从新到旧，第一份新鲜且非空的说了算）。
# 旧版固定先看 external、再看 /data/local/tmp，见到第一份是 "--" 就直接判"游戏不在前台"。
guard_setup readmtime
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
uid=$(awk '/^Uid:/{print $2; exit}' "/proc/$ap/status")
mkdir -p "$g/cg/apps/uid_$uid/pid_$ap"
echo 1 > "$g/cg/apps/uid_$uid/pid_$ap/cgroup.freeze"
# /data/local/tmp 那份较旧、内容是 --；external 那份更新时间更新、内容是有效读数
printf -- '-- 0\n' > "$g/dlt/fps.txt"
touch -d '3 seconds ago' "$g/dlt/fps.txt"
printf '47 120 12\n' > "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt"
touch "$g/dlt/fpsd.beat"
( cd "$g" && GUARDROOT="$g" CGROUP_ROOT="$g/cg" PATH="$g/bin:$PATH" sh ./guard.sh >/dev/null 2>&1 ) 2>/dev/null
got=$(grep -c '被冻结' "$g/dlt/fpsd.log")
[ "$got" -ge 1 ] && got='>=1'
eq '双读数按 mtime 选新的一份：新的有效读数照样唤醒' '>=1' "$got"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 进程在 ≠ Service 在。addView 重试到上限后 OverlayService 会 stopSelf()，pidof 仍然非空；
# 没有 overlay.state 时是"未知"（老版本 App 不写），不能当成"服务已死"去 flash 选择器。
wstate() {
    printf 'beat=%s attached=%s retry=%s stopping=%s pos=%s\n' "$1" "$2" "$3" "$4" "${5:-top_left}" \
        > "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/overlay.state"
}

guard_setup statemissing
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
printf '47 120 12\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
guard_run
got=$(grep -c '服务状态未知' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq '没有状态文件时按未知处理并记一条' '>=1' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '状态未知时不拉起服务（不闪选择器）' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 状态文件在、但读不出来（权限 000 / FUSE 拒绝）：state_field 只能读到空串，
# 必须落回"未知"而不是"已死"——否则每 20 秒 am start-foreground-service 空转一次，
# 对局里还会闪选择器。这里只在能真正改权限的平台上跑，Windows 记 SKIP 保持条数一致。
# root 例外：WSL / CI 容器里 root 无视权限位，chmod 000 照样读得到，这个场景在 root 下不可测。
if [ "$posix_perm" = "0" ] || [ "$(id -u)" = "0" ]; then
    pass=$((pass + 2))
    printf 'SKIP  %s（Windows 记不住 POSIX 权限）\n' 'overlay.state 读不出时按未知处理'
    printf 'SKIP  %s（Windows 记不住 POSIX 权限）\n' 'state 读不出时不拉起服务'
else
    guard_setup stateunreadable
    sleep 60 & ap=$!
    cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
    cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
    chmod +x "$g/bin/pidof" "$g/bin/am"
    printf '47 120 12\n' > "$g/dlt/fps.txt"
    touch "$g/dlt/fpsd.beat"
    wstate "$(date +%s)" 0 0 0
    chmod 000 "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/overlay.state"
    guard_run
    got=$(grep -c '服务状态未知' "$g_log")
    [ "$got" -ge 1 ] && got='>=1'
    eq 'overlay.state 读不出时按未知处理（不误判已死）' '>=1' "$got"
    got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null | tr -d ' ')
    eq 'state 读不出时不拉起服务（不闪选择器）' '0' "${got:-0}"
    chmod 644 "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/overlay.state" 2>/dev/null
    kill -9 "$ap" 2>/dev/null
    guard_cleanup
fi

# 状态文件在但心跳过期：服务确实没在跑（进程还活着）。直接拉起前台服务，绝不在对局中 am start。
guard_setup statestale
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
printf '47 120 12\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
wstate $(( $(date +%s) - 120 )) 0 40 0
guard_run
got=$(grep -c '服务未运行' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq 'Service 心跳过期时判为服务未运行' '>=1' "$got"
got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null | tr -d ' ')
[ "${got:-0}" -ge 1 ] && got='>=1'
eq '服务未运行时直接拉起前台服务' '>=1' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '服务没拉起来也不 am start 抢焦点' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 心跳新鲜 = 服务在跑：什么都不做（哪怕浮层处于隐藏状态，也轮不到看护脚本干预）
guard_setup statefresh
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
printf '47 120 12\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
wstate "$(date +%s)" 0 0 0
guard_run
got=$(grep -cE '服务未运行|状态未知' "$g_log")
eq 'Service 心跳新鲜时不干预' '0' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq 'Service 心跳新鲜时不 am start' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 用户点过关闭（pos=off）时，即便服务已停也不再拉起
guard_setup stateoff
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am"
printf 'off' > "$g/sdcard/Android/data/com.libai4hao.fpsoverlay/files/pos.txt"
printf '47 120 12\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
wstate $(( $(date +%s) - 120 )) 0 40 1 off
guard_run
got=$(grep -c 'pos=off' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq 'pos=off 时服务停了也不拉起' '>=1' "$got"
got=$(grep -c 'MainActivity' "$g/am.log" 2>/dev/null | tr -d ' ')
eq 'pos=off 时不 am start' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# 去重保留谁：不能用 pid 大小或字符串排序。这里起两个真实进程，后起的启动时间必然更大，
# keeper_pid 必须选中它；再验证 fpsd.pid 里那个（命令行对得上、心跳新鲜）优先于"启动时间最新"。
keeper_fn=$(sed -n -e '/^list_daemons()/,/^}/p' -e '/^keeper_pid()/,/^}/p' \
                -e '/^file_age()/,/^}/p' -e '/^file_mtime()/,/^}/p' "$root/scripts/fpsd_guard.sh")
keeper_setup() {
    kg=$tmp/keeper_$1
    rm -rf "$kg"; mkdir -p "$kg/bin" "$kg/dlt"
    cat > "$kg/bin/pgrep" <<'FAKE'
#!/bin/sh
for p in $(cat "$KROOT/pids" 2>/dev/null); do
    kill -0 "$p" 2>/dev/null && echo "$p"
done
FAKE
    chmod +x "$kg/bin/pgrep"
}
keeper_call() {
    ( cd "$kg" && KROOT="$kg" PIDF="$kg/dlt/fpsd.pid" BEAT="$kg/dlt/fpsd.beat" \
        DAEMON=/data/local/tmp/fpsd.sh DAEMON_RE='^sh /data/local/tmp/fpsd\.sh$' \
        PATH="$kg/bin:$PATH" sh -c "$keeper_fn
keeper_pid" ) 2>/dev/null
}

keeper_setup order
sleep 60 & k1=$!
sleep 0.7
sleep 60 & k2=$!
printf '%s\n%s\n' "$k1" "$k2" > "$kg/pids"
touch "$kg/dlt/fpsd.beat"
got=$(keeper_call)
eq '去重保留启动时间最新的实例（不是 pid 字符串最大的）' "$k2" "$got"
kill -9 "$k1" "$k2" 2>/dev/null

# 1.8.21：/proc/PID/stat 的 comm 带空格时字段必须从最后一个 ") " 之后数——旧 awk 按空白切词会把
# ppid（$4）/ starttime（$22）全部错位；内建 read + 参数展开剥到最后一个 ") " 再切词才能排对。
keeper_setup commspace
slp=$(command -v sleep)
cp "$slp" "$kg/a b" 2>/dev/null && chmod +x "$kg/a b"
"$kg/a b" 60 & k1=$!
sleep 0.7
sleep 60 & k2=$!
printf '%s\n%s\n' "$k1" "$k2" > "$kg/pids"
touch "$kg/dlt/fpsd.beat"
got=$(keeper_call)
eq 'comm 带空格时 starttime 仍排对（剥到最后一个 ") " 再切词）' "$k2" "$got"
kill -9 "$k1" "$k2" 2>/dev/null

keeper_setup pidfile
sleep 60 & k1=$!
sleep 60 & k2=$!
bash -c 'exec -a "sh /data/local/tmp/fpsd.sh" sleep 60' &
kpf=$!
i=0
while [ ! -r "/proc/$kpf/cmdline" ] && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
echo "$kpf" > "$kg/dlt/fpsd.pid"
touch "$kg/dlt/fpsd.beat"
printf '%s\n%s\n%s\n' "$k1" "$k2" "$kpf" > "$kg/pids"
got=$(keeper_call)
eq 'fpsd.pid 里的实例（命令行+心跳都对得上）优先于启动时间最新的' "$kpf" "$got"
kill -9 "$k1" "$k2" "$kpf" 2>/dev/null

# 结构约束：去重排序必须看 starttime，不能再按 pid 大小/字符串顺序挑"最新"
got=$(grep -c 'sort -n -k1,1 -k2,2' "$root/scripts/fpsd_guard.sh")
[ "$got" -ge 1 ] && got='>=1'
eq '守护按 /proc starttime 排序采集进程' '>=1' "$got"
got=$(grep -c 'sort -n -k1,1' "$root/tools/keepalive.ps1")
[ "$got" -ge 1 ] && got='>=1'
eq 'Windows 看护的去重同样按 starttime 排序' '>=1' "$got"


# 跨端读数选择契约（1.8.5）：直接抽 fpsd_guard.sh 的 reading_active()，跑与
# tests/java 相同的 tests/contracts/reading_selection.tsv，两边 expectedActive 必须一致。
guard_ra="$tmp/guard_ra.sh"
{
    sed -n '/^file_mtime()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    sed -n '/^file_age()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    sed -n '/^reading_active()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    printf 'if reading_active; then echo 1; else echo 0; fi\n'
} > "$guard_ra"
contract_tsv="$root/tests/contracts/reading_selection.tsv"
contract_no=0
while IFS=$(printf '\t') read -r cname tmp_age tmp_line ext_age ext_line expect || [ -n "$cname" ]; do
    case "$cname" in ''|'#'*) continue ;; esac
    contract_no=$((contract_no + 1))
    cd="$tmp/contract_$contract_no"
    mkdir -p "$cd/tmp" "$cd/files"
    tmpf="$cd/tmp/fps.txt"
    extf="$cd/files/fps.txt"
    if [ "$tmp_age" != "missing" ]; then
        if [ "$tmp_line" = "<empty>" ]; then : > "$tmpf"; else printf '%s\n' "$tmp_line" > "$tmpf"; fi
        touch -d "$tmp_age seconds ago" "$tmpf"
    fi
    if [ "$ext_age" = "same" ]; then
        if [ "$ext_line" = "<empty>" ]; then : > "$extf"; else printf '%s\n' "$ext_line" > "$extf"; fi
        touch -r "$tmpf" "$extf"
    elif [ "$ext_age" != "missing" ]; then
        if [ "$ext_line" = "<empty>" ]; then : > "$extf"; else printf '%s\n' "$ext_line" > "$extf"; fi
        touch -d "$ext_age seconds ago" "$extf"
    fi
    got=$(FPSFILE="$extf" FPSFILE2="$tmpf" sh "$guard_ra")
    eq "跨端读数契约：$cname" "$expect" "$got"
done < "$contract_tsv"
eq '跨端读数契约夹具行数' '12' "$contract_no"

# 1.8.15：state_field 改内建 read + 参数展开（原来 tr | tr | sed | head 每调一次 fork 4 个进程）。
# 行为必须与旧实现一致：单行多字段、CRLF 末尾 \r 不掉进值里、缺字段/空值/文件缺失输出空、
# 重复键取第一个、值里的 * 不被路径展开。
sf_fn="$tmp/state_field.sh"
{
    printf 'CR=$(printf "\\r")\n'
    sed -n '/^state_field()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    printf 'STATE=$1; state_field "$2"\n'
} > "$sf_fn"
sf_case() { sh "$sf_fn" "$1" "$2" 2>/dev/null; }
printf 'beat=123 attached=1 retry=0 stopping=0 pos=top_left\n' > "$tmp/sf1"
got="$(sf_case "$tmp/sf1" attached) $(sf_case "$tmp/sf1" stopping) $(sf_case "$tmp/sf1" pos) $(sf_case "$tmp/sf1" missing)"
eq '1.8.15 state_field：单行多字段取值 / 缺字段为空' '1 0 top_left ' "$got"
printf 'beat=123 attached=1 retry=0 stopping=0 pos=top_left\r\n' > "$tmp/sf2"
got="$(sf_case "$tmp/sf2" attached) $(sf_case "$tmp/sf2" pos | grep -c "$(printf '\r')")"
eq '1.8.15 state_field：CRLF 的 \r 被去掉（值里不含回车）' '1 0' "$got"
printf 'beat=7 beat=9 pos=*\n' > "$tmp/sf3"
got="$(sf_case "$tmp/sf3" beat) $(sf_case "$tmp/sf3" pos)"
eq '1.8.15 state_field：重复键取第一个 / 通配符不展开' '7 *' "$got"
got="$(sf_case "$tmp/no-such-state" beat)X"
eq '1.8.15 state_field：文件缺失输出空' 'X' "$got"
got=$(grep -cE 'tr |sed |head ' <<EOF
$(sed -n '/^state_field()/,/^}/p' "$root/scripts/fpsd_guard.sh")
EOF
)
eq '1.8.15 state_field：函数体内不再调用 tr / sed / head 外部进程' '0' "$got"

# 服务启动失败判定（1.8.12）：按 docs/contracts/runtime-protocol.md 第 4 节，
# Not found / no service started / Requires permission 都要算失败，不能只看 rc 和 Error。
svc_fn="$tmp/service_start_failed.sh"
{
    sed -n '/^service_start_failed()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    cat <<'SVC'
for c in "Not found; no service started.|0" \
         "java.lang.SecurityException: Requires permission|0" \
         "Error: not found|0" \
         "Permission Denial: not exported|0" \
         "|0" \
         "Starting service: Intent { act=start }|0" \
         "Starting service: Intent { act=start }|1"; do
  out=${c%|*}; rc=${c##*|}
  if service_start_failed "$out" "$rc"; then echo fail; else echo ok; fi
done
SVC
} > "$svc_fn"
# xargs 把逐行输出压成一行再比：直接 $(...) 会保留内部换行，字符串比较永远不等
eq '服务启动失败判定：失败特征齐全、正常输出不算失败' 'fail fail fail fail fail ok fail' "$(sh "$svc_fn" | xargs)"

# 文件年龄钳零（1.8.12）：mtime 落在未来（时钟回拨）时年龄按 0 算，不返回负数，
# 否则 guard 的判活/新鲜度全部失真。
fa_sh="$tmp/file_age_clamp.sh"
{
    sed -n '/^file_mtime()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    sed -n '/^file_age()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    cat <<'FA'
f=$(mktemp); touch -d '+120 seconds' "$f" 2>/dev/null || touch -t 299912312359 "$f"
file_age "$f"; rm -f "$f"
FA
} > "$fa_sh"
eq '文件年龄：未来 mtime 钳成 0 而不是负数' '0' "$(sh "$fa_sh")"

# 看护判活/权限函数隔离单测（1.8.18）：is_frozen 与 overlay_perm 是恢复分支的入口，
# 之前只靠整体 guard 流程间接覆盖，这里把判定表单独钉住。
frz_fn="$tmp/is_frozen.sh"
sleep 60 & fpid=$!
fuid=$(awk '/^Uid:/{print $2; exit}' "/proc/$fpid/status")
mkdir -p "$tmp/cg/apps/uid_$fuid/pid_$fpid"
{
    printf 'APP_PKG=x.Fake\nCGROUP_ROOT="%s"\n' "$tmp/cg"
    sed -n '/^is_frozen()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    cat <<'F'
pidof() { [ -n "$FAKE_PID" ] && echo "$FAKE_PID"; }
if is_frozen; then echo frozen; else echo not; fi
F
} > "$frz_fn"
echo 1 > "$tmp/cg/apps/uid_$fuid/pid_$fpid/cgroup.freeze"
eq 'is_frozen：cgroup.freeze=1 判为冻结' 'frozen' "$(FAKE_PID=$fpid sh "$frz_fn")"
echo 0 > "$tmp/cg/apps/uid_$fuid/pid_$fpid/cgroup.freeze"
eq 'is_frozen：cgroup.freeze=0 判为未冻结' 'not' "$(FAKE_PID=$fpid sh "$frz_fn")"
eq 'is_frozen：进程缺失判为未冻结' 'not' "$(FAKE_PID='' sh "$frz_fn")"
kill -9 "$fpid" 2>/dev/null

op_fn="$tmp/overlay_perm.sh"
{
    printf 'APP_PKG=x.Fake\n'
    sed -n '/^overlay_perm()/,/^}/p' "$root/scripts/fpsd_guard.sh"
    cat <<'F'
appops() { [ -n "$FAKE_APPOP" ] && echo "$FAKE_APPOP"; }
overlay_perm
F
} > "$op_fn"
eq 'overlay_perm：deny' 'deny' "$(FAKE_APPOP='SYSTEM_ALERT_WINDOW: deny' sh "$op_fn")"
eq 'overlay_perm：allow' 'allow' "$(FAKE_APPOP='SYSTEM_ALERT_WINDOW: allow' sh "$op_fn")"
eq 'overlay_perm：查不到按 unknown' 'unknown' "$(FAKE_APPOP='' sh "$op_fn")"

# 权限被拒且服务心跳过期：不能反复 am start 闪选择器，只记一条跳过（1.8.18 分支树）
guard_setup permdeny
sleep 60 & ap=$!
cat > "$g/bin/pidof" <<FAKE
#!/bin/sh
echo $ap
FAKE
cat > "$g/bin/am" <<'FAKE'
#!/bin/sh
echo "$@" >> "$GUARDROOT/am.log"
FAKE
cat > "$g/bin/appops" <<'FAKE'
#!/bin/sh
echo 'SYSTEM_ALERT_WINDOW: deny'
FAKE
chmod +x "$g/bin/pidof" "$g/bin/am" "$g/bin/appops"
printf '47 120 12\n' > "$g/dlt/fps.txt"
touch "$g/dlt/fpsd.beat"
wstate $(( $(date +%s) - 120 )) 0 40 0
guard_run
got=$(grep -c '悬浮窗权限未授予' "$g_log")
[ "$got" -ge 1 ] && got='>=1'
eq '悬浮窗权限被拒时记一条跳过日志' '>=1' "$got"
got=$(grep -c 'start-foreground-service' "$g/am.log" 2>/dev/null | tr -d ' ')
eq '悬浮窗权限被拒时不拉起服务' '0' "${got:-0}"
kill -9 "$ap" 2>/dev/null
guard_cleanup

# ---------- 1.8.7-A 采集侧耗时/健康统计 ----------
# proc_cpu_ticks：从 /proc/<pid>/stat 最后一个 ") " 之后数 utime/stime/cutime/cstime（字段 14–17）。
# 用假 PROC_ROOT + 当前 shell 的 $$/stat 造数，不依赖跑测试的机器。
pc_fn=$(sed -n '/^proc_cpu_ticks()/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$pc_fn"'
t=$(mktemp -d); mkdir -p "$t/$$"
echo "1234 (fpsd (x)) S 1 1 1 0 -1 4194304 0 0 0 0 15 25 5 10 20 0 1 0 100 0 0 0" > "$t/$$/stat"
PROC_ROOT="$t"
proc_cpu_ticks; rc=$?
echo "$proc_ticks rc=$rc"
rm -rf "$t"')
eq '采集统计：进程树 CPU jiffies 累加 utime/stime/cutime/cstime' '55 rc=0' "$got"
got=$(sh -c '
'"$pc_fn"'
PROC_ROOT=/nonexistent_dir_xyz
proc_cpu_ticks; rc=$?
echo "[$proc_ticks] rc=$rc"')
eq '采集统计：读不到 /proc/<pid>/stat 时 CPU 记空（日志写 -）' '[] rc=1' "$got"
got=$(sh -c '
'"$pc_fn"'
t=$(mktemp -d); mkdir -p "$t/$$"
echo "1234 (sh) S 1 1 1 0 -1 4194304 0 0 0 0 xx 25 5 10" > "$t/$$/stat"
PROC_ROOT="$t"
proc_cpu_ticks; rc=$?
echo "[$proc_ticks] rc=$rc"
rm -rf "$t"')
eq '采集统计：stat 字段非数字时判失败' '[] rc=1' "$got"

# 60 秒窗口：62 拍模拟时间只落一行 stat，字段完整、计数与假时钟节拍对得上
# （第 1 拍建基线 exp/valid 从第 2 拍起算，共 59；模拟时钟只在 sleep 时前进，各段耗时 0ms）
sim_setup statwin
sim_run statwin - 99999999999999 1000.000 62
got=$(grep ' stat ' "$s/dlt/fpsd.log" 2>/dev/null | wc -l | tr -d ' ')
eq '采集统计：62 拍只输出一个 60 秒窗口' '1' "$got"
stat_line=$(grep ' stat 60000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | sed 's/^[0-9:]* //')
eq '采集统计：stat 行字段与计数完整' \
    'stat 60000ms: n=60 exp=59 valid=59 pub_tmp_ok=59 pub_ext_ok=59 pub_all_fail=0 missed=0 dump_to=0 dump_err=0 parse_err=0 csv_err=0 nolayer=0 cycle_max=0ms cycle_avg=0.0ms dump_avg=0.0ms parse_avg=0.0ms calc_avg=0.0ms write_avg=0.0ms cpu=-' \
    "$stat_line"

# dump 超时（1.8.20 P2：dumpsys -t 到点打哨兵行、退出码 0，awk 改写成 124）单独计入 dump_to，不算 dump_err；
# P0 起坏拍整拍跳过：不提交残缺基线、不走无图层分支（nolayer 仍为 0），第 2 拍正常 dump 只建基线，之后照常出数
sim_setup dumpto
: > "$s/to_once"
sim_run dumpto - 99999999999999 1000.000 62
got=$(grep ' stat 60000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' n=60 exp=58 valid=58 pub_tmp_ok=58 pub_ext_ok=58 pub_all_fail=0 missed=0 dump_to=1 dump_err=0 parse_err=0 csv_err=0 nolayer=0 ' || true)
eq '采集统计：dump 超时按退出码 124 单独计数，不计 dump_err、不误记 nolayer' '1' "$got"

# 脚本被挂住 4 秒后，锚点跳过的槽数计入 missed（1.8.7 定位"每拍耗时是否逼近 1 秒"）
sim_setup statmiss
sim_run statmiss - 99999999999999 1000.000 62 - com.tencent.tmgp.dfm - 1006000
got=$(grep ' stat 60000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' n=57 exp=56 valid=56 pub_tmp_ok=56 pub_ext_ok=56 pub_all_fail=0 missed=3 ' || true)
eq '采集统计：锚点跳槽计入 missed' '1' "$got"

# 解析器非 0 退出单独计入 parse_err（旧管道写法只看得到空输出，和"没图层"分不开）；
# 1.8.20 P0 起解析失败的拍同样整拍跳过，不再落进无图层分支累加 nolayer
sim_setup parseerr
printf 'BEGIN { exit 2 }\n' > "$s/dlt/timestats_select.awk"
sim_run parseerr - 99999999999999 1000.000 62
got=$(grep ' stat 60000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' n=60 exp=0 valid=0 pub_tmp_ok=0 pub_ext_ok=0 pub_all_fail=0 missed=0 dump_to=0 dump_err=0 parse_err=60 csv_err=0 nolayer=0 ' || true)
eq '采集统计：解析器非 0 退出计入 parse_err，不误记 nolayer' '1' "$got"

# CSV 两路（Download / history）各写失败一次，csv_err 计 2（父路径是普通文件，mkdir 必失败，root 也拦得住）
csv_ap_fn=$(sed -n '/^csv_ensure()/,/^}/p' "$root/scripts/fpsd.sh"; sed -n '/^csv_append()/,/^}/p' "$root/scripts/fpsd.sh")
got=$(sh -c '
'"$csv_ap_fn"'
CSV_HEADER="time,fps,hz"; CSV_MAX=2097152; SLOG=/dev/null; csv_sz_at=0; now=0
LOGDIR=/dev/null/x; HISTDIR=/dev/null/y; wall_day=20261221; st_csv_err=0
csv_append "row"
echo "$st_csv_err"')
eq '采集统计：CSV 两路写入失败各计一次 csv_err' '2' "$got"

# ---------- 1.8.10 采集热路径减负（管道 __end、mksh 内建、每拍外部进程数） ----------

# 管道模式：fpsd.sh 在 dump 末尾补 `__end <rc> <uptime秒>`。解析器必须能认出它
# （标记以 '_' 开头，1.8.21 起第一道预过滤 `!/^[ld_*]/` 放行 '_' 与 '*'，其它非图层行照旧跳过），
# 在 stdout 首行原样带出毫秒；选中图层与候选快照必须与不带标记的文件输入完全一致。
awk -v pkg='com.tencent.tmgp.dfm' -v snapout="$tmp/mk1.snap" -f "$tsawk" "$fixtures/timestats_a.txt" > "$tmp/mk1.out"
{ cat "$fixtures/timestats_a.txt"; printf '__end 0 1234.567\n'; } |
    awk -v pkg='com.tencent.tmgp.dfm' -v snapout="$tmp/mk2.snap" -f "$tsawk" > "$tmp/mk2.out"
eq '管道标记：__end 在预过滤前识别并换算成毫秒' '__end 0 1234567' "$(head -1 "$tmp/mk2.out")"
eq '管道标记：带标记时选中图层输出与文件输入一致' "$(cat "$tmp/mk1.out")" "$(tail -n +2 "$tmp/mk2.out")"
got=$(cmp -s "$tmp/mk1.snap" "$tmp/mk2.snap" && echo same || echo diff)
eq '管道标记：带标记时候选快照与文件输入逐字节一致' 'same' "$got"
# 没有任何图层、只有标记行（awk 一直在 !in_layer 状态）也必须能认出来
got=$(printf '__end 124 10.5\n' | awk -v pkg='com.tencent.tmgp.dfm' -f "$tsawk")
eq '管道标记：无图层时 __end 仍原样输出（rc=124）' '__end 124 10500' "$got"

# 1.8.20 P2：dumpsys -t 超时时 AOSP 先打哨兵行再以 0 退出。awk 必须在预过滤前认出哨兵，
# END 把 end_rc 改写成 124，下游才会按 P0 整拍跳过并计入 dump_to。
got=$({ printf '__end 0 1000.500\n'; printf "*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***\n"; } |
    awk -v pkg='com.tencent.tmgp.dfm' -f "$tsawk")
eq 'dumpsys -t 哨兵：预过滤前识别并改写成 rc=124' '__end 124 1000500' "$got"
# 哨兵由超时线程异步写 stdout：dump 截在没有换行的半行时哨兵会接在半行后面。预过滤必须按子串
# 放行整行、哨兵规则不锚行首，否则该行被预过滤丢掉、timed_out 不置位，drc=0 会让残缺拍骗过 P0 门禁。
got=$({ printf '__end 0 1000.500\n'; printf "averageFPS = 121.2*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***\n"; } |
    awk -v pkg='com.tencent.tmgp.dfm' -f "$tsawk")
eq 'dumpsys -t 哨兵：接在半行后面也能识别并改写成 rc=124' '__end 124 1000500' "$got"
{ cat "$fixtures/timestats_a.txt"; printf '__end 0 1234.567\n'; printf "*** SERVICE 'SurfaceFlinger' DUMP TIMEOUT (5000ms) EXPIRED ***\n"; } |
    awk -v pkg='com.tencent.tmgp.dfm' -f "$tsawk" > "$tmp/p2sent.out"
eq 'dumpsys -t 哨兵：残缺图层仍在时首行也是 rc=124（下游整拍跳过）' '__end 124 1234567' "$(head -1 "$tmp/p2sent.out")"
got=$(grep -c 'DUMP TIMEOUT' "$tmp/p2sent.out" || true)
eq 'dumpsys -t 哨兵：哨兵行不进选区输出' '0' "$got"
# 主 dump 的 dumpsys 调用确实带 -t 5、不再包 timeout：看假 dumpsys 记录的参数
sim_setup p2t
sim_run p2t - 99999999999999 1000.000 3
got=$(grep -c '^-t 5 SurfaceFlinger --timestats -dump$' "$s/dumpsys_calls" || true)
eq 'P2：主 dump 每拍都用 dumpsys -t 5 限时（参数带 -t 5）' '3' "$got"
# 1.8.21 复审：老 ROM 不认 `dumpsys -t`（把它当服务名跳过、退出码仍 0，等于没有超时保护）时，
# 启动探测（`dumpsys -t 1 -l` 报 Can't find service）必须让主 dump 回退外层 `timeout 5`，照常出读数。
sim_setup p2old
: > "$s/old_dumpsys"
sim_run p2old - 99999999999999 1000.000 3
got=$(grep -c '^-t 5 SurfaceFlinger --timestats -dump$' "$s/dumpsys_calls" || true)
eq '老 ROM 不支持 dumpsys -t：启动探测后不再带 -t 5 调 dumpsys' '0' "$got"
got=$(grep -c '^SurfaceFlinger --timestats -dump$' "$s/dumpsys_calls" || true)
eq '老 ROM 不支持 dumpsys -t：主 dump 回退 timeout 5（dumpsys 收到无 -t 的参数）' '3' "$got"
got=$(grep -c '当前 ROM 不支持 dumpsys -t，主 dump 回退 timeout 5' "$s/dlt/fpsd.log" || true)
eq '老 ROM 不支持 dumpsys -t：启动时记一条回退日志' '1' "$got"
got=$(awk '{print ($1 > 0 && NF == 6) ? "ok" : "bad"}' "$s/dlt/fps.txt")
eq '老 ROM 不支持 dumpsys -t：回退后照常出读数' 'ok' "$got"

# dump 自身失败（非 0 且不是 124）：有标记行时计入 dump_err，而不是 parse_err；
# 1.8.20 P0 起坏拍整拍跳过、不落进无图层分支，第 2 拍正常 dump 只建基线，之后照常出数
sim_setup dumperr
: > "$s/err_once"
sim_run dumperr - 99999999999999 1000.000 62
got=$(grep ' stat 60000ms: ' "$s/dlt/fpsd.log" 2>/dev/null | head -n 1 | grep -c ' n=60 exp=58 valid=58 pub_tmp_ok=58 pub_ext_ok=58 pub_all_fail=0 missed=0 dump_to=0 dump_err=1 parse_err=0 csv_err=0 nolayer=0 ' || true)
eq '管道归因：dump 非 0（非 124）计入 dump_err，不计 parse_err、不误记 nolayer' '1' "$got"

# publish()（复用上面带 mvf 桩的 pub_fn）：umask 022 下 tmp 镜像新建即 0644、external 新建后
# 0644 → chmod 0664；第二次发布是原地覆盖，不再 rename、也不再每拍 chmod，且没有 .tmp 残留
got=$(sh -c '
umask 022
'"$pub_fn"'
SLOG=/dev/null; now=1; pubfail_at=0
t=$(mktemp -d); mkdir -p "$t/tmp" "$t/ext"
OUT2="$t/tmp/fps.txt"; TMP2="$t/tmp/fps.txt.tmp"
OUT="$t/ext/fps.txt"; TMP="$t/ext/fps.txt.tmp"
publish "120 120 16 0.0 27 BAT"
printf "%s %s %s %s|" "$pub_tmp_ok" "$pub_ext_ok" "$(stat -c %a "$OUT2")" "$(stat -c %a "$OUT")"
cat "$OUT2" "$OUT" | tr "\n" "|"
publish "-- 0"
printf "%s %s %s|" "$pub_tmp_ok" "$pub_ext_ok" "$(stat -c %a "$OUT")"
cat "$OUT2" "$OUT" | tr "\n" "|"
ls "$t/tmp" "$t/ext" | grep -c "\.tmp$" | tr "\n" "|"
rm -rf "$t"')
perm_eq 'publish：新建 tmp 0644 / external 0664，二次发布原地覆盖且权限不变、无残留 .tmp' \
    '1 1 644 664|120 120 16 0.0 27 BAT|120 120 16 0.0 27 BAT|1 1 664|-- 0|-- 0|0|' "$got"

# mksh 稳态每拍外部进程数（Android /system/bin/sh 是 mksh：printf / mv / chmod 都会 fork 外部进程，
# CI 的 bash 自带内建 printf 所以测不出来）。纯内建假环境跑 40 拍，窗口取第 10–34 拍（25 拍）：
#   - 每拍外部命令均值 ≤ 4.5（1.8.15 实测 6.3：timeout + dumpsys + 2 个 awk + sleep + pidof/cat；
#     1.8.16 去掉每拍 date 与第二个 awk 后实测约 4.1）
#   - 稳态窗口里 printf / mv / chmod 一次都不出现
#   - 读数与 CSV 正常、不留 fpsd-dump.tmp
if command -v mksh >/dev/null 2>&1; then
    m="$tmp/mkshsim"
    rm -rf "$m"; mkdir -p "$m/bin" "$m/dlt" "$m/sdcard/Download" "$m/proc/4101" "$m/thermal/thermal_zone0" "$m/logbin"
    echo 27900 > "$m/thermal/thermal_zone0/temp"
    printf 'battery' > "$m/thermal/thermal_zone0/type"
    echo 0 > "$m/proc/4101/oom_score_adj"
    echo 0 > "$m/n"
    echo 1000.000 > "$m/clock_s"
    echo 0 > "$m/frames"
    cp "$root"/scripts/timestats_select.awk "$root"/scripts/top_activity.awk "$m/dlt/"
    sed -e "s#/data/local/tmp#$m/dlt#g" -e "s#/sdcard#$m/sdcard#g" \
        -e "s#/proc/uptime#$m/clock_s#g" "$root/scripts/fpsd.sh" > "$m/fpsd.sh"
    sed -i "s|^PROC_ROOT=.*|PROC_ROOT=$m/proc|" "$m/fpsd.sh"
    cat > "$m/bin/timeout" <<'FAKE'
#!/bin/sh
shift
exec "$@"
FAKE
    cat > "$m/bin/pidof" <<'FAKE'
#!/bin/sh
echo 4101
FAKE
    cat > "$m/bin/sleep" <<'FAKE'
#!/bin/sh
read -r n < "$SIMROOT/n"
n=$((n + 1)); echo "$n" > "$SIMROOT/n"
read -r c < "$SIMROOT/clock_s"
echo "$(( ${c%.*} + 1 )).${c#*.}" > "$SIMROOT/clock_s"
[ "$n" -ge "${LIMIT:-40}" ] && kill -TERM "$PPID" 2>/dev/null
exit 0
FAKE
    cat > "$m/bin/dumpsys" <<'FAKE'
#!/bin/sh
# 1.8.21 复审：启动探测 `dumpsys -t 1 -l` 认成支持，否则回退 timeout 会每拍多 fork 一个进程、稳态计数超限
[ "$*" = "-t 1 -l" ] && { echo "SurfaceFlinger"; exit 0; }
case "$*" in
    *-enable*) echo on > "$SIMROOT/ts_state"; exit 0 ;;
    *-disable*) echo off > "$SIMROOT/ts_state"; exit 0 ;;
    *-clear*) exit 0 ;;
    *-dump*) ;;
    *) exit 0 ;;
esac
st=""; [ -f "$SIMROOT/ts_state" ] && read -r st < "$SIMROOT/ts_state"
[ "$st" = "on" ] || exit 0
read -r f < "$SIMROOT/frames"; f=$((f + 120)); echo "$f" > "$SIMROOT/frames"
echo "displayRefreshRate = 120 fps"
echo "layerName = bb12000 SurfaceView[com.tencent.tmgp.dfm/com.epicgames.ue4.GameActivity](BLAST)#4002"
echo "totalFrames = $f"
echo "droppedFrames = 0"
echo "averageFPS = 120.000"
echo "present2present histogram is as below:"
echo "16ms=$f 33ms=0"
echo "desired2present histogram is as below:"
echo "20ms=$f 40ms=0"
FAKE
    chmod +x "$m/bin/timeout" "$m/bin/pidof" "$m/bin/sleep" "$m/bin/dumpsys"
    # 记录型包装器：每次外部命令调用记 "命令 拍号"（拍号取假 sleep 维护的计数，拍内不变）。
    # 包装器自己只用 dash 内建（read/echo/exec），不污染计数；awk 优先用 Android 同款 original-awk。
    awk_bin=$(command -v original-awk 2>/dev/null || command -v awk)
    for c in printf mv chmod date awk cat tr cp rm head mkdir wc pidof timeout dumpsys sleep; do
        case "$c" in
            pidof|timeout|dumpsys|sleep) real="$m/bin/$c" ;;
            awk) real="$awk_bin" ;;
            *) real=$(type -P "$c" 2>/dev/null || true) ;;
        esac
        [ -n "$real" ] || continue
        cat > "$m/logbin/$c" <<WRAP
#!/bin/sh
n=0; read -r n < "\$SIMROOT/n" 2>/dev/null || n=0
echo "$c \$n" >> "\$SIMROOT/ext.log"
exec "$real" "\$@"
WRAP
        chmod +x "$m/logbin/$c"
    done
    : > "$m/ext.log"
    ( cd "$m" && SIMROOT="$m" LIMIT=40 TEMP_ROOT="$m/thermal" PATH="$m/logbin:$m/bin:$PATH" \
        mksh ./fpsd.sh >/dev/null 2>&1 ) 2>/dev/null
    got=$(head -1 "$m/dlt/fps.txt")
    eq 'mksh 模拟：读数正常（管道 __end + 内建 echo/rename 全链路）' '120 120 16 0.0 27 BAT' "$got"
    got=$(awk '$2>=10 && $2<=34 {n++} END { print (n >= 75 && n/25 <= 4.5) ? "pass" : "fail " n }' "$m/ext.log")
    eq 'mksh 模拟：稳态每拍外部进程 ≤ 4.5（1.8.14 6.3 → 1.8.16 约 4.1）' 'pass' "$got"
    got=$(awk '($1=="printf" || $1=="mv" || $1=="chmod") && $2>=10 && $2<=34 {n++} END {print n+0}' "$m/ext.log")
    eq 'mksh 模拟：稳态窗口里没有外部 printf / mv / chmod' '0' "$got"
    got=$([ -e "$m/dlt/fpsd-dump.tmp" ] && echo exists || echo absent)
    eq 'mksh 模拟：不再生成 fpsd-dump.tmp（dump 直进管道）' 'absent' "$got"
    perm_eq 'mksh 模拟：tmp 镜像 644 / external 读数 664' '644 664' \
        "$(stat -c %a "$m/dlt/fps.txt" "$m/sdcard/Android/data/com.libai4hao.fpsoverlay/files/fps.txt" | tr '\n' ' ' | sed 's/ $//')"
    got=$(ls "$m"/sdcard/Download/DFM-FPS/*.csv 2>/dev/null | wc -l | tr -d ' ')
    eq 'mksh 模拟：CSV 正常写出' '1' "$got"
else
    printf 'SKIP  mksh 稳态进程数用例（本机没有 mksh；CI 会安装 mksh）\n'
fi

# ---------- 1.8.14：Android mksh 只有 32 位整数，uptime 毫秒会溢出 ----------
# 开机满 2147484 秒（约 24.85 天）后 秒数*1000 超出 2^31-1，在 32 位 mksh 里变负数（prevt>0 恒假、
# fps.txt 与 CSV 一行读数都写不出来，49.7 天回绕后才暂时恢复）。now_ms 必须返回"相对基点"的毫秒
# （从 10000 起算），不能拿绝对 uptime 毫秒做算术；mono_ms 另行字符串拼接，仍是绝对值。
sed -n '/^up_base_s=""/,/^}$/p' "$root/scripts/fpsd.sh" | sed "s#/proc/uptime#$tmp/clock_nowms#g" > "$tmp/now_ms.sh"
printf '2147483.750\n' > "$tmp/clock_nowms"
got=$(sh -c '. "$1"; now_ms; a=$ms_now; printf "2147484.250\n" > "$2"; now_ms; echo "$a $ms_now $mono_str"' \
    _ "$tmp/now_ms.sh" "$tmp/clock_nowms" 2>/dev/null)
eq '1.8.14 时钟：开机 24.85 天边界上毫秒按相对基点算（旧实现 秒数*1000 溢出成负数）' '10000 10500 2147484250' "$got"

# abs_ms_to_rel：__end 标记的绝对毫秒拆串换算到同一基点；早于基点的（uptime 倒退/旧标记）钳到 0 并按无效返回 1；非数字拒绝
sed -n '/^abs_ms_to_rel() {/,/^}$/p' "$root/scripts/fpsd.sh" > "$tmp/abs2rel.sh"
got=$(sh -c '. "$1"; up_base_s=3000000; up_base_f=500
             abs_ms_to_rel 3000000750; a=$rel_ms
             abs_ms_to_rel 3000001500; b=$rel_ms
             abs_ms_to_rel 2999999000; rc=$?; c=$rel_ms
             if abs_ms_to_rel 3000000abc; then d=ok; else d=rej; fi
             echo "$a $b $c $rc $d"' _ "$tmp/abs2rel.sh" 2>/dev/null)
eq '1.8.14 abs_ms_to_rel：绝对毫秒换算到基点 / 早于基点钳到 0 且返回失败 / 非数字拒绝' '250 1000 0 1 rej' "$got"

# 端到端：模拟时钟从 3000000.000s（开机约 34.7 天）起跑 12 拍，照常出读数；CSV mono_ms 仍是绝对毫秒
sim_setup up30d
sim_run up30d - 99999999999999 3000000.000 12
got=$(grep -c ',ok,' "$sim_csv")
[ "$got" -ge 5 ] && got='>=5'
eq '1.8.14 开机 30 天：照常出读数' '>=5' "$got"
got=$(awk '{ print ($1 ~ /^(110|120)$/ && $2==120 && $3==16 && $4=="0.0" && $5==27 && $6=="BAT") ? "ok" : $0 }' "$s/dlt/fps.txt")
eq '1.8.14 开机 30 天：浮层读数正常' 'ok' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" { if ($11 !~ /^[0-9]+$/ || $11 < 3000000000 || $11 >= 3000100000) bad=1; if (p != "" && $11 < p) bad=1; p=$11; n++ }
              END { print ((!bad && n >= 5) ? "ok" : "bad n=" n) }' "$sim_csv")
eq '1.8.14 开机 30 天：CSV mono_ms 仍是绝对值（3000 秒段）且单调' 'ok' "$got"
got=$(awk -F, 'NR>1{print NF}' "$sim_csv" | sort -u | tr '\n' ' ')
eq '1.8.14 开机 30 天：数据行仍是十二列' '12 ' "$got"

# 空闲期换基点：门槛降到 19 秒模拟时间（相对时钟从 10 秒起算）——离开游戏后的空闲拍（1010s，相对 20000ms）
# 触发一次换基点（写日志），切回游戏后照常出读数，CSV 的 mono_ms 仍是绝对毫秒、不断档、不回退。
# 原版没有 REBASE_MS / 换基点日志，会失败。
sim_setup rebase
sed -i 's|^REBASE_MS=.*|REBASE_MS=19000|' "$s/fpsd.sh"
sim_run rebase 1001500 1001500 1000.000 200 - com.tencent.tmgp.dfm 1012000
got=$(grep -c '空闲期时钟换基点' "$s/dlt/fpsd.log" 2>/dev/null)
eq '1.8.14 空闲期换基点：空闲期触发一次（切回后不再触发）' '1' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" && $11>=1012000 {n++} END {print (n>=3) ? "yes" : "no"}' "$sim_csv" 2>/dev/null)
eq '1.8.14 空闲期换基点：切回游戏后照常出读数' 'yes' "$got"
got=$(awk '{ print ($1 ~ /^(110|120)$/ && $2==120 && $3==16 && $4=="0.0" && $5==27 && $6=="BAT") ? "ok" : $0 }' "$s/dlt/fps.txt")
eq '1.8.14 空闲期换基点：浮层读数正常' 'ok' "$got"
got=$(awk -F, 'NR>1 && $5=="ok" { if ($11 !~ /^[0-9]+$/) bad=1; if (p != "" && $11 < p) bad=1; p=$11; n++ }
              END { print ((!bad && n >= 8) ? "ok" : "bad n=" n) }' "$sim_csv")
eq '1.8.14 空闲期换基点：mono_ms 绝对毫秒始终单调（换基点不打断）' 'ok' "$got"

# ---------- 1.8.15：每拍不再 fork date（mksh 内建 $EPOCHREALTIME + 每 60 秒 date 校准） ----------
# 抽 wall_hms_from_sec / wall_calibrate / wall_now 三个函数，在 dash 里把 EPOCHREALTIME 当普通变量
# 直接注入，date 用函数替身计数（调用一次 date_n+1，输出 $DATEVAL 里的一行 "epoch hms day"）。
sed -n '/^wall_hms_from_sec()/,/^}$/p' "$root/scripts/fpsd.sh" > "$tmp/wall_clock.sh"
sed -n '/^wall_calibrate()/,/^}$/p' "$root/scripts/fpsd.sh" >> "$tmp/wall_clock.sh"
sed -n '/^wall_now() {/,/^}$/p' "$root/scripts/fpsd.sh" >> "$tmp/wall_clock.sh"
eq '1.8.15 墙钟：三个函数都抽到了（fpsd.sh 改名会在这里报）' '3' "$(grep -c '() {$' "$tmp/wall_clock.sh")"
wall_case() {
    printf '%s\n' "$1" > "$tmp/wall_dateval"
    sh -c '
. "$1"; WALLT="$2/wall.tmp"; DATEVAL="$2/wall_dateval"; date_n=0
date() { date_n=$((date_n + 1)); cat "$DATEVAL"; }
step() { echo "$wall_hms $wall_day $wall_epoch $date_n"; }
EPOCHREALTIME=1798023600.500000 now=10000; wall_now; step
EPOCHREALTIME=1798023665.123456 now=30000; wall_now; step
printf "1798023730 21:42:10 20261223\n" > "$DATEVAL"
EPOCHREALTIME=1798023730.900000 now=70000; wall_now; step
' _ "$tmp/wall_clock.sh" "$tmp" 2>/dev/null | tr '\n' '|'
}
eq '1.8.15 墙钟：60 秒内各拍用内建值推算（不 fork date），到 60 秒校准点才调一次 date' \
   '21:40:00 20261223 1798023600 1|21:41:05 20261223 1798023665 1|21:42:10 20261223 1798023730 2|' \
   "$(wall_case '1798023600 21:40:00 20261223')"

# 跨本地午夜：日序号变了要立刻重校（拿新日期），不能把昨天的 YYYYMMDD 写进新一天的文件名
got=$(sh -c '
. "$1"; WALLT="$2/wall.tmp"; DATEVAL="$2/wall_dateval"; date_n=0
date() { date_n=$((date_n + 1)); cat "$DATEVAL"; }
printf "86486370 23:59:30 20261223\n" > "$DATEVAL"
EPOCHREALTIME=86486370.000000 now=10000; wall_now; echo "$wall_hms $wall_day $date_n"
printf "86486430 00:00:30 20261224\n" > "$DATEVAL"
EPOCHREALTIME=86486430.200000 now=12000; wall_now; echo "$wall_hms $wall_day $date_n"
' _ "$tmp/wall_clock.sh" "$tmp" 2>/dev/null | tr '\n' '|')
eq '1.8.15 墙钟：跨本地午夜立即重校（新日期 + 新日志行首秒）' '23:59:30 20261223 1|00:00:30 20261224 2|' "$got"

# 墙钟往回跳 >120s、或 EPOCHREALTIME 不可用（dash 等）时：前者重校，后者退回每拍 date
got=$(sh -c '
. "$1"; WALLT="$2/wall.tmp"; DATEVAL="$2/wall_dateval"; date_n=0
date() { date_n=$((date_n + 1)); cat "$DATEVAL"; }
printf "1798023600 21:40:00 20261223\n" > "$DATEVAL"
EPOCHREALTIME=1798023600.500000 now=10000; wall_now; echo "$wall_hms $date_n"
printf "1798020000 20:40:00 20261223\n" > "$DATEVAL"
EPOCHREALTIME=1798020000.500000 now=20000; wall_now; echo "$wall_hms $date_n"
printf "1798020060 20:41:00 20261223\n" > "$DATEVAL"
EPOCHREALTIME= now=30000; wall_now; echo "$wall_hms $date_n"
EPOCHREALTIME= now=40000; wall_now; echo "$wall_hms $date_n"
' _ "$tmp/wall_clock.sh" "$tmp" 2>/dev/null | tr '\n' '|')
eq '1.8.15 墙钟：校时回拨立即重校；无 EPOCHREALTIME 退回每拍 date（与旧 shell 兼容）' \
   '21:40:00 1|20:40:00 2|20:41:00 3|20:41:00 4|' "$got"

# date 整体失败时保留上一拍的值（不能把空串写进 CSV 时间列/文件名），且这次校准不算数、下一拍重试
got=$(sh -c '
. "$1"; WALLT="$2/wall.tmp"; DATEVAL="$2/wall_dateval"; date_n=0
date() { date_n=$((date_n + 1)); cat "$DATEVAL"; }
printf "1798023600 21:40:00 20261223\n" > "$DATEVAL"
EPOCHREALTIME=1798023600.500000 now=10000; wall_now; echo "$wall_hms $wall_day $date_n"
: > "$DATEVAL"
EPOCHREALTIME=1798023660.500000 now=70000; wall_now; echo "$wall_hms $wall_day $date_n"
' _ "$tmp/wall_clock.sh" "$tmp" 2>/dev/null | tr '\n' '|')
eq '1.8.15 墙钟：date 校准失败时保留上拍值（不写空串），下拍重试' '21:40:00 20261223 1|21:40:00 20261223 2|' "$got"

for f in "$root/scripts/fpsd.sh" "$root/scripts/fpsd_guard.sh"; do
    if sh -n "$f" 2>/dev/null; then
        pass=$((pass + 1)); printf 'PASS  语法检查 %s\n' "$(basename "$f")"
    else
        fail=$((fail + 1)); printf 'FAIL  语法检查 %s\n' "$(basename "$f")"
    fi
done

# 设备端按 LF 解析，CRLF 会让 shebang 变成 "/system/bin/sh\r"
for f in "$root/scripts/fpsd.sh" "$root/scripts/fpsd_guard.sh" \
         "$root/scripts/timestats_select.awk" "$root/scripts/top_activity.awk"; do
    if grep -q "$(printf '\r')" "$f"; then
        fail=$((fail + 1)); printf 'FAIL  换行检查 %s（存在 CRLF）\n' "$(basename "$f")"
    else
        pass=$((pass + 1)); printf 'PASS  换行检查 %s\n' "$(basename "$f")"
    fi
done

# 时间戳单调化：只吸收小幅回拨，跨天 / 长挂起后必须回到真实时间
sed -n '/^last_stamp=""/,/^}/p' "$root/scripts/fpsd.sh" > "$tmp/next_stamp.sh"
stamp_after() {
    sh -c '. "$1"; date() { echo "$FAKE"; }; last_stamp=$2; FAKE=$3; next_stamp; echo "$stamp_now"' \
        _ "$tmp/next_stamp.sh" "$1" "$2"
}
eq '时间戳：同一秒顺延' '12:00:01' "$(stamp_after 12:00:00 12:00:00)"
eq '时间戳：小幅回拨顺延' '12:00:01' "$(stamp_after 12:00:00 11:59:58)"
eq '时间戳：次日上午不沿用昨晚' '10:00:00' "$(stamp_after 23:00:00 10:00:00)"
eq '时间戳：闲置跨午夜' '00:00:30' "$(stamp_after 23:59:30 00:00:30)"

echo
echo "通过 $pass，失败 $fail"
[ "$fail" -eq 0 ] || exit 1
