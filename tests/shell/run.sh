#!/usr/bin/env bash
# 采集侧单元测试：只依赖 awk 与 sh，不需要手机。
#
#   bash tests/shell/run.sh
#
# 覆盖两个解析器（scripts/timestats.awk、scripts/fps_delta.awk）的取值、过滤与钳制，
# 以及两个 shell 脚本的语法与换行（CRLF 会让 #!/system/bin/sh 失效）。

set -u

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
parse="$root/scripts/timestats.awk"
fpsawk="$root/scripts/fps_delta.awk"
fixtures="$root/tests/fixtures"

pass=0
fail=0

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

# ---------- timestats.awk ----------

got=$(awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$fixtures/timestats_a.txt")
eq '真机样本：两个刷新率桶累加' '5564 1636 120:1588,60:48 111.8 0' "$got"

got=$(sed 's/$/\r/' "$fixtures/timestats_a.txt" | awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" | cut -d' ' -f2)
eq 'CRLF 输入也能解析' '1636' "$got"

got=$(awk -v pkg='com.tencent.tmgp.notexist' -f "$parse" "$fixtures/timestats_a.txt")
eq '包名不匹配时无输出' '' "$got"

got=$(printf '' | awk -v pkg='com.tencent.tmgp.dfm' -f "$parse")
eq '空输入无输出' '' "$got"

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

# ---------- 端到端：两份快照 -> 一次读数 ----------

a=$(awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$fixtures/timestats_a.txt")
b=$(awk -v pkg='com.tencent.tmgp.dfm' -f "$parse" "$fixtures/timestats_b.txt")
ta=$(echo "$a" | cut -d' ' -f2)
tb=$(echo "$b" | cut -d' ' -f2)
pb=$(echo "$a" | cut -d' ' -f3)
cb=$(echo "$b" | cut -d' ' -f3)
d=$((tb - ta))
eq '两份快照相减得到 118 帧差' '118' "$d"
eq '端到端读数与刷新率' '118 ok 120' "$(awk -v d="$d" -v t=1000 -v pb="$pb" -v cb="$cb" -f "$fpsawk")"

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
         "$root/scripts/timestats.awk" "$root/scripts/fps_delta.awk"; do
    if grep -q "$(printf '\r')" "$f"; then
        fail=$((fail + 1)); printf 'FAIL  换行检查 %s（存在 CRLF）\n' "$(basename "$f")"
    else
        pass=$((pass + 1)); printf 'PASS  换行检查 %s\n' "$(basename "$f")"
    fi
done

echo
echo "通过 $pass，失败 $fail"
[ "$fail" -eq 0 ] || exit 1
