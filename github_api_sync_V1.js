// =============================================================================
// 文件: github_api_sync_V1.js
// 版本: V1（2026-12-13）
// -----------------------------------------------------------------------------
// 【背景 / 为什么会有这个脚本】
//   站点 www.ai3000.xin 由 Vercel 托管，仓库绑定 GitHub（ShawnSmith1989/dlt-analysis），
//   只有 GitHub 仓库有新提交，Vercel 才会重新构建并更新线上 data.js。
//
//   原本靠 GitHub Actions 每 6 小时跑 update_data.js 抓数据并提交，但海外 runner
//   访问不了国内体彩接口（webapi.sporttery.cn / caipiao.eastmoney.com），自 2026-11-04
//   起连续失败 39 天，导致线上数据冻结。
//   于是改成“本机（国内网络）定时抓取 + 推送”的方案（auto_update_push_V1.ps1）。
//
//   但实测本机访问 github.com 被 DNS 污染 / SNI 阻断：
//   2026-12-13 尝试 github.com 的 5 个官方 IP（140.82.113.4 / 114.4 / 112.4 /
//   20.27.177.113 / 20.205.243.166）全部连接失败，git pull / git push 大量报
//   "Recv failure: Connection was reset"，重试也经常失败。
//   而 api.github.com 一直可用（已用 GitHub PAT 调 /user 验证通过）。
//
//   所以本脚本作为 git 的兜底通道：直接用 GitHub REST API（api.github.com）读写
//   仓库里的数据文件，完全绕开被阻断的 github.com 域名。
//
// 【两种模式】
//   pull 模式：git pull 失败时使用。用 API 读取远程 data.js，解析出期号数据，
//              与本地 data.js 按“期号并集”合并（同一期号以本地为准，避免覆盖
//              本地 rawData 格式），远程多出来的缺失期号才写入本地，无变化不写文件。
//   push 模式：git push 失败时使用。把本地文件内容通过 Git Data API 提交到 main 分支，
//              远程内容与本地一致的文件自动跳过；全部一致则不产生空提交。
//              默认推送 data.js 与 dlt_all.txt，也支持在命令行额外指定文件路径。
//
// 【用法】
//   node github_api_sync_V1.js pull
//   node github_api_sync_V1.js push
//   node github_api_sync_V1.js push data.js dlt_all.txt auto_update_push_V1.ps1 github_api_sync_V1.js
//
// 【环境变量】
//   GH_TOKEN      必填。GitHub PAT（由 auto_update_push_V1.ps1 从 Windows 凭据管理器
//                 用 git credential fill 读取后注入，脚本内绝不打印 token）。
//   GH_REPO_OWNER 可选，默认 ShawnSmith1989
//   GH_REPO_NAME  可选，默认 dlt-analysis
//   GH_BRANCH     可选，默认 main
//
// 【退出码】
//   0 成功（包括“无变化跳过”）；1 执行失败；2 参数/环境错误（如缺少 token）。
//
// 【实现要点 / 踩坑记录】
//   1) 推送为什么用 Git Data API（blobs + trees + commits + ref）而不是 Contents API：
//      Contents API 单文件有约 1MB 的限制，data.js 已接近 700KB，随时间增长很容易
//      超限；Git Data API 的 blob 支持大文件，而且一次可以把多个文件打包成同一个
//      提交（data.js 与 dlt_all.txt 不会出现“只推成功一半”的不一致状态）。
//   2) 比较远程/本地内容时必须先做换行归一化：git 在 Windows 上可能按 core.autocrlf
//      转换行尾，直接字符串比较会把“内容相同”误判成“有差异”，从而产生无意义的提交。
//      因此比较前把 CRLF 统一成 LF，并去掉末尾多余换行。
//   3) 更新分支引用用 force=false：一旦远程在此期间被别人（例如 GitHub Actions、
//      另一台机器）先提交了，API 会返回 422 非快进错误，我们直接失败退出，
//      等下一次计划任务重新拉取再推，避免覆盖别人的提交。
//   4) 所有日志都不打印 token，也不打印请求头；错误信息只截取响应正文前 300 字。
//   5) Node 自带模块实现（https / fs / path），不依赖第三方包，避免线上/本机
//      没有 npm install 时跑不起来。
// =============================================================================

const https = require('https');
const fs = require('fs');
const path = require('path');

// 复用 update_data.js 已实现的合并逻辑（按期号去重、交集以旧数据为准、降序排序），
// 遵循“已有逻辑直接复用、不重复开发”的原则。
// require 该模块只会执行常量与函数定义，不会触发网络请求（网络请求在 main 判断里）。
const { mergeData } = require('./update_data.js');

// ------------------------------ 基础配置 -----------------------------------
const OWNER = process.env.GH_REPO_OWNER || 'ShawnSmith1989';
const REPO = process.env.GH_REPO_NAME || 'dlt-analysis';
const BRANCH = process.env.GH_BRANCH || 'main';
const TOKEN = process.env.GH_TOKEN || '';

// 数据文件路径（与本脚本同目录）
const DATA_FILE = path.join(__dirname, 'data.js');
const RAW_FILE = path.join(__dirname, 'dlt_all.txt');

// data.js 中的导出尾部：与 update_data.js 的 updateDataFiles() 保持完全一致，
// 否则两边写出的文件格式不同，会造成 git 里出现“无意义的整文件改动”。
const DATA_JS_TAIL = `
// 导出数据（不同模块系统）
if (typeof module !== 'undefined' && module.exports) {
    module.exports = lotteryData;
} else if (typeof window !== 'undefined') {
    window.lotteryData = lotteryData;
}
`;

function log(msg) {
    console.log(`[github-api-sync] ${msg}`);
}

// --------------------------- GitHub REST 请求封装 ---------------------------
// 统一处理 https 请求、超时、JSON 解析。rawAccept 为 true 时按纯文本返回
// （读取文件内容时用 application/vnd.github.raw，避免再解 base64）。
function apiRequest(method, apiPath, body, rawAccept) {
    return new Promise((resolve, reject) => {
        const payload = body === undefined ? null : JSON.stringify(body);
        const headers = {
            'User-Agent': 'dlt-auto-updater/1.0',
            'Accept': rawAccept ? 'application/vnd.github.raw' : 'application/vnd.github+json',
            'X-GitHub-Api-Version': '2022-11-28',
            'Authorization': 'Bearer ' + TOKEN
        };
        if (payload) {
            headers['Content-Type'] = 'application/json';
            headers['Content-Length'] = Buffer.byteLength(payload);
        }

        const req = https.request(
            { hostname: 'api.github.com', port: 443, path: apiPath, method: method, headers: headers },
            (res) => {
                let data = '';
                res.setEncoding('utf8');
                res.on('data', (chunk) => { data += chunk; });
                res.on('end', () => {
                    let json = null;
                    if (!rawAccept && data) {
                        try { json = JSON.parse(data); } catch (e) { json = null; }
                    }
                    resolve({ status: res.statusCode, text: data, json: json });
                });
            }
        );

        // 45 秒超时：api.github.com 一般 1~2 秒返回，超时说明网络异常，快速失败
        req.setTimeout(45000, () => {
            req.destroy();
            reject(new Error('请求超时(45s): ' + method + ' ' + apiPath));
        });
        req.on('error', (err) => {
            reject(new Error('网络请求失败: ' + err.message));
        });
        if (payload) { req.write(payload); }
        req.end();
    });
}

// 非 2xx 响应统一抛错（附 GitHub 返回的 message，便于判断是 401 token 失效、
// 403 权限/限流、404 分支或文件不存在、422 非快进冲突）。
function ensureOk(res, action) {
    if (res.status >= 200 && res.status < 300) { return res; }
    let detail = '';
    if (res.json && res.json.message) {
        detail = res.json.message;
    } else {
        detail = String(res.text || '').slice(0, 300);
    }
    throw new Error(action + ' 失败: HTTP ' + res.status + ' ' + detail);
}

// 读取远程文件纯文本内容；文件不存在返回 null（不当作错误）。
function fetchRemoteFile(filePath) {
    const encodedPath = filePath.split('/').map(encodeURIComponent).join('/');
    return apiRequest('GET', `/repos/${OWNER}/${REPO}/contents/${encodedPath}?ref=${BRANCH}`, undefined, true)
        .then((res) => {
            if (res.status === 404) {
                log(`远程不存在文件 ${filePath}`);
                return null;
            }
            ensureOk(res, `读取远程 ${filePath}`);
            return res.text;
        });
}

// 换行归一化：比较内容是否“实质相同”，避免 CRLF/末尾换行差异导致误判。
function normalize(text) {
    return String(text).replace(/\r\n/g, '\n').replace(/\r/g, '\n').replace(/\n+$/g, '');
}

// ----------------------------- 本地数据读写 ---------------------------------
function parseDataJs(content) {
    const match = String(content).match(/const lotteryData = (\[[\s\S]*?\]);/);
    if (!match || !match[1]) {
        throw new Error('data.js 内容里找不到 lotteryData 数组（格式可能被改动）');
    }
    const parsed = JSON.parse(match[1]);
    if (!Array.isArray(parsed)) {
        throw new Error('lotteryData 不是数组');
    }
    return parsed;
}

function readLocalData() {
    if (!fs.existsSync(DATA_FILE)) { return []; }
    return parseDataJs(fs.readFileSync(DATA_FILE, 'utf8'));
}

// 写出 data.js 与 dlt_all.txt（格式与 update_data.js 完全一致）
function writeDataFiles(mergedData) {
    const jsContent = '// 大乐透历史数据\n' +
        '// 自动更新于 ' + new Date().toISOString() + '\n\n' +
        'const lotteryData = ' + JSON.stringify(mergedData, null, 2) + ';\n' +
        DATA_JS_TAIL;
    fs.writeFileSync(DATA_FILE, jsContent, 'utf8');

    const rawLines = mergedData.map((item) =>
        item.rawData || `${item.period} ${item.date} ${item.frontNumbers.join(' ')} ${item.backNumbers.join(' ')}`
    );
    fs.writeFileSync(RAW_FILE, rawLines.join('\n'), 'utf8');
}

// -------------------------------- pull 模式 ---------------------------------
// 用途：git pull 被阻断时，用 API 把远程 data.js 合并进本地。
// 规则：按期号并集；同一期号保留本地版本；只有远程存在本地缺失的期号时才写文件，
//       从而避免“每跑一次 script 都改时间戳、制造空改动”。
async function pullMode() {
    log('==== 开始 API 拉取（pull） ====');
    const remoteText = await fetchRemoteFile('data.js');
    if (remoteText === null) {
        log('远程没有 data.js，跳过合并');
        return 0;
    }

    let remoteData;
    try {
        remoteData = parseDataJs(remoteText);
    } catch (err) {
        log('远程 data.js 解析失败: ' + err.message);
        return 1;
    }

    const localData = readLocalData();
    log(`本地 ${localData.length} 条，远程 ${remoteData.length} 条`);

    // mergeData(existing, new)：new 里与 existing 同期号的会被过滤掉（本地优先），
    // 返回的 newCount 就是“远程比本地多出来的期号数量”。
    const result = mergeData(localData, remoteData);
    if (result.newCount === 0) {
        log('本地已包含远程全部期号，无需写文件');
        return 0;
    }

    writeDataFiles(result.mergedData);
    log(`已把远程缺失的 ${result.newCount} 条期号合并进本地 data.js / dlt_all.txt，合并后共 ${result.mergedData.length} 条`);
    return 0;
}

// -------------------------------- push 模式 ---------------------------------
// 用途：git push 被阻断时，用 Git Data API 把本地文件一次性提交到 main。
// 步骤：取分支 head -> 取 base tree -> 内容不同的文件建 blob -> 建 tree -> 建 commit
//       -> 更新 ref（force=false，防止覆盖别人新提交）。
async function pushMode(filePaths) {
    log('==== 开始 API 推送（push） ====');

    // 1) 当前分支 head
    const refRes = ensureOk(
        await apiRequest('GET', `/repos/${OWNER}/${REPO}/git/ref/heads/${BRANCH}`),
        '读取分支 head'
    );
    const headSha = refRes.json.object.sha;
    log(`远程 ${BRANCH} 当前 head: ${headSha.slice(0, 7)}`);

    // 2) head 对应的 tree（作为本次提交的 base_tree，保留其它所有文件）
    const commitRes = ensureOk(
        await apiRequest('GET', `/repos/${OWNER}/${REPO}/git/commits/${headSha}`),
        '读取 head 提交'
    );
    const baseTreeSha = commitRes.json.tree.sha;

    // 3) 逐个文件比较内容，有差异才建 blob
    const treeEntries = [];
    const changedFiles = [];
    for (const fp of filePaths) {
        const localPath = path.join(__dirname, fp);
        if (!fs.existsSync(localPath)) {
            log(`跳过本地不存在的文件 ${fp}`);
            continue;
        }
        const localText = fs.readFileSync(localPath, 'utf8');
        const remoteText = await fetchRemoteFile(fp); // 404 返回 null

        if (remoteText !== null && normalize(remoteText) === normalize(localText)) {
            log(`${fp} 远程与本地内容一致，跳过`);
            continue;
        }

        const blobRes = ensureOk(
            await apiRequest('POST', `/repos/${OWNER}/${REPO}/git/blobs`, {
                content: Buffer.from(localText, 'utf8').toString('base64'),
                encoding: 'base64'
            }),
            `创建 blob ${fp}`
        );
        treeEntries.push({ path: fp.split(path.sep).join('/'), mode: '100644', type: 'blob', sha: blobRes.json.sha });
        changedFiles.push(fp);
        log(`${fp} 内容有差异，已创建 blob ${blobRes.json.sha.slice(0, 7)}`);
    }

    if (treeEntries.length === 0) {
        log('所有目标文件远程均已一致，无需推送（不产生空提交）');
        return 0;
    }

    // 4) 建 tree
    const treeRes = ensureOk(
        await apiRequest('POST', `/repos/${OWNER}/${REPO}/git/trees`, {
            base_tree: baseTreeSha,
            tree: treeEntries
        }),
        '创建 tree'
    );

    // 5) 建 commit（父提交为远程当前 head）
    const nowIso = new Date().toISOString();
    const message = `chore: 通过 GitHub API 同步数据 (${nowIso})\n\n由本机计划任务 DLT_AutoUpdate_Push 在 github.com 被阻断时兜底推送。\n文件: ${changedFiles.join(', ')}`;
    const newCommitRes = ensureOk(
        await apiRequest('POST', `/repos/${OWNER}/${REPO}/git/commits`, {
            message: message,
            tree: treeRes.json.sha,
            parents: [headSha]
        }),
        '创建 commit'
    );
    const newCommitSha = newCommitRes.json.sha;

    // 6) 更新分支引用。force=false：如果远程在此期间已被别人推进，会返回 422，
    //    此时宁可失败（等下次计划任务重新 pull 再推），也绝不强推覆盖。
    try {
        ensureOk(
            await apiRequest('PATCH', `/repos/${OWNER}/${REPO}/git/refs/heads/${BRANCH}`, {
                sha: newCommitSha,
                force: false
            }),
            '更新分支引用'
        );
    } catch (err) {
        if (err.message.indexOf('HTTP 422') >= 0) {
            log('远程分支在此期间有了新提交（非快进），本次放弃推送，下次计划任务会重试');
            return 1;
        }
        throw err;
    }

    log(`API 推送成功: ${changedFiles.join(' / ')} -> 提交 ${newCommitSha.slice(0, 7)}`);
    // 输出机器可读标记，方便 auto_update_push_V1.ps1 用正则确认“API 推送真的成功”，
    // 而不是仅凭退出码 0（退出码 0 也可能是“内容一致、无需推送”）。
    console.log('API_PUSH_COMMIT_SHA=' + newCommitSha);
    return 0;
}

// ----------------------------------- main -----------------------------------
function printUsage() {
    console.log('用法:');
    console.log('  node github_api_sync_V1.js pull                 # API 拉取远程 data.js 并合并');
    console.log('  node github_api_sync_V1.js push [文件...]        # API 推送（默认 data.js dlt_all.txt）');
    console.log('环境变量: GH_TOKEN(必填), GH_REPO_OWNER/GH_REPO_NAME/GH_BRANCH(可选)');
}

async function main() {
    const mode = (process.argv[2] || '').toLowerCase();

    if (!mode || mode === '-h' || mode === '--help' || mode === 'help') {
        printUsage();
        return 2;
    }
    if (!TOKEN) {
        // 注意：不能把 token 打到日志，这里只提示缺失
        console.error('缺少环境变量 GH_TOKEN（需要 GitHub Personal Access Token），请由计划任务脚本注入');
        return 2;
    }
    if (mode === 'pull') {
        return await pullMode();
    }
    if (mode === 'push') {
        const files = process.argv.slice(3);
        return await pushMode(files.length > 0 ? files : ['data.js', 'dlt_all.txt']);
    }
    console.error('未知模式: ' + mode);
    printUsage();
    return 2;
}

main()
    .then((code) => { process.exitCode = code; })
    .catch((err) => {
        console.error('[github-api-sync] 执行失败: ' + err.message);
        process.exitCode = 1;
    });
