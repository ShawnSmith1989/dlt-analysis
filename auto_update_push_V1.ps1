# ============================================================================
# 大乐透数据「本地自动更新 + 自动推送」脚本 V1
# ----------------------------------------------------------------------------
# 【背景 / 为什么需要这个脚本】
#   站点 www.ai3000.xin 是纯静态站点（Vercel 托管，绑定 GitHub 仓库
#   ShawnSmith1989/dlt-analysis）。线上的 data.js 是写死的文件，只有当
#   仓库有新提交触发 Vercel 重新构建时，线上数据才会更新。
#
#   原本靠 GitHub Actions 工作流 .github/workflows/auto-update-data.yml
#   每 6 小时跑一次 node update_data.js 并自动提交。但从 2026-11-04 起，
#   该工作流每次都在 "Update lottery data" 步骤失败（node 退出码 1）——
#   原因是数据源 webapi.sporttery.cn（体彩官方接口）与备用源
#   caipiao.eastmoney.com 都在中国境内，对 GitHub 海外 runner 的出口 IP
#   做了访问限制，两个源同时失败，脚本按设计以退出码 1 终止。
#   结果：没有新提交 -> Vercel 不重新部署 -> 线上数据冻结在 26126
#   (2026-11-04)，用户看到的现象就是“数据不更新了”。
#
# 【解决办法 / 本脚本作用】
#   改在用户本机（国内网络可正常访问体彩接口）定时执行：
#     1) 先 git pull --ff-only 同步远程最新（防止本地落后导致推送冲突）
#     2) 执行 node update_data.js 抓取最新开奖并合并进 data.js / dlt_all.txt
#     3) 如果 data.js 有变化，提交并 push 到 GitHub -> Vercel 自动重建部署
#     4) 全程写日志到 logs\auto_update.log，便于排查
#
# 【如何被调度】
#   Windows 计划任务 DLT_AutoUpdate_Push，每天 21:45 触发一次
#   （大乐透每周一/三/六 21:25 开奖，晚一点跑能拿到当天结果；
#     非开奖日运行时脚本检测到没有新数据会自动跳过提交，不会产生空提交）
#
# 【创建/修改记录】
#   2026-12-13 首次创建：修复线上数据中断问题（线上落后 16 期）。
# ============================================================================

# 注意：Windows PowerShell 5 会把原生命令(git/node)写到 stderr 的内容当作错误记录，
# 若设为 'Stop' 会在重定向 2>&1 时直接中断脚本（2026-12-13 试跑时踩过这个坑：
# git pull 输出被当成异常，导致重试逻辑没执行）。这里改为 'Continue'，
# 失败与否统一通过 $LASTEXITCODE 判断。
$ErrorActionPreference = 'Continue'

# 统一控制台输出编码为 UTF-8，避免 node 输出的中文在日志里显示成乱码
# （2026-12-13 首次定时运行后检查日志发现 node 的中文输出被按 ANSI 解码成了乱码）
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

# 工作目录：本脚本所在目录（即 GitHub 仓库 dlt-analysis 根目录）
$repoDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $repoDir

# 日志目录与日志文件（放在仓库内以便远程排查，logs 目录需加入 .gitignore 或忽略提交）
$logDir = Join-Path $repoDir 'logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
$logFile = Join-Path $logDir 'auto_update.log'

function Write-Log {
    param([string]$Message)
    $line = "[{0}] {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $logFile -Value $line -Encoding UTF8
    Write-Output $line
}

Write-Log "========== 开始自动更新 =========="

try {
    # ---------- 第 1 步：同步远程仓库 ----------
    # 说明：本机访问 GitHub 偶发 "Connection was reset"（2026-12-13 试跑时出现过），
    # 因此拉取与推送都加了 3 次重试，每次间隔 15 秒，避免网络瞬断导致整次任务失败。
    Write-Log "拉取远程最新提交 (git pull --ff-only)"
    # 2026-12-13 20:50 实测：github.com 偶发被阻断，git 默认连接超时长达 300 秒，
    # 一次失败就浪费 5 分钟。这里用 http.lowSpeedLimit/Time 让卡住的连接 30 秒内快速失败，
    # 从而能在总时限内多试几次。
    $pullOk = $false
    for ($i = 1; $i -le 5; $i++) {
        # 使用 --rebase --autostash：即使上次因断网留下了本地提交/未提交修改，
        # 网络恢复后也能自动变基合并，不会报 non-fast-forward
        $pullOutput = git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=30 pull --rebase --autostash origin main 2>&1 | Out-String
        $pullOutput = $pullOutput.Trim()
        Write-Log ("git pull 第 $i 次输出: " + $pullOutput)
        if ($LASTEXITCODE -eq 0) { $pullOk = $true; break }
        if ($i -lt 5) { Start-Sleep -Seconds 20 }
    }
    # 注意：拉取失败不再直接退出。本机访问 github.com 经常被间歇性阻断
    # （2026-12-13 22:00 前后实测 5 个官方 IP 全部失败），但体彩数据源是国内接口、
    # 本机可正常访问。因此拉取失败时仍然继续抓取数据并保存在本地，
    # 下次网络恢复时再由 --rebase 合并推送，避免因网络问题丢失当天数据。
    if (-not $pullOk) {
        Write-Log "警告: git pull 多次失败（大概率是 github.com 被阻断），继续执行数据抓取"
    }

    # ---------- 第 2 步：抓取并更新数据 ----------
    Write-Log "执行 node update_data.js"
    $nodeOutput = node update_data.js 2>&1 | Out-String
    Write-Log ("node 输出(末尾300字): " + $nodeOutput.Trim().Substring([Math]::Max(0, $nodeOutput.Trim().Length - 300)))

    $nodeExit = $LASTEXITCODE
    if ($nodeExit -ne 0) {
        Write-Log "数据更新失败（退出码 $nodeExit），本次不提交，保留线上现状"
        exit $nodeExit
    }

    # ---------- 第 3 步：检查是否有变化 ----------
    # 注意：只检查 data.js 与 dlt_all.txt，避免把其它未跟踪文件误提交
    $diff = git status --porcelain -- data.js dlt_all.txt
    if ([string]::IsNullOrWhiteSpace($diff)) {
        Write-Log "没有新数据，跳过提交与推送"
        Write-Log "========== 结束(无变化) =========="
        exit 0
    }

    # ---------- 第 4 步：提交并推送，触发 Vercel 重新部署 ----------
    Write-Log ("检测到数据变化: " + ($diff -replace "`n", " / "))
    git add data.js dlt_all.txt
    $commitMsg = "chore: auto update lottery data (local scheduled task)"
    git -c user.name="auto-updater" -c user.email="auto-updater@local" commit -m $commitMsg 2>&1 | Out-String | ForEach-Object { Write-Log ("git commit: " + $_.Trim()) }

    # 推送同样带重试（网络瞬断/被阻断场景），快速失败参数同拉取
    $pushOk = $false
    for ($i = 1; $i -le 5; $i++) {
        $pushOutput = git -c http.lowSpeedLimit=1 -c http.lowSpeedTime=30 push origin main 2>&1 | Out-String
        Write-Log ("git push 第 $i 次输出: " + $pushOutput.Trim())
        if ($LASTEXITCODE -eq 0) { $pushOk = $true; break }
        if ($i -lt 5) { Start-Sleep -Seconds 20 }
    }

    if (-not $pushOk) {
        Write-Log "警告: 推送连续 5 次失败（github.com 被阻断），本地提交已保留，下次运行会自动推送"
        Write-Log "========== 结束(待下次推送) =========="
        exit 0
    }

    Write-Log "推送完成，Vercel 将自动重新构建部署"
    Write-Log "========== 结束(已更新) =========="
}
catch {
    Write-Log ("脚本异常: " + $_.Exception.Message)
    Write-Log "========== 结束(异常) =========="
    exit 1
}
