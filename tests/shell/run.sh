#!/usr/bin/env bash
# 采集侧单元测试：只依赖 awk 与 sh，不需要手机。
#
#   bash tests/shell/run.sh
#
# 覆盖三个解析器（scripts/timestats.awk、select_layer.awk、fps_delta.awk）、前台 Activity
# 解析（scripts/top_activity.awk），以及两个 shell 脚本的语法与换行（CRLF 会让
# #!/system/bin/sh 失效）。

set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
parse="$root/scripts/timestats.awk"
sel="$root/scripts/select_layer.awk"
fpsawk="$root/scripts/fps_delta.awk"
actawk="$root/scripts/top_activity.awk"
fixtures="$root/tests/fixtures"

pass=0
fail=0

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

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

parse_of() { awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$fixtures/$1"; }

# ---------- timestats.awk：只解析，不选图层 ----------

got=$(parse_of timestats_a.txt)
eq '真机样本：两个刷新率桶累加' '5564 1636 120:1588,60:48 111.8 0' "$got"

got=$(sed 's/$/\r/' "$fixtures/timestats_a.txt" | awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" | cut -d' ' -f2)
eq 'CRLF 输入也能解析' '1636' "$got"

got=$(awk -v pkg='com.tencent.tmgp.notexist' -f "$parse" "$fixtures/timestats_a.txt")
eq '包名不匹配时无输出' '' "$got"

got=$(printf '' | awk -v pkg='com.tencent.tmgp.dfm' -f "$parse")
eq '空输入无输出' '' "$got"

# 双图层：4001 累计 50000（已停止出帧的旧实例），4002 累计 180（当前实例）
parse_of timestats_two_layers.txt > "$tmp/two.txt"
got=$(sort -n -k1,1 "$tmp/two.txt" | cut -d' ' -f1,2 | tr '\n' ' ')
eq '双图层：两个 SurfaceView 都报出来，窗口层不算' '4001 50000 4002 180 ' "$got"

got=$(grep -c '^4003 ' "$tmp/two.txt")
eq '窗口层（不带 SurfaceView）不进候选' '0' "$got"

# ---------- select_layer.awk：按帧差挑活跃图层 ----------

got=$(awk -v prev="$fixtures/timestats_two_layers_prev.txt" -v last=4001 -f "$sel" "$tmp/two.txt")
eq '双图层：选本秒出帧的新图层，而不是累计帧数最多的旧图层' '4002 180 120:180 120.0 0 120 120:60' "$got"

got=$(awk -v prev="$fixtures/timestats_old_only_prev.txt" -f "$sel" "$tmp/two.txt")
eq '新图层未出现在上一拍：选中它且帧差记 -' '4002 180 120:180 120.0 0 - -' "$got"

got=$(awk -v prev='' -f "$sel" "$tmp/two.txt")
eq '首拍无基线：退回累计帧数最多的图层（只为建基线）' '4001 50000 120:50000 121.0 7 - -' "$got"

# 计数器被 -clear 重置（帧数为负差）：按基线待建处理，输出 - 而不是负数
got=$(awk -v prev="$fixtures/timestats_reset_prev.txt" -f "$sel" "$tmp/two.txt")
eq '帧数为负差时不出读数（帧差记 -）' '4002 180 120:180 120.0 0 - -' "$got"

# ---------- fps_delta.awk ----------

calc() { awk -v d="$1" -v t="$2" -v hz="$3" -f "$fpsawk"; }

eq '正常一帧不差：118/1000ms' '118 ok 120' "$(calc 118 1000 120)"
eq '四舍五入到整数（118.75 -> 119）' '119 ok 120' "$(calc 475 4000 120)"
eq '超过刷新率被钳制' '120 clamp 120' "$(calc 130 1000 120)"
eq '刷新率未知时不钳制' '130 ok 0' "$(calc 130 1000 0)"
eq '采样间隔过短丢弃' '' "$(calc 118 100 120)"
eq '采样间隔过长丢弃' '' "$(calc 118 5000 120)"
eq '零帧记为卡顿' '0 stall 120' "$(calc 0 1000 120)"
eq '异常高值丢弃' '' "$(calc 190 1000 0)"
eq '边界 400ms 保留' '118 ok 120' "$(calc 47 400 120)"

# ---------- 端到端：三拍快照 -> 选图层 -> 帧差 -> 一次读数 ----------

# 第一拍（无基线）：4001=50000、4002=60，只能拿累计帧数建基线，不出读数
# 第二拍：4002 增长到 180 -> 切到新图层，用第 7 列（4002 在上一拍的分桶 120:60）当基线，
#         这一拍就能出读数，不再白丢一秒
# 第三拍：4002 增长到 300 -> 与第二拍同图层，出读数 120
sed 's/^totalFrames = 180$/totalFrames = 60/' "$fixtures/timestats_two_layers.txt" > "$tmp/t1.txt"
parse_of timestats_two_layers.txt > "$tmp/t2.txt"
sed 's/^totalFrames = 180$/totalFrames = 300/' "$fixtures/timestats_two_layers.txt" > "$tmp/t3.txt"
awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$tmp/t1.txt" > "$tmp/t1.parsed"
awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$tmp/t3.txt" > "$tmp/t3.parsed"

pick1=$(awk -v prev='' -f "$sel" "$tmp/t1.parsed")
pick2=$(awk -v prev="$tmp/t1.parsed" -v last=4001 -f "$sel" "$tmp/t2.txt")
pick3=$(awk -v prev="$tmp/t2.txt" -v last=4002 -f "$sel" "$tmp/t3.parsed")

eq '冷启动：只用累计帧数建基线' '4001' "$(echo "$pick1" | cut -d' ' -f1)"
eq '图层切换：改选新出帧的图层，帧差仍是 120' '4002 120' "$(echo "$pick2" | cut -d' ' -f1,6)"
eq '切换后保持同一图层' '4002 120' "$(echo "$pick3" | cut -d' ' -f1,6)"
eq '第 7 列给出所选图层上一拍的分桶' '120:60' "$(echo "$pick2" | cut -d' ' -f7)"

# 切层那一拍就能出读数：d 用本拍帧差，pb 用第 7 列（同一图层上一拍的分桶）
got=$(awk -v d="$(echo "$pick2" | cut -d' ' -f6)" -v t=1000 \
          -v pb="$(echo "$pick2" | cut -d' ' -f7)" -v cb="$(echo "$pick2" | cut -d' ' -f3)" \
          -f "$fpsawk")
eq '切层那一拍出读数（不再丢一秒）' '120 ok 120' "$got"

got=$(awk -v d="$(echo "$pick3" | cut -d' ' -f6)" -v t=1000 \
          -v pb="$(echo "$pick3" | cut -d' ' -f7)" -v cb="$(echo "$pick3" | cut -d' ' -f3)" \
          -f "$fpsawk")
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

# ---------- 脚本本身 ----------

for f in "$root/scripts/fpsd.sh" "$root/scripts/fpsd_guard.sh"; do
    if sh -n "$f" 2>/dev/null; then
        pass=$((pass + 1)); printf 'PASS  语法检查 %s\n' "$(basename "$f")"
    else
        fail=$((fail + 1)); printf 'FAIL  语法检查 %s\n' "$(basename "$f")"
    fi
done

# 设备端按 LF 解析，CRLF 会让 shebang 变成 "/system/bin/sh\r"
for f in "$root/scripts/fpsd.sh" "$root/scripts/fpsd_guard.sh" \
         "$root/scripts/timestats.awk" "$root/scripts/select_layer.awk" \
         "$root/scripts/fps_delta.awk" "$root/scripts/top_activity.awk"; do
    if grep -q "$(printf '\r')" "$f"; then
        fail=$((fail + 1)); printf 'FAIL  换行检查 %s（存在 CRLF）\n' "$(basename "$f")"
    else
        pass=$((pass + 1)); printf 'PASS  换行检查 %s\n' "$(basename "$f")"
    fi
done

echo
echo "通过 $pass，失败 $fail"
[ "$fail" -eq 0 ] || exit 1
