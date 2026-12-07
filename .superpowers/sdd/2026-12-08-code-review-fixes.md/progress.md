# SDD ledger — plan: docs/superpowers/plans/2026-12-08-code-review-fixes.md
Pre-flight: no shared interfaces（Task 2 内部自产自销 Get-SmokeCheckState；其余任务互不依赖）
Branch: fix/code-review-20261208（自 main/449b522 切出）
Task 1: complete (commits 449b522..66feb03, tests: bash tests/shell/run.sh → 22/22 PASS)
Task 1 note: fpsd.sh 内 replace_all 'tf' 曾误伤 printf→printotal_frames（语法检查抓不到，靠 diff 核查发现并修复）；后续子串改名一律用带边界的方式
Task 2: complete (TDD: RED 25+4fail → GREEN 29/29; Get-SmokeCheckState 入 Common.ps1 纯函数区, start-mobile.ps1 自检改用状态对象并加 exit 1; PS5.1 parse 0 errors; commit: feat: 启动自检抽取为 Get-SmokeCheckState...)
Task 3: complete (OverlayService/BootReceiver/MainActivity 死分支无条件化并删 Build import; readFirstLine 提取共用; build-apk.ps1 -Jdk jdk-17.0.21.1 编译+签名通过; commit: refactor: minSdk 26...)
Task 4: complete (Get-AndroidSdkCandidateRoots 提取带 -SearchRoots 保序; Find-AndroidTool 去 .sh; build-apk.ps1 用 IsWindowsHost; Pester 全绿+parse 0 err; commit: refactor: SDK 候选列表去重...)
Task 5: complete (timestats.awk inb→in_layer/tf→total_frames+局限注释; 文档四处对齐 README:53/:79 troubleshooting:19/:48; fixture 输出不变 a=5148 120 122.8 6 b=5266 120 122.5 9; commit f6be1fe)
Task 6: complete (Pester 29/29; PS parse 0 errors; bash shell 22/22; build-apk.ps1 -Jdk jdk-17 编译签名通过; git log 5 提交 66feb03/02127a4/fe2a8f4/202ddd6/f6be1fe; 工作树仅剩 .superpowers/docs/superpowers 未跟踪)
Reviewer 修复: complete (Critical: 4 个 .ps1 编辑时丢 UTF-8 BOM 致 5.1 解析崩 → 补回并 5.1 实测 dot-source OK; Important: 补 ProcLine '0' 判失败用例; Minor: Common.ps1:186 ReadLine→Reading 注释、plan 顶部路径勘误。Pester 30/30, shell 22/22, parse 0 err; commit 8373914)
