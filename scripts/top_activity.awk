# 从 `dumpsys activity activities` 的输出里取出前台 Activity 所在行。
#
# 用法：dumpsys activity activities | awk -f top_activity.awk
# 输出：topResumedActivity 那一行；没有（或为 null）时退回其它 resumed 写法；再没有
#       （少数 ROM 只打窗口焦点）才退回 mCurrentFocus / mFocusedApp；都没有则不输出。
#
# 为什么不能直接 grep -m1：不同 ROM/版本会同时输出 topResumedActivity= / mResumedActivity: /
# ResumedActivity: 多个字段，还可能分 Display 段各来一份。取"第一个匹配"可能正好是别的
# Display 的 resumed 行，前台判断就翻了。这里固定优先级：先 top，再退回其余写法，最后才是焦点。
#
# 焦点为什么排在最后：输入法、权限对话框、系统弹窗都会抢走窗口焦点，而游戏进程此时仍是
# resumed。它只在"一条 resumed 行都没有"的 dump 上兜底（个别精简 / 魔改 ROM 会裁掉那几行），
# 不能拿它抢前两档的位置——否则弹出个系统对话框就会让浮层以为游戏退到后台。

{ line = tolower($0) }

line ~ /topresumedactivity/ {
    if (top == "") { top = $0 }
    next
}

line ~ /resumedactivity/ && fallback == "" { fallback = $0 }

line ~ /mcurrentfocus|mfocusedapp/ && focus == "" { focus = $0 }

# `topResumedActivity=null` 这种占位行没有包名，当成"没有"
function usable(s) {
    return s != "" && tolower(s) !~ /null[^a-z]*$/
}

END {
    pick = top
    if (!usable(pick)) { pick = fallback }
    if (!usable(pick)) { pick = focus }
    if (pick != "") { print pick }
}
