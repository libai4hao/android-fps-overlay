# 从 `dumpsys activity activities` 的输出里取出前台 Activity 所在行。
#
# 用法：dumpsys activity activities | awk -f top_activity.awk
# 输出：topResumedActivity 那一行；没有（或为 null）时退回第一种其它写法的 resumed 行；
#       都没有则不输出。
#
# 为什么不能直接 grep -m1：不同 ROM/版本会同时输出 topResumedActivity= / mResumedActivity: /
# ResumedActivity: 多个字段，还可能分 Display 段各来一份。取"第一个匹配"可能正好是别的
# Display 的 resumed 行，前台判断就翻了。这里固定优先级：先 top，再退回其余写法。

{ line = tolower($0) }

line ~ /topresumedactivity/ {
    if (top == "") { top = $0 }
    next
}

line ~ /resumedactivity/ && fallback == "" { fallback = $0 }

END {
    pick = top
    if (pick == "" || tolower(pick) ~ /null[^a-z]*$/) { pick = fallback }
    if (pick != "") { print pick }
}
