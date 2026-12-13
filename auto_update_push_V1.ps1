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
#   2026-12-13 升级 V1.1：接入 github_api_sync_V1.js 的 GitHub API 兜底。
#     背景：实测 github.com 被 DNS 污染/SNI 阻断（5 个官方 IP 全部失败），
#     git pull / git push 经常失败；但 api.github.com 一直可用。因此把 API 作为
#     git 之后的第二通道：
#       - git pull 失败 -> 用 API 拉取远程 data.js，合并缺失期号进本地
#       - git push 失败 -> 用 API 直接提交 data.js / dlt_all.txt，触发 Vercel 部署
#     另外补充：变基遇到 data.js/dlt_all.txt 冲突时自动保留本地数据并继续，
#     避免“API 已推送相同数据、本地提交却在 rebase 时卡住”的问题。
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

# ---------- 第 0 步：获取 GitHub Token（API 兜底通道的凭证） ----------
# 【背景】github.com 被阻断时 git 无法拉取/推送，但 api.github.com 可用，
# 兜底脚本 github_api_sync_V1.js 需要一个 Personal Access Token。
# 【做法】仓库之前用 Git Credential Manager 推送过，token 已存在 Windows 凭据管理器，
# 这里用 git credential fill 读取（非交互，不会弹窗）。
# 【踩坑 1】token 只能放进环境变量给子进程，绝不能写进日志或命令行参数。
# 【踩坑 2（2026-12-13 实测）】最初用 PowerShell 管道
#   （@('protocol=https','host=github.com','') | git credential fill）在交互终端里能取到
#   token，但用计划任务/子进程方式运行时，管道内容送不进 git 的 stdin，git 直接报
#   "fatal: refusing to work with credential missing protocol field"（退出码 128）。
#   改用 Start-Process + 输入/输出文件重定向（不依赖管道），子进程里也稳定可用。
# 【踩坑 3】凭据输出行末可能带 \r，必须 Trim()，否则 HTTP 认证头带回车会 401。
$env:GH_TOKEN = ''
$credIn  = Join-Path $env:TEMP 'dlt_gh_cred_in.txt'
$credOut = Join-Path $env:TEMP 'dlt_gh_cred_out.txt'
$credErr = Join-Path $env:TEMP 'dlt_gh_cred_err.txt'
try {
    [System.IO.File]::WriteAllText($credIn, "protocol=https`nhost=github.com`n`n", (New-Object System.Text.ASCIIEncoding))
    $credProc = Start-Process -FilePath 'git' -ArgumentList 'credential', 'fill' `
        -RedirectStandardInput $credIn -RedirectStandardOutput $credOut -RedirectStandardError $credErr `
        -NoNewWindow -Wait -PassThru
    $credLines = Get-Content -Path $credOut -ErrorAction SilentlyContinue
    $pwdLine = ($credLines | Where-Object { $_ -match '^password=' } | Select-Object -First 1)
    if ($pwdLine) {
        $env:GH_TOKEN = ($pwdLine -replace '^password=', '').Trim()
        Write-Log ("已获取 GitHub token（长度 " + $env:GH_TOKEN.Length + "，内容不记录日志），API 兜底可用")
    } else {
        Write-Log ("警告: 未能获取 GitHub token（git 退出码 " + $credProc.ExitCode + "），API 兜底不可用（只能依赖 git）")
    }
} catch {
    Write-Log ("读取 GitHub 凭据异常: " + $_.Exception.Message)
} finally {
    # 及时删除临时文件：token 不允许留在磁盘上
    Remove-Item $credIn, $credOut, $credErr -Force -ErrorAction SilentlyContinue
}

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

        # 【V1.1 新增】变基冲突自动处理（只处理数据文件）：
        # 场景：之前 git push 失败时改用 API 推送了数据，本地仍留有内容相同的提交；
        # 网络恢复后 git pull --rebase 重放这些提交时可能产生冲突。
        # data.js / dlt_all.txt 是脚本生成物，保留本地（更完整）一侧再继续即可，
        # 避免整个自动更新被一次冲突永久卡死。
        $rebaseMergeDir = Join-Path $repoDir '.git\rebase-merge'
        if (Test-Path $rebaseMergeDir) {
            $unmerged = ((git diff --name-only --diff-filter=U) | Out-String).Trim()
            Write-Log ("检测到变基冲突，冲突文件: " + $unmerged)
            $conflictList = @($unmerged -split "`n" | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            $onlyData = $true
            foreach ($cf in $conflictList) {
                $cfName = ($cf -replace '/', '\').Trim()
                if ($cfName -and ($cfName -ne 'data.js') -and ($cfName -ne 'dlt_all.txt')) { $onlyData = $false }
            }
            if ($onlyData -and $conflictList.Count -gt 0) {
                # 变基过程中：theirs = 正在被重放的本地提交，ours = 远程上游
                foreach ($cf in $conflictList) {
                    $cfClean = $cf.Trim()
                    git checkout --theirs -- $cfClean 2>&1 | Out-Null
                    git add $cfClean
                }
                # 用 true 代替编辑器，避免 rebase --continue 卡在编辑提交信息
                $env:GIT_EDITOR = 'true'
                $continueOut = git rebase --continue 2>&1 | Out-String
                Write-Log ("git rebase --continue: " + $continueOut.Trim())
                if ($LASTEXITCODE -eq 0) { $pullOk = $true; break }
            }
            # 冲突涉及代码文件或仍无法继续：中止本次变基，保留本地提交，后面重试
            git rebase --abort 2>&1 | Out-Null
            Write-Log "已中止本次变基（git rebase --abort），保留本地提交，下次再试"
        }

        if ($i -lt 5) { Start-Sleep -Seconds 20 }
    }
    # 注意：拉取失败不再直接退出。本机访问 github.com 经常被间歇性阻断
    # （2026-12-13 22:00 前后实测 5 个官方 IP 全部失败），但体彩数据源是国内接口、
    # 本机可正常访问。因此拉取失败时仍然继续抓取数据并保存在本地，
    # 下次网络恢复时再由 --rebase 合并推送，避免因网络问题丢失当天数据。
    if (-not $pullOk) {
        Write-Log "警告: git pull 多次失败（大概率是 github.com 被阻断），尝试 GitHub API 拉取兜底"
        # 【V1.1 新增】API 拉取兜底：只把远程 data.js 里本地缺失的期号合并进来，
        # 不产生本地提交；之后若抓到新数据，git commit 会把这些变化一起带上。
        if ($env:GH_TOKEN) {
            $apiPullOutput = node github_api_sync_V1.js pull 2>&1 | Out-String
            Write-Log ("API 拉取输出: " + $apiPullOutput.Trim())
            if ($LASTEXITCODE -eq 0) {
                Write-Log "API 拉取完成，继续执行数据抓取"
            } else {
                Write-Log "警告: API 拉取失败（退出码 $LASTEXITCODE），继续使用本地数据抓取"
            }
        } else {
            Write-Log "未获取到 token，跳过 API 拉取兜底，继续使用本地数据抓取"
        }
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
        Write-Log "警告: git push 连续 5 次失败（github.com 被阻断），尝试 GitHub API 推送兜底"
        # 【V1.1 新增】API 推送兜底：通过 api.github.com 直接提交 data.js / dlt_all.txt，
        # 效果等同 git push（Vercel 会重新构建），但绕开被阻断的 github.com。
        if ($env:GH_TOKEN) {
            $apiPushOutput = node github_api_sync_V1.js push data.js dlt_all.txt 2>&1 | Out-String
            Write-Log ("API 推送输出: " + $apiPushOutput.Trim())
            # 注意：退出码 0 也可能是“远程内容已一致、无需推送”，必须同时匹配提交标记，
            # 否则会把“没推送”误判为“已推送”。
            if ($apiPushOutput -match 'API_PUSH_COMMIT_SHA=') {
                $pushOk = $true
                Write-Log "已通过 API 推送 data.js / dlt_all.txt，Vercel 将自动重新构建部署"
            } else {
                Write-Log "警告: API 推送未产生新提交（可能内容已一致或失败），本地提交已保留，下次运行会重试"
            }
        } else {
            Write-Log "未获取到 token，跳过 API 推送兜底；本地提交已保留，下次运行会自动推送"
        }
    }

    if (-not $pushOk) {
        Write-Log "========== 结束(待下次推送) =========="
        exit 0
    }

    Write-Log "========== 结束(已更新) =========="
}
catch {
    Write-Log ("脚本异常: " + $_.Exception.Message)
    Write-Log "========== 结束(异常) =========="
    exit 1
}
