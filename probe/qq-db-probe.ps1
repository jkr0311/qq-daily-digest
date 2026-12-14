# QQ 本地数据库离线解析探针 · 主脚本
# ============================================================
# 设计红线：全程不联网、不注入、不碰协议、不写原库。
#   数据库只复制副本、在副本上解密；取钥只读内存扫描。
#   密钥只写在本机探针目录的 key.txt，绝不外发。
# 用法：双击 run-probe.bat
# 前置：QQ NT 已登录；config.json 已按 config.example.json 填好群号白名单；
#       首次使用先跑 install-python.ps1 装便携 Python + sqlcipher3-wheels。
# 产物（全部留在本目录）：
#   probe-result.txt / probe-log.txt   本次结果与日志
#   snapshot\                          数据库副本（原库只读、未写入）
#   key.txt                            16 字符密钥（仅本机）
#   export\<群号>.jsonl                白名单群消息导出
#   export\files-manifest.jsonl        群文件清单；已下载文件复制到 export\files\<群号>\
# ============================================================
$ErrorActionPreference = 'Continue'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$ProbeDir  = $PSScriptRoot
$LogFile   = Join-Path $ProbeDir 'probe-log.txt'
$ResultFile= Join-Path $ProbeDir 'probe-result.txt'
$SnapDir   = Join-Path $ProbeDir 'snapshot'
$ExportDir = Join-Path $ProbeDir 'export'

$Global:StepResults = New-Object System.Collections.Generic.List[string]
$Global:Failed = $false

function Log([string]$s) {
    $ts = Get-Date -Format 'HH:mm:ss'
    $line = "[$ts] $s"
    Write-Host $line
    Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8
}
function Step([string]$name, [bool]$ok, [string]$detail) {
    $mark = if ($ok) { 'PASS' } else { 'FAIL' }
    $line = "[$mark] $name :: $detail"
    $Global:StepResults.Add($line)
    Log $line
    if (-not $ok) { $Global:Failed = $true }
}
function MaskKey([string]$k) {
    if ($k.Length -le 4) { return '****' }
    return $k.Substring(0,2) + '****' + $k.Substring($k.Length-2,2)
}

'' | Out-File $LogFile -Encoding utf8
'' | Out-File $ResultFile -Encoding utf8
Log 'QQ 本地数据库离线解析探针开始'
Log ("探针目录: $ProbeDir")

# ---------- Step 0: 前置检查 ----------
$qqProc = Get-Process QQ -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 } | Select-Object -First 1
$qqVerRoot = 'C:\Program Files\Tencent\QQNT\versions'
$qqVerDir = $null
if (Test-Path $qqVerRoot) {
    $qqVerDir = (Get-ChildItem $qqVerRoot -Directory | Sort-Object Name -Descending | Select-Object -First 1).FullName
}
$verOk = $null -ne $qqVerDir
Step 'S0 QQ已登录运行' ($null -ne $qqProc) $(if ($qqProc) { "QQ 进程 PID=$($qqProc.Id)" } else { '未找到带主窗口的 QQ 进程（请先登录 QQ 再跑探针）' })
Step 'S0 QQ版本目录' $verOk $(if ($verOk) { $qqVerDir } else { "未找到 QQNT 版本目录（QQ 可能装在其他位置）" })

# ---------- Step 1: 定位数据库 ----------
$DbDir = $null
$DbFiles = @()
$roots = @(
    "$env:USERPROFILE\Documents\Tencent Files",
    "$env:USERPROFILE\Documents\Tencent",
    "$env:USERPROFILE\Documents\QQ",
    "$env:APPDATA\Tencent"
)
foreach ($r in $roots) {
    if (-not (Test-Path $r)) { continue }
    $hit = Get-ChildItem -LiteralPath $r -Recurse -Filter 'nt_msg.db' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if ($hit) { $DbDir = $hit.DirectoryName; break }
}
if ($DbDir) {
    $DbFiles = @(Get-ChildItem -LiteralPath $DbDir -Filter 'nt_msg.db*' -ErrorAction SilentlyContinue)
    $prof = Test-Path (Join-Path $DbDir 'profile_info.db')
    $grp  = Test-Path (Join-Path $DbDir 'group_info.db')
    $main = Join-Path $DbDir 'nt_msg.db'
    $sz = (Get-Item -LiteralPath $main).Length
    $mt = (Get-Item -LiteralPath $main).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
    Step 'S1 定位数据库' $true "目录=$DbDir | nt_msg.db=${sz}字节 修改于$mt | profile_info.db=$prof group_info.db=$grp"
} else {
    Step 'S1 定位数据库' $false '在 Documents\Tencent Files / Tencent / QQ / AppData\Tencent 下都没找到 nt_msg.db（请确认 QQ 数据目录位置）'
}

# ---------- Step 2: 验文件头 ----------
# 原库常被 QQ 占用：OpenRead 默认 FileShare.Read 会撞上独占锁。
# 改用 ReadWrite 共享打开 + 5 次重试；实在打不开也不中断，
# 文件头改在 S3 的快照副本上验。
$HeaderOk = $false
$HeaderDeferred = $false
if ($DbDir) {
    $main = Join-Path $DbDir 'nt_msg.db'
    $head = New-Object byte[] 1024
    $gotHead = $false
    for ($try = 1; $try -le 5 -and -not $gotHead; $try++) {
        $fs = $null
        try {
            $fs = [System.IO.File]::Open($main, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            [void]$fs.Read($head, 0, 1024)
            $gotHead = $true
        } catch {
            Log "S2 打开原库失败（第 $try/5 次）: $($_.Exception.Message)"
            Start-Sleep -Seconds 2
        } finally {
            if ($null -ne $fs) { $fs.Close() }
        }
    }
    if ($gotHead) {
        $magic = [System.Text.Encoding]::ASCII.GetString($head, 0, 16)
        $mark  = [System.Text.Encoding]::ASCII.GetString($head, 0x20, 8)
        $magicHex = ($head[0..15] | ForEach-Object { $_.ToString('x2') }) -join ' '
        # 实测：本机 nt_msg.db 的魔数是 'SQLite header 3'（不是标准 'SQLite format 3'），
        # 以 QQ 专属标记 0x20 处 'QQ_NT DB' 为准，魔数只要求以 SQLite 开头。
        $HeaderOk = ($mark -eq 'QQ_NT DB') -and $magic.StartsWith('SQLite')
        Step 'S2 验文件头' $HeaderOk "魔数hex=$magicHex | 前16字节='$magic' | 0x20处='$mark'（期望 QQ_NT DB）"
    } else {
        $HeaderDeferred = $true
        Log 'S2 原库 5 次重试都打不开（QQ 占用）：文件头改在快照副本上验，不中断探针。'
        Step 'S2 验文件头' $true '原库被锁定未直接验头，改在快照副本上验（见 S3）'
    }
}

# ---------- Step 3: 快照副本 ----------
# QQ 写库时直接拷可能拷到写了一半的页；SQLCipher 每页带 HMAC，坏页多了解密就报错。
# 做法：三个 .db 文件连拷两遍并比 SHA256，两遍完全一致才说明拷的窗口里 QQ 没动库，快照才干净；不一致就重拷，最多 3 轮。
# -wal 不参与比对：解密只读 .db 文件，-wal 是预写日志、QQ 每秒都在往里追加新事务，拿它比对永远比不上；-wal 只影响最新消息的完整度，不挡解密。
# -shm 是 WAL 索引派生文件，SQLite 打开时会自动重建，不拷。
function Copy-FileTolerant([string]$src, [string]$dst) {
    for ($try = 1; $try -le 5; $try++) {
        try {
            $in = [System.IO.File]::Open($src, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            try {
                $out = [System.IO.File]::Create($dst)
                try { $in.CopyTo($out) } finally { $out.Close() }
            } finally { $in.Close() }
            return $true
        } catch {
            if ($try -eq 5) { Log "复制 $(Split-Path $src -Leaf) 失败（5 次重试）: $($_.Exception.Message)" }
            Start-Sleep -Seconds 2
        }
    }
    return $false
}
$SnapOk = $false
if ($DbDir) {
    New-Item -ItemType Directory -Force -Path $SnapDir | Out-Null
    $names = @('nt_msg.db','nt_msg.db-wal','profile_info.db','profile_info.db-wal','group_info.db','group_info.db-wal')
    $snapConsistent = $false
    $copied = @()
    for ($round = 1; $round -le 3 -and -not $snapConsistent; $round++) {
        $copied = @()
        foreach ($n in $names) {
            $src = Join-Path $DbDir $n
            if (-not (Test-Path -LiteralPath $src)) { continue }
            if (Copy-FileTolerant $src (Join-Path $SnapDir $n)) { $copied += $n }
        }
        $hash1 = @{}
        foreach ($n in $copied) { if ($n -like '*-wal') { continue }; $hash1[$n] = (Get-FileHash -LiteralPath (Join-Path $SnapDir $n) -Algorithm SHA256).Hash }
        Start-Sleep -Seconds 1
        $copied2 = @()
        foreach ($n in $names) {
            $src = Join-Path $DbDir $n
            if (-not (Test-Path -LiteralPath $src)) { continue }
            if (Copy-FileTolerant $src (Join-Path $SnapDir $n)) { $copied2 += $n }
        }
        $hash2 = @{}
        foreach ($n in $copied2) { if ($n -like '*-wal') { continue }; $hash2[$n] = (Get-FileHash -LiteralPath (Join-Path $SnapDir $n) -Algorithm SHA256).Hash }
        $snapConsistent = ($hash1.Count -gt 0) -and ($hash1.Count -eq $hash2.Count)
        foreach ($n in @($hash1.Keys)) {
            if (-not $hash2.ContainsKey($n) -or $hash1[$n] -ne $hash2[$n]) {
                $snapConsistent = $false
                Log "快照第 $round 轮：$n 两遍不一致（QQ 正在写库），重拷…"
            }
        }
        if ($snapConsistent) { Log "快照第 $round 轮：三库两遍哈希一致，快照干净（-wal 在写是正常的，不参与比对）。" }
    }
    # 一致性自查：复制前后原库大小不变（QQ 空闲时应稳定）
    $okSize = $true
    foreach ($n in $copied) {
        if ($n -like '*-wal') { continue }
        $a = (Get-Item -LiteralPath (Join-Path $DbDir $n)).Length
        $b = (Get-Item -LiteralPath (Join-Path $SnapDir $n)).Length
        if ($a -ne $b) { $okSize = $false; Log "大小不一致: $n 原库=$a 副本=$b" }
    }
    if ((Test-Path -LiteralPath (Join-Path $DbDir 'nt_msg.db-wal')) -and ($copied -notcontains 'nt_msg.db-wal')) {
        Log 'WARNING: 原库有 nt_msg.db-wal 但没复制上（可能被 QQ 锁定），快照可能缺最近消息；若导出失败，先重跑一次。'
    }
    # S2 被锁定时，文件头改在副本上验（与 S2 同一条放宽标准）
    if ($HeaderDeferred -and ($copied -contains 'nt_msg.db')) {
        $snapHead = New-Object byte[] 1024
        $sfs = [System.IO.File]::OpenRead((Join-Path $SnapDir 'nt_msg.db'))
        [void]$sfs.Read($snapHead, 0, 1024)
        $sfs.Close()
        $smagic = [System.Text.Encoding]::ASCII.GetString($snapHead, 0, 16)
        $smark  = [System.Text.Encoding]::ASCII.GetString($snapHead, 0x20, 8)
        $smagicHex = ($snapHead[0..15] | ForEach-Object { $_.ToString('x2') }) -join ' '
        $HeaderOk = ($smark -eq 'QQ_NT DB') -and $smagic.StartsWith('SQLite')
        Log "副本验头：魔数hex=$smagicHex | 前16字节='$smagic' | 0x20处='$smark'（期望 QQ_NT DB）"
    }
    $SnapOk = ($copied -contains 'nt_msg.db') -and $okSize -and $HeaderOk -and $snapConsistent
    Step 'S3 快照副本' $SnapOk ("已复制到 snapshot\ : " + ($copied -join ', ') + '（原库只读、未写入）')
}
# ---------- Step 4: 取钥（纯 PowerShell 只读内存扫描） ----------
$Key = $null
$KeyVerifiedThisRun = $false
$KeyFile = Join-Path $ProbeDir 'key.txt'
if (Test-Path -LiteralPath $KeyFile) {
    $Key = (Get-Content -LiteralPath $KeyFile -TotalCount 1).Trim()
    if ($Key.Length -eq 16) { Log "key.txt 已读取（已掩码）: $(MaskKey $Key)，下面在新快照上重新 verify" }
}
$snapDb = Join-Path $SnapDir 'nt_msg.db'
$dec = Join-Path $ProbeDir 'fallback-decrypt.ps1'
if ($Key -and $SnapOk -and (Test-Path -LiteralPath $dec)) {
    & $dec -Db $snapDb -Key $Key -Verify 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
        $KeyVerifiedThisRun = $true
        Log "复用 key 在新快照上 verify 通过（已掩码：$(MaskKey $Key)）"
    } else {
        Log '复用 key 在新快照上 verify 不通过（密钥可能已轮换），重新扫描…'
        $Key = $null
    }
}
if (-not $Key -and $SnapOk) {
    Log '取钥：fallback-keyscan.ps1 只读扫描 QQ 进程内存…'
    $fb = Join-Path $ProbeDir 'fallback-keyscan.ps1'
    if (Test-Path -LiteralPath $fb) {
        try {
            & $fb -OutFile (Join-Path $ProbeDir 'candidates.txt') 2>&1 | Out-Null
        } catch {
            Log "内存扫描出错：$($_.Exception.Message)"
        }
        $cands = @()
        $cf = Join-Path $ProbeDir 'candidates.txt'
        if (Test-Path -LiteralPath $cf) { $cands = Get-Content -LiteralPath $cf | Where-Object { $_.Trim().Length -eq 16 } }
        Log ("扫描候选 $($cands.Count) 个，逐个用 fallback-decrypt.ps1 -Verify 验证…")
        foreach ($c in $cands) {
            & $dec -Db $snapDb -Key $c -Verify 2>&1 | Out-Null
            if ($LASTEXITCODE -eq 0) { $Key = $c; $KeyVerifiedThisRun = $true; break }
        }
        if ($Key) { Log ("取钥成功（已掩码）: $(MaskKey $Key)") }
    } else {
        Log 'fallback-keyscan.ps1 不存在，无法取钥。'
    }
    if ($Key) {
        [System.IO.File]::WriteAllText($KeyFile, $Key, (New-Object System.Text.UTF8Encoding($false)))
        Log '密钥已存入本机 key.txt（仅本机）'
    }
}
Step 'S4 取钥' ($null -ne $Key) $(if ($Key) { "16 字符 key 已就绪（已掩码：$(MaskKey $Key)）" } else { '未取到通过 verify 的 key（见日志）' })

# ---------- Step 5: 导出白名单群 + 群文件清单 ----------
# 只导出 config.json 白名单里的群；群文件只复制本地已下载的，
# 绝不从 QQ 服务器下载，不碰私聊与非白名单群。
$ExportOk = $false
try {
    $expPy = Join-Path $ProbeDir 'python\python.exe'
    if (-not (Test-Path -LiteralPath $expPy)) { $expPy = 'python' }
    $expScript = Join-Path $ProbeDir 'qq_export.py'
    $config = Join-Path $ProbeDir 'config.json'
    if ((Test-Path -LiteralPath $expScript) -and (Test-Path -LiteralPath $KeyFile) -and (Test-Path -LiteralPath $config)) {
        Log 'S5 导出：运行 qq_export.py --config config.json --collect-files-root auto …'
        & $expPy $expScript --db $SnapDir --key-file $KeyFile --config $config --out-dir $ExportDir --collect-files-root auto 2>&1 |
            ForEach-Object { Log ("S5| " + $_) }
        $manifest = Join-Path $ExportDir 'files-manifest.jsonl'
        $ExportOk = Test-Path -LiteralPath $manifest
        if ($ExportOk) {
            $n = (Get-Content -LiteralPath $manifest | Measure-Object -Line).Lines
            Log "S5 群文件清单已生成：export\files-manifest.jsonl 共 $n 条；已下载文件在 export\files\<群号>\"
        }
    } else {
        Log 'S5 跳过：缺 qq_export.py / key.txt / config.json 之一（先按 config.example.json 建 config.json）'
    }
} catch {
    Log ("S5 导出异常：" + $_.Exception.Message)
}
Step 'S5 导出' $ExportOk $(if ($ExportOk) { 'export\ 下 JSONL 与群文件清单已生成' } else { '导出未完成（见日志）' })

# ---------- 收尾 ----------
Log ''
Log '---------- 探针总结果 ----------'
foreach ($r in $Global:StepResults) { Log $r }
$verdict = if ($Global:Failed) { 'PROBE: FAIL（有步骤未通过，见上与 probe-log.txt）' } else { 'PROBE: PASS（全部步骤通过，导出在 export\）' }
$Global:StepResults.Add($verdict)
Log $verdict
$Global:StepResults | Out-File -LiteralPath $ResultFile -Encoding utf8
Log '探针结束。原库未动；密钥只在 key.txt（本机）；副本与导出都在本目录。'
