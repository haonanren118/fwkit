#Requires -Version 5.1
<#
  fwkit.ps1 —— 安卓电视盒子固件处理工具

  功能：
    文件规则.txt 的 [清理] / [追加]   ->  -Action rules
    服务规则.txt 的 [清理] / [添加]   ->  -Action rules
    镜像自动解包                      ->  -Action unpack
    重新打包                          ->  -Action pack
    只识别固件                        ->  -Action info

  设计原则：
    1. 默认只预览，不动文件；要真正执行必须加 -Apply。
    2. 删除前一律备份到 <Root>\_backup\<时间戳>\ 下，可回滚。
    3. 追加文件按 MD5 只复制有变化的文件，并自动补 file_contexts / fs_config。
    4. 全部使用公开的打包工具，工具链就在程序目录的 bin\ 下，不需要联网或授权。

  示例：
    pwsh -File fwkit.ps1 info   -Image D:\box\MstarUpgrade.bin
    pwsh -File fwkit.ps1 unpack -Image D:\box\MstarUpgrade.bin -Out D:\box\unpack
    pwsh -File fwkit.ps1 rules  -Root D:\box\unpack            # 预览
    pwsh -File fwkit.ps1 rules  -Root D:\box\unpack -Apply     # 执行（自动备份）
    pwsh -File fwkit.ps1 pack   -Root D:\box\unpack -Out D:\box\new.img -Chip rk
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('info', 'unpack', 'pack', 'rules', 'check', 'purge', 'clean')]
    [string]$Action = 'info',

    # 固件镜像（info / unpack / pack 用）
    [string]$Image,

    # 已解包的固件目录（rules / pack 用）
    [string]$Root,

    # 输出目录或输出镜像
    [string]$Out,

    # 芯片类型：rk（瑞芯微）/ aw（全志）/ aml（晶晨）/ mstar（晨星）/ raw（纯分区镜像）
    [string]$Chip,

    # 工具链目录，默认用程序目录下的 bin\
    [string]$BinDir = '',

    # 规则文件所在目录（含 文件规则.txt / 服务规则.txt），默认本脚本下的 rules
    [string]$RulesDir,

    # 打包 ext4 时指定的分区大小（字节），不给则取 -Image 原镜像大小
    [long]$SizeBytes = 0,

    # 仅 rules：真正执行（不加则只预览）
    [switch]$Apply,

    # 仅 rules：不备份（默认备份）
    [switch]$NoBackup,

    # 打包 zip 时把分区镜像转成 *.new.dat.br（体积更小，刷机端需支持）
    [switch]$DatBr,

    # 仅 rules：跳过某一步（一键处理按勾选组合用）
    [switch]$SkipClean,
    [switch]$SkipAppend,
    [switch]$SkipService
)

$ErrorActionPreference = 'Stop'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:Count = @{ Deleted = 0; Copied = 0; Skipped = 0; RcRemoved = 0; RcAdded = 0; Failed = 0; WouldDelete = 0; WouldAppend = 0; WouldRcAdd = 0 }

# 打包成 exe 后 $PSScriptRoot 为空，退回用 exe 所在目录
$script:AppDir = if ($PSScriptRoot) { $PSScriptRoot } else {
    try { Split-Path -Parent ([System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName) }
    catch { (Get-Location).ProviderPath }
}
# 工具链默认取程序目录下的 bin\
if (-not $BinDir) { $BinDir = Join-Path $script:AppDir 'bin' }

if (-not $RulesDir) { $RulesDir = Join-Path $script:AppDir 'rules' }

# ────────────────────────────── 输出helper ──────────────────────────────
# GUI 调用时置 FWKIT_PLAIN=1：输出走 UTF-8 stdout，不带 ANSI，方便界面捕获
$script:Plain = ($env:FWKIT_PLAIN -eq '1')
if ($script:Plain) {
    $script:Writer = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), (New-Object System.Text.UTF8Encoding($false)))
    $script:Writer.AutoFlush = $true
}
function Emit { param([string]$m) if ($script:Plain) { $script:Writer.WriteLine($m) } else { Write-Host $m } }
function Say  { param([string]$m, [string]$c = 'Gray') if ($script:Plain) { Emit $m } else { Write-Host $m -ForegroundColor $c } }
function Head { param([string]$m) $t = "── $m " + ('─' * [Math]::Max(0, 60 - $m.Length)); if ($script:Plain) { Emit ''; Emit $t } else { Write-Host ""; Write-Host "── $m " -ForegroundColor Cyan -NoNewline; Write-Host ('─' * [Math]::Max(0, 60 - $m.Length)) -ForegroundColor DarkGray } }
function Warn { param([string]$m) if ($script:Plain) { Emit "[警告] $m" } else { Write-Host "[警告] $m" -ForegroundColor Yellow } }
function Bad  { param([string]$m) if ($script:Plain) { Emit "[失败] $m" } else { Write-Host "[失败] $m" -ForegroundColor Red } }

function Get-Tool {
    param([string]$Name)
    $dirs = @($BinDir, (Join-Path $BinDir 'erofs'), (Join-Path $BinDir 'makesuper'), (Join-Path $BinDir 'resize2fs'))
    foreach ($d in $dirs) {
        $p = Join-Path $d $Name
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

function Invoke-Tool {
    param([string]$Name, [string[]]$ArgList, [string]$WorkDir)
    $exe = Get-Tool $Name
    if (-not $exe) { throw "工具缺失：$Name（检查 -BinDir）" }
    $old = Get-Location
    $oldEap = $ErrorActionPreference
    try {
        # 外部工具的 stderr 不能当异常（5.1 下会把 banner 当 NativeCommandError 抛出）
        $ErrorActionPreference = 'Continue'
        if ($WorkDir) { Set-Location -LiteralPath $WorkDir }
        $out = & $exe @ArgList 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $oldEap
        Set-Location -LiteralPath $old
    }
    return [pscustomobject]@{ ExitCode = $code; Output = ($out | Out-String) }
}

# ────────────────────────────── 格式识别 ──────────────────────────────
function Get-ImageFormat {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "文件不存在：$Path" }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] 8192
        $n = $fs.Read($buf, 0, $buf.Length)
    } finally { $fs.Dispose() }

    $ascii = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n)
    function B([int]$i) { if ($i -lt $n) { return $buf[$i] } else { return -1 } }

    if ($ascii.StartsWith('RKFW')) { return 'rkfw' }
    if ($ascii.StartsWith('IMAGEWTY')) { return 'allwinner' }
    if ($ascii.StartsWith('AML')) { return 'amlogic' }
    # 晶晨旧版烧录包：头部 4 字节 CRC + 版本号，随后是 0x27B51956 魔数（每段还是 USB / DDR / UBOOT 这类名字）
    if (((B 8) -eq 0x56 -and (B 9) -eq 0x19 -and (B 10) -eq 0xB5 -and (B 11) -eq 0x27) -or
        ((B 4) -eq 0x56 -and (B 5) -eq 0x19 -and (B 6) -eq 0xB5 -and (B 7) -eq 0x27) -or
        ((B 0) -eq 0x56 -and (B 1) -eq 0x19 -and (B 2) -eq 0xB5 -and (B 3) -eq 0x27)) { return 'amlogic' }
    if ($ascii.StartsWith('MStar') -or $ascii.StartsWith('MBOOT')) { return 'mstar' }
    if (((B 0) -eq 0x3A -and (B 1) -eq 0xFF -and (B 2) -eq 0x26 -and (B 3) -eq 0xED) -or
        ((B 0) -eq 0xED -and (B 1) -eq 0x26 -and (B 2) -eq 0xFF -and (B 3) -eq 0x3A)) { return 'sparse' }
    if ((B 1080) -eq 0x53 -and (B 1081) -eq 0xEF) { return 'ext4' }
    if ((B 1024) -eq 0xE2 -and (B 1025) -eq 0xE1 -and (B 1026) -eq 0xF5 -and (B 1027) -eq 0xE0) { return 'erofs' }
    if ($ascii -match 'lpmake|lp_metadata') { return 'super' }
    if ((B 0) -eq 0x1F -and (B 1) -eq 0x8B) { return 'gzip' }
    if ((B 0) -eq 0x04 -and (B 1) -eq 0x22 -and (B 2) -eq 0x4D -and (B 3) -eq 0x18) { return 'lz4' }
    if ((B 0) -eq 0x37 -and (B 1) -eq 0x7A -and (B 2) -eq 0xBC -and (B 3) -eq 0xAF) { return '7z' }
    if ((B 0) -eq 0x50 -and (B 1) -eq 0x4B -and (B 2) -eq 0x03 -and (B 3) -eq 0x04) { return 'zip' }
    if ($ascii.Substring([Math]::Min(257, $ascii.Length)) -match '^ustar') { return 'tar' }
    return 'unknown'
}

# ────────────────────────────── 解包 ──────────────────────────────
function Invoke-Unpack {
    if (-not $Image) { throw '缺少 -Image' }
    if (-not $Out) { $Out = [System.IO.Path]::Combine([System.IO.Path]::GetDirectoryName($Image), [System.IO.Path]::GetFileNameWithoutExtension($Image)) }
    New-Item -ItemType Directory -Path $Out -Force | Out-Null

    $fmt = Get-ImageFormat $Image
    Head "解包 $([System.IO.Path]::GetFileName($Image))（识别为 $fmt）"
    if ($fmt -eq 'unknown') { Show-Signature $Image }
    # 先查原包有没有被塞 PCDN（能列目录就直接看条目，不用等解包完）
    # 晶晨分段包本身要先拆开才能查，重复拆一遍太慢，改成解包后直接按分区查
    if ($fmt -eq 'amlogic') { Say '  晶晨分段包：解包完直接按分区查 PCDN' DarkGray }
    else { Invoke-Check -Target $Image }

    switch ($fmt) {
        'sparse' {
            $raw = Join-Path $Out '_raw.img'
            Say "simg2img 转 raw..." ; $r = Invoke-Tool 'simg2img.exe' @($Image, $raw)
            if ($r.ExitCode -ne 0) { throw "simg2img 失败`n$($r.Output)" }
            $fsDir = Join-Path $Out 'root'
            New-Item -ItemType Directory -Path $fsDir -Force | Out-Null
            Step-Extract 'fs' $raw $fsDir
        }
        'ext4' { Step-Extract 'fs' $Image $Out }
        'erofs' {
            $r = Invoke-Tool 'extract.erofs.exe' @("--extract=$Out", $Image)
            Say $r.Output
        }
        'super' {
            $r = Invoke-Tool 'lpunpack.exe' @($Image, $Out)
            Say $r.Output
            Say "提示：super 里的每个分区已解出为独立 .img，可再对单个分区执行 unpack。" DarkGray
        }
        'rkfw' {
            $tmp = Join-Path $Out '_rkfw'
            New-Item -ItemType Directory -Path $tmp -Force | Out-Null
            $r = Invoke-Tool 'RKImageMaker.exe' @('-RKFW', $Image, $tmp)
            Say $r.Output
            $inner = Get-ChildItem -LiteralPath $tmp -Filter '*.img' -File | Select-Object -First 1
            if (-not $inner) { throw 'RKImageMaker 未产出内部 update.img' }
            $r2 = Invoke-Tool 'AFPTool.exe' @('-unpack', $inner.FullName, $Out)
            Say $r2.Output
        }
        'allwinner' {
            $r = Invoke-Tool 'imgRePacker.exe' @($Image)
            Say $r.Output
            Say "全志固件已解到镜像同目录下的同名文件夹。" DarkGray
        }
        'amlogic' {
            Say '  用 AmlImagePack 拆包（1 GB 级大约 20 秒，别急着关）…' DarkGray
            $r = Invoke-Tool 'AmlImagePack.exe' @('-d', $Image, $Out)
            Say $r.Output
            $parts = @(Get-ChildItem -LiteralPath $Out -File -Force -ErrorAction SilentlyContinue | Sort-Object Length -Descending)
            if ($parts.Count -gt 0) {
                Say ("`n  解出 {0} 个条目：" -f $parts.Count) DarkGray
                foreach ($p in $parts) { if ($p.Length -lt 1MB) { Say ("    {0,-24} {1} KB" -f $p.Name, [math]::Round($p.Length / 1KB, 0)) DarkGray } else { Say ("    {0,-24} {1} MB" -f $p.Name, [math]::Round($p.Length / 1MB, 1)) DarkGray } }
            }
        }
        'mstar' {
            Warn '晨星镜像需要 MStarBinTool-GUI（包里 MStarBinTool-GUI 目录），本脚本只做转交说明。'
            Say ('  ' + (Get-Tool 'sunpack.exe')) 
        }
        default {
            $seven = Get-Tool '7z.exe'
            if ($seven) {
                $r = Invoke-Tool '7z.exe' @('x', '-y', "-o$Out", $Image)
                Say $r.Output
            } else { throw "无法识别的格式，且找不到 7z.exe" }
        }
    }
    Invoke-Check -Target $Out
    try { Write-Baseline $Out } catch { Warn "记录基线失败：$($_.Exception.Message)" }
    Say "`n完成：$Out" Green
}

function Step-Extract {
    param([string]$tag, [string]$Src, [string]$Dest)
    # 优先 7z（对 ext4 最稳），失败再退回 ImgExtractor_
    $r = Invoke-Tool '7z.exe' @('x', '-y', "-o$Dest", $Src)
    $got = @(Get-ChildItem -LiteralPath $Dest -Force -ErrorAction SilentlyContinue)
    if ($r.ExitCode -eq 0 -and $got.Count -gt 0) {
        Say "7z 解出 $($got.Count) 个顶层条目"
        return
    }
    Warn '7z 没能解开，改用 ImgExtractor_（解到镜像同目录的 <名称>_ 文件夹）'
    $r2 = Invoke-Tool 'ImgExtractor_.exe' @($Src)
    Say $r2.Output
    $made = Join-Path (Split-Path -Parent $Src) (([System.IO.Path]::GetFileNameWithoutExtension($Src)) + '_')
    if (Test-Path -LiteralPath $made) { Say "解包结果：$made" Yellow }
}

# ────────────────────────────── 打包 ──────────────────────────────
function Invoke-Pack {
    if (-not $Root) { throw '缺少 -Root（已解包目录）' }
    if (-not (Test-Path -LiteralPath $Root)) { throw "目录不存在：$Root" }
    if (-not $Out) { throw '缺少 -Out' }
    if ($Out.ToLowerInvariant().EndsWith('.zip')) { Invoke-PackZip -Root $Root -Out $Out; return }
    Assert-NoPcdn $Root
    Show-BackdoorWarn $Root

    if (-not $Chip) {
        # 按目录里的特征自动判断
        if (Test-Path -LiteralPath (Join-Path $Root 'package-file')) { $Chip = 'rk' }
        elseif ((Test-Path -LiteralPath (Join-Path $Root 'image.cfg')) -and @(Get-ChildItem -LiteralPath $Root -Filter '*.PARTITION' -File -ErrorAction SilentlyContinue).Count -gt 0) { $Chip = 'aml' }
        elseif (Test-Path -LiteralPath (Join-Path $Root 'image.cfg')) { $Chip = 'aw' }
        elseif (Test-Path -LiteralPath (Join-Path $Root 'aml_sdc_burn.ini')) { $Chip = 'aml' }
        else { $Chip = 'raw' }
        Say "未指定 -Chip，按目录特征推断为：$Chip" DarkGray
    }

    Head "打包（$Chip）"
    switch ($Chip) {
        'rk' {
            $r = Invoke-Tool 'AFPTool.exe' @('-pack', $Root, $Out)
            Say $r.Output
            Say '若目标是可烧写的 update.img，还需要用 RKImageMaker -RKFW 再包一层（需 boot.bin）。' DarkGray
        }
        'aw' {
            $r = Invoke-Tool 'imgRePacker.exe' @($Root, $Out)
            Say $r.Output
        }
        'aml' {
            # 新版：目录里带 image.cfg + *.PARTITION，直接按配置回包
            $cfg = Join-Path $Root 'image.cfg'
            if (Test-Path -LiteralPath $cfg) {
                $back = (Get-Location).Path
                Push-Location -LiteralPath $Root
                try { $r = Invoke-Tool 'AmlImagePack.exe' @('-r', 'image.cfg', '.', $Out) }
                finally { Pop-Location }
                Say $r.Output
                return
            }
            $ini = Get-ChildItem -LiteralPath $Root -Filter '*.ini' -File | Select-Object -First 1
            if (-not $ini) { throw '晶晨打包需要 image.cfg 或 aml_sdc_burn.ini，目录里没找到' }
            $r = Invoke-Tool 'AmlImagePack.exe' @('-r', $ini.Name, '.', $Out)
            Say $r.Output
        }
        default {
            # 纯分区镜像：ext4 / erofs
            $len = $SizeBytes
            if (-not $len -and $Image -and (Test-Path -LiteralPath $Image)) { $len = (Get-Item -LiteralPath $Image).Length }
            $fc = Get-ChildItem -LiteralPath $Root -Filter 'file_contexts' -File -ErrorAction SilentlyContinue | Select-Object -First 1
            $fs = Get-ChildItem -LiteralPath $Root -Filter 'fs_config' -File -ErrorAction SilentlyContinue | Select-Object -First 1
            if (-not $len) { throw '打包 ext4 需要 -SizeBytes（或用 -Image 指定原镜像以取原大小）' }
            $mkArgs = @('-l', "$len", '-b', '4096')
            if ($fc) { $mkArgs += @('-S', $fc.FullName) }
            if ($fs) { $mkArgs += @('-C', $fs.FullName) }
            $mkArgs += @('-a', '/system', $Out, $Root)
            $r = Invoke-Tool 'make_ext4fs.exe' $mkArgs
            Say $r.Output
        }
    }
    if (Test-Path -LiteralPath $Out) { Say "生成：$Out（$([math]::Round((Get-Item -LiteralPath $Out).Length/1MB,1)) MB）" Green }
    else { Bad '未生成输出文件，检查上面的工具输出' }
}

# ────────────────────────────── PCDN 防置入 ──────────────────────────────
# 固件里凡是出现 pcdn 字样的文件 / 目录，一律拒绝打包，避免跑分类程序被带进固件。
# 放行：把路径片段写进 rules\pcdn_allow.txt（一行一个，支持 # 注释）。

function Get-PcdnAllow {
    $list = @()
    $f = Join-Path $RulesDir 'pcdn_allow.txt'
    if (Test-Path -LiteralPath $f) {
        foreach ($line in (Get-Content -LiteralPath $f -Encoding UTF8)) {
            $t = "$line".Trim()
            if ($t -and -not $t.StartsWith('#')) { $list += $t.ToLowerInvariant() }
        }
    }
    return $list
}

function Find-PcdnItems {
    param([string]$RootPath)
    $allow = @(Get-PcdnAllow)
    $hits = @()
    $items = @(Get-ChildItem -LiteralPath $RootPath -Recurse -Force -ErrorAction SilentlyContinue)
    foreach ($it in $items) {
        if (-not $it.FullName.StartsWith($RootPath)) { continue }
        $rel = $it.FullName.Substring($RootPath.Length).TrimStart('\')
        if ($rel -eq '') { continue }
        if ($rel -like '_backup*') { continue }
        $low = $rel.ToLowerInvariant()
        if (-not $low.Contains('pcdn')) { continue }
        $ok = $false
        foreach ($a in $allow) { if ($a -and $low.Contains($a)) { $ok = $true; break } }
        if (-not $ok) { $hits += $rel }
    }
    return $hits
}

# ────────────────────────────── 后门清理 ──────────────────────────────
# 规则在 rules\backdoor_rules.txt：一行一个路径尾巴，按结尾匹配，支持 * 通配。
# 命中项先备份到 解包目录\_backup\<时间戳>\后门清理\ 再删，init 里对它的引用一并注释。

function Get-BackdoorRules {
    $list = @()
    $f = Join-Path $RulesDir 'backdoor_rules.txt'
    if (-not (Test-Path -LiteralPath $f)) { return $list }
    foreach ($line in (Get-Content -LiteralPath $f -Encoding UTF8)) {
        $t = "$line".Trim()
        if ($t -and -not $t.StartsWith('#')) { $list += $t.ToLowerInvariant().TrimStart('\') }
    }
    return $list
}

function Test-BackdoorPath {
    param([string]$Rel, [string[]]$Rules)
    $low = $Rel.ToLowerInvariant().Replace('/', '\')
    foreach ($r in $Rules) {
        $p = $r.Replace('/', '\')
        if ($low -eq $p) { return $true }
        if ($low.EndsWith('\' + $p)) { return $true }
        # 规则里带通配时用 -like 比尾巴
        if ($p.Contains('*')) {
            $tail = $low
            if ($tail -like ('*\' + $p)) { return $true }
            if ($tail -like $p) { return $true }
        }
    }
    return $false
}

function Find-BackdoorItems {
    param([string]$RootPath)
    $rules = @(Get-BackdoorRules)
    $hits = @()
    if ($rules.Count -eq 0) { return $hits }
    foreach ($f in @(Get-ChildItem -LiteralPath $RootPath -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        if (-not $f.FullName.StartsWith($RootPath)) { continue }
        $rel = $f.FullName.Substring($RootPath.Length).TrimStart('\')
        if ($rel -like '_backup*') { continue }
        if (Test-BackdoorPath $rel $rules) { $hits += [pscustomobject]@{ Rel = $rel; Size = $f.Length } }
    }
    return $hits
}

function Invoke-CleanBackdoor {
    if (-not $Root -or -not (Test-Path -LiteralPath $Root -PathType Container)) { throw '缺少有效的 -Root（已解包固件目录）' }
    Head '清理后门 / 伪装投放包'
    Say ("  目录：{0}" -f $Root) DarkGray

    $rules = @(Get-BackdoorRules)
    if ($rules.Count -eq 0) { Say "规则文件是空的：$RulesDir\backdoor_rules.txt" Yellow; return }

    $hits = @(Find-BackdoorItems $Root)
    if ($hits.Count -eq 0) { Say '没扫到后门文件，目录是干净的' Green; return }

    Say ("  命中 {0} 个可疑文件：" -f $hits.Count)
    foreach ($h in $hits) { Say ("    {0}（{1} 字节）" -f $h.Rel, $h.Size) DarkGray }

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = Join-Path $Root ('_backup\' + $stamp + '\后门清理')
    if (-not $NoBackup) { Say ("  备份到：{0}" -f $backup) DarkGray }

    $done = 0; $fail = 0
    foreach ($h in $hits) {
        $src = Join-Path $Root $h.Rel
        if (-not (Test-Path -LiteralPath $src)) { continue }
        if ($NoBackup) {
            Remove-Item -LiteralPath $src -Force -ErrorAction SilentlyContinue
        } else {
            $dst = Join-Path $backup $h.Rel
            New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
            Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $src) { Bad "  删不掉（占用或只读）：$($h.Rel)"; $fail++ }
        else { Say "  已备份并删除：$($h.Rel)" Red; $done++ }
    }

    # init 脚本里对后门文件的启动引用一并注释，免得残留服务反复拉起
    $names = @()
    foreach ($h in $hits) { $names += ([System.IO.Path]::GetFileName($h.Rel)).ToLowerInvariant() }
    $rcFixed = 0
    foreach ($f in @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.rc' -Force -ErrorAction SilentlyContinue)) {
        if ($f.FullName.ToLowerInvariant().Contains('_backup')) { continue }
        $lines = [System.IO.File]::ReadAllLines($f.FullName)
        $changed = $false
        for ($i = 0; $i -lt $lines.Length; $i++) {
            $lt = $lines[$i].ToLowerInvariant()
            if ($lt.TrimStart().StartsWith('#')) { continue }
            foreach ($n in $names) {
                if ($n -and $lt.Contains($n)) { $lines[$i] = '# [fwkit] ' + $lines[$i]; $changed = $true; break }
            }
        }
        if (-not $changed) { continue }
        if (-not $NoBackup) {
            $rel = $f.FullName.Substring($Root.Length).TrimStart('\')
            $dst = Join-Path $backup $rel
            New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
            Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
        }
        [System.IO.File]::WriteAllLines($f.FullName, $lines, $script:Utf8NoBom)
        Say ("  ~ 注释掉启动引用：{0}" -f $f.FullName.Substring($Root.Length).TrimStart('\')) Yellow
        $rcFixed++
    }

    Head '后门清理结果'
    Say ("  删除 {0} 项 / 失败 {1} 项 / 注释启动引用 {2} 处" -f $done, $fail, $rcFixed)
    if (-not $NoBackup -and $done -gt 0) { Say ("  备份：{0}" -f $backup) DarkGray }
}

function Show-BackdoorWarn {
    param([string]$RootPath)
    try {
        $bd = @(Find-BackdoorItems $RootPath)
        if ($bd.Count -eq 0) { return }
        Warn "目录里还有 $($bd.Count) 个后门规则命中项，会被一起打进固件（想去掉就在「一键处理」里勾上清理后门）："
        foreach ($b in ($bd | Select-Object -First 10)) { Warn ("  {0}（{1} 字节）" -f $b.Rel, $b.Size) }
    } catch { }
}

function Assert-NoPcdn {
    param([string]$RootPath)
    $hits = @(Find-PcdnItems $RootPath)
    if ($hits.Count -eq 0) { Say '纯净检查：没有发现 pcdn 相关条目' DarkGray; return }
    Bad "检测到 $($hits.Count) 个 pcdn 相关条目，已阻止打包："
    foreach ($h in ($hits | Select-Object -First 20)) { Bad "  $h" }
    if ($hits.Count -gt 20) { Bad "  …另有 $($hits.Count - 20) 个" }
    throw "打包已中止：目录里有 pcdn 相关文件。确实要保留的话，把对应路径片段写进 $RulesDir\pcdn_allow.txt 再打包。"
}

# ── 解包基线：记录解包时的文件清单，打包时对比，新增/改动一目了然 ──
function Get-BaselineFile {
    param([string]$RootPath)
    $dir = Join-Path $env:LOCALAPPDATA 'fwkit\baseline'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $key = [System.IO.Path]::GetFullPath($RootPath).ToLowerInvariant()
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $hash = [BitConverter]::ToString($md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($key))).Replace('-', '').ToLowerInvariant()
    return (Join-Path $dir ($hash + '.txt'))
}

function Write-Baseline {
    param([string]$RootPath)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($f in @(Get-ChildItem -LiteralPath $RootPath -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        if (-not $f.FullName.StartsWith($RootPath)) { continue }
        $rel = $f.FullName.Substring($RootPath.Length).TrimStart('\')
        $lines.Add($rel + '|' + $f.Length)
    }
    [System.IO.File]::WriteAllLines((Get-BaselineFile $RootPath), $lines.ToArray(), $script:Utf8NoBom)
    Say "已记录解包基线：$($lines.Count) 个文件" DarkGray
}

function Show-BaselineDiff {
    param([string]$RootPath)
    $bf = Get-BaselineFile $RootPath
    if (-not (Test-Path -LiteralPath $bf)) { Say '没有解包基线，跳过内容对比（下次解包会自动记录）' DarkGray; return }
    $old = @{}
    foreach ($line in (Get-Content -LiteralPath $bf -Encoding UTF8)) {
        $i = $line.LastIndexOf('|')
        if ($i -lt 1) { continue }
        $old[$line.Substring(0, $i)] = $line.Substring($i + 1)
    }
    $new = @{}
    foreach ($f in @(Get-ChildItem -LiteralPath $RootPath -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        if (-not $f.FullName.StartsWith($RootPath)) { continue }
        $new[$f.FullName.Substring($RootPath.Length).TrimStart('\')] = "$($f.Length)"
    }
    $added = @(); $changed = @(); $gone = @()
    foreach ($k in $new.Keys) {
        if (-not $old.ContainsKey($k)) { $added += $k }
        elseif ($old[$k] -ne $new[$k]) { $changed += $k }
    }
    foreach ($k in $old.Keys) { if (-not $new.ContainsKey($k)) { $gone += $k } }
    Say "对比解包基线：新增 $($added.Count) / 改动 $($changed.Count) / 删除 $($gone.Count)" Gray
    foreach ($a in ($added | Sort-Object | Select-Object -First 10)) { Say "  + $a" Green }
    if ($added.Count -gt 10) { Say "  …另有 $($added.Count - 10) 个新增" DarkGray }
}

function Find-PcdnInFile {
    param([string]$Path)
    $hits = 0
    $offs = @()
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $total = $fs.Length
        $buf = New-Object byte[] (8MB)
        $carry = ''
        $chunkStart = [long]0
        $nextReport = [long]268435456
        while ($true) {
            $read = $fs.Read($buf, 0, $buf.Length)
            if ($read -le 0) { break }
            $carryLen = $carry.Length
            # 不整体转小写（1 GB 级镜像上会慢得离谱），用不区分大小写的 IndexOf
            $s = $carry + [System.Text.Encoding]::ASCII.GetString($buf, 0, $read)
            $sStart = $chunkStart - $carryLen
            $i = $s.IndexOf('pcdn', [System.StringComparison]::OrdinalIgnoreCase)
            while ($i -ge 0) {
                $hits++
                if ($offs.Count -lt 5) { $offs += ($sStart + $i) }
                $i = $s.IndexOf('pcdn', $i + 1, [System.StringComparison]::OrdinalIgnoreCase)
            }
            $chunkStart += $read
            $carry = if ($s.Length -gt 3) { $s.Substring($s.Length - 3) } else { $s }
            if ($chunkStart -ge $nextReport -and $chunkStart -lt $total) {
                Say ("  扫描 {0} / {1} MB…" -f [int]($chunkStart / 1MB), [int]($total / 1MB)) DarkGray
                $nextReport += 268435456
            }
        }
    } finally { $fs.Dispose() }
    return @{ Hits = $hits; Offsets = $offs }
}

function Show-Signature {
    param([string]$Path)
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try {
            $b = New-Object byte[] 32
            $n = $fs.Read($b, 0, 32)
        } finally { $fs.Dispose() }
        $hex = ($b[0..($n - 1)] | ForEach-Object { $_.ToString('x2') }) -join ' '
        $asc = -join ($b[0..($n - 1)] | ForEach-Object { if ($_ -ge 32 -and $_ -lt 127) { [char]$_ } else { '.' } })
        Say ("  首 {0} 字节：{1}" -f $n, $hex) DarkGray
        Say ("  ASCII      ：{0}" -f $asc) DarkGray
    } catch { }
}

function Find-PcdnInArchive {
    param([string]$Path)
    # 用 7z 直接列条目（ext4 / erofs / zip / tar 都能列）；列不了返回 Ok=$false
    if (-not (Get-Tool '7z.exe')) { return @{ Ok = $false; Names = @() } }
    $r = Invoke-Tool '7z.exe' @('l', '-ba', '-sccUTF-8', $Path)
    if ($r.ExitCode -ne 0) { return @{ Ok = $false; Names = @() } }
    $names = @()
    foreach ($line in ("$($r.Output)" -split "`r?`n")) {
        $t = $line.Trim()
        if (-not $t) { continue }
        if (-not $t.ToLowerInvariant().Contains('pcdn')) { continue }
        # 形如：2026-12-04 21:00:00 D....            0            0  system\app\PcdnCore
        $parts = @($t -split '\s{2,}')
        $name = if ($parts.Count -ge 2) { $parts[$parts.Count - 1] } else { $t }
        $names += $name
    }
    return @{ Ok = $true; Names = $names }
}

function Find-PcdnInImageFile {
    param([string]$Path)
    # 单个分区镜像：稀疏镜像先转 raw，再让 7z 按条目名列；链式返回 @{Ok;Names}
    $tmp = $null
    try {
        $fmt = Get-ImageFormat $Path
        if ($fmt -eq 'sparse') {
            $tmp = Join-Path $env:TEMP ('fwkit_raw_' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.img')
            $r = Invoke-Tool 'simg2img.exe' @($Path, $tmp)
            if ($r.ExitCode -ne 0) { return @{ Ok = $false; Names = @() } }
            return (Find-PcdnInArchive $tmp)
        }
        return (Find-PcdnInArchive $Path)
    } finally {
        if ($tmp -and (Test-Path -LiteralPath $tmp)) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Find-PcdnInTree {
    param([string]$RootPath)
    # 解包目录：先看文件/目录名，再把顶层分区镜像（*.PARTITION / *.img / *.bin）拆开看条目
    $hits = @(Find-PcdnItems $RootPath)
    $parts = @(Get-ChildItem -LiteralPath $RootPath -File -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -gt 4MB -and ($_.Extension -match '^\.(PARTITION|img|bin)$') })
    foreach ($p in $parts) {
        $r = Find-PcdnInImageFile $p.FullName
        if ($r.Ok -and @($r.Names).Count -gt 0) {
            foreach ($n in @($r.Names)) { $hits += ($p.Name + '!' + $n) }
        }
    }
    return $hits
}

function Invoke-Check {
    param([string]$Target)
    if (-not $Target) { $Target = if ($Root) { $Root } else { $Image } }
    if (-not $Target) { throw '缺少要检查的对象：用 -Image 指定固件，或用 -Root 指定已解包目录' }

    if (Test-Path -LiteralPath $Target -PathType Container) {
        Head "检查原包 $([System.IO.Path]::GetFileName($Target.TrimEnd('\')))（PCDN / 后门）"
        $hits = @(Find-PcdnInTree $Target)
        if ($hits.Count -eq 0) { Say 'PCDN：干净，没有 pcdn 相关条目' Green }
        else {
            Bad "发现 $($hits.Count) 个 pcdn 相关条目："
            foreach ($h in ($hits | Select-Object -First 20)) { Bad "  $h" }
            if ($hits.Count -gt 20) { Bad "  …另有 $($hits.Count - 20) 个" }
            Say "这些条目在打包时会被拦下；如确认是原厂自带且必须保留，把路径写进 $RulesDir\pcdn_allow.txt" Yellow
        }
        $bd = @(Find-BackdoorItems $Target)
        if ($bd.Count -eq 0) { Say '后门：没扫到规则里的后门 / 投放包' Green }
        else {
            Bad "后门：命中 $($bd.Count) 个可疑文件（点「一键处理」勾上清理后门即可删除）"
            foreach ($b in ($bd | Select-Object -First 20)) { Bad ("  {0}（{1} 字节）" -f $b.Rel, $b.Size) }
            if ($bd.Count -gt 20) { Bad "  …另有 $($bd.Count - 20) 个" }
        }
        return
    }

    if (-not (Test-Path -LiteralPath $Target -PathType Leaf)) { throw "找不到：$Target" }
    $info = Get-Item -LiteralPath $Target
    $fmt = Get-ImageFormat $Target
    Head "检查原包 $($info.Name)（PCDN / 后门）"
    Say ("  格式：{0}，体积 {1} MB" -f $fmt, [math]::Round($info.Length / 1MB, 1)) DarkGray
    if ($fmt -eq 'unknown') { Show-Signature $Target }

    # 晶晨烧录包：外层是分段容器，字节搜索只会撞到无关字符串，改成拆开按分区看条目名
    if ($fmt -eq 'amlogic') {
        $tmp = Join-Path $env:TEMP ('fwkit_aml_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        try {
            Say '  拆开烧录包看分区条目…' DarkGray
            New-Item -ItemType Directory -Path $tmp -Force | Out-Null
            $r = Invoke-Tool 'AmlImagePack.exe' @('-d', $Target, $tmp)
            if ($r.ExitCode -ne 0) { Warn '烧录包拆不开，无法按条目名检查；解包后再检查一次最准。'; return }
            $hits = @(Find-PcdnInTree $tmp)
            if ($hits.Count -eq 0) { Say '结论：干净，各分区里都没有 pcdn 条目' Green; return }
            Bad "原包里命中 $($hits.Count) 个 pcdn 条目："
            foreach ($h in ($hits | Select-Object -First 20)) { Bad "  $h" }
            if ($hits.Count -gt 20) { Bad "  …另有 $($hits.Count - 20) 个" }
            Say '结论：原包里已经带 PCDN，直接打包会被拦下；先点「去除PCDN」再打包。' Yellow
            return
        } finally {
            if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }

    # 一、能列目录就直接看条目名（最准，不用解包）
    $scan = Find-PcdnInArchive $Target
    if (-not $scan.Ok) {
        Say '  这个格式没法直接列目录，改用字节搜索' DarkGray
        $names = @()
    } else {
        $names = @($scan.Names)
    }
    if ($names.Count -gt 0) {
        Bad "原包里命中 $($names.Count) 个 pcdn 条目："
        foreach ($n in ($names | Select-Object -First 20)) { Bad "  $n" }
        if ($names.Count -gt 20) { Bad "  …另有 $($names.Count - 20) 个" }
        Say '结论：原包里已经带 PCDN，直接打包会被拦下；先点「去除PCDN」再打包。' Yellow
        return
    }

    # 二、字节兜底：嵌套镜像 / 压缩包里的名字也能撞上
    $r = Find-PcdnInFile $Target
    if ($r.Hits -eq 0) {
        Say '结论：干净，原包里没有 pcdn 条目，字节里也没有 pcdn 字样' Green
        return
    }
    Bad "字节里出现 $($r.Hits) 处 pcdn 字样"
    foreach ($o in $r.Offsets) { Bad ("  偏移 0x{0:x}" -f $o) }
    Say '仅作参考：加密或压缩过的内容里也会撞到这类随机字符串；解包后会按条目名再复查一次。' Yellow
}

function Invoke-Purge {
    if (-not $Root -or -not (Test-Path -LiteralPath $Root -PathType Container)) { throw '缺少有效的 -Root（已解包固件目录）' }
    Head '一键去除 PCDN'
    Say ("  目录：{0}" -f $Root) DarkGray

    $hits = @(Find-PcdnItems $Root)
    if ($hits.Count -eq 0) {
        # 目录名干净，但 pcdn 可能藏在分区镜像里（晶晨/瑞芯微这类分段包）
        $deep = @(Find-PcdnInTree $Root | Where-Object { $_.Contains('!') })
        if ($deep.Count -eq 0) { Say '这个目录里没有 pcdn 相关条目，不用清理' Green; return }
        Bad "分区镜像内部命中 $($deep.Count) 个 pcdn 条目："
        foreach ($d in ($deep | Select-Object -First 10)) { Bad "  $d" }
        Say '这些条目在分区镜像内部，本工具不会去重建 ext4 分区；请先对命中的分区单独解包（如 system.PARTITION）再处理。' Yellow
        throw '清理中止：pcdn 在分区镜像内部，需要先解出分区文件系统。'
    }

    # 命中项若父目录也命中，只处理最外层，避免重复搬移
    $tops = @()
    foreach ($h in ($hits | Sort-Object)) {
        $covered = $false
        foreach ($t in $tops) { if ($h -eq $t -or $h.StartsWith($t + '\')) { $covered = $true; break } }
        if (-not $covered) { $tops += $h }
    }
    Say ("  命中 {0} 项，合并为 {1} 个外层条目" -f $hits.Count, $tops.Count)

    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = Join-Path $Root ('_backup\' + $stamp + '\PCDN清理')
    if (-not $NoBackup) { Say ("  备份到：{0}" -f $backup) DarkGray }

    $done = 0
    $fail = 0
    foreach ($t in $tops) {
        $src = Join-Path $Root $t
        if (-not (Test-Path -LiteralPath $src)) { continue }
        if ($NoBackup) {
            Remove-Item -LiteralPath $src -Recurse -Force -ErrorAction SilentlyContinue
        } else {
            $dst = Join-Path $backup $t
            New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
            Move-Item -LiteralPath $src -Destination $dst -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath $src) { Bad "  删不掉（占用或只读）：$t"; $fail++ }
        else { Say "  - $t" Red; $done++ }
    }

    # init 脚本里对 pcdn 的引用一并注释掉，免得起不来
    $rcFixed = 0
    $rcFiles = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Filter '*.rc' -Force -ErrorAction SilentlyContinue)
    foreach ($f in $rcFiles) {
        if ($f.FullName.ToLowerInvariant().Contains('_backup')) { continue }
        $lines = [System.IO.File]::ReadAllLines($f.FullName)
        $changed = $false
        for ($i = 0; $i -lt $lines.Length; $i++) {
            if ($lines[$i].ToLowerInvariant().Contains('pcdn') -and -not $lines[$i].TrimStart().StartsWith('#')) {
                $lines[$i] = '# [fwkit] ' + $lines[$i]
                $changed = $true
            }
        }
        if (-not $changed) { continue }
        if (-not $NoBackup) {
            $rel = $f.FullName.Substring($Root.Length).TrimStart('\')
            $dst = Join-Path $backup $rel
            New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
            Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
        }
        [System.IO.File]::WriteAllLines($f.FullName, $lines, $script:Utf8NoBom)
        Say ("  ~ 注释掉 pcdn 引用：{0}" -f $f.FullName.Substring($Root.Length).TrimStart('\')) Yellow
        $rcFixed++
    }

    Head '去除结果'
    Say ("  删除 {0} 项 / 失败 {1} 项 / 注释 rc 引用 {2} 处" -f $done, $fail, $rcFixed)
    if (-not $NoBackup -and $done -gt 0) { Say ("  备份：{0}" -f $backup) DarkGray }
    if ($fail -gt 0) { throw "有 $fail 项没删掉，关掉占用它的程序（资源管理器预览）后重试" }
}

# ────────────────────────────── 打成 OTA zip ──────────────────────────────
# 目录里的分区目录（system/vendor/…）先打成 img，再按需转 *.new.dat.br，
# 最后连同 _ota\META-INF 一起压成 zip（签名由界面/接口在打包完成后追加）
function Invoke-PackZip {
    param([string]$Root, [string]$Out)

    Head '重新打包 zip'
    Assert-NoPcdn $Root
    Show-BaselineDiff $Root
    $stage = Join-Path $env:TEMP ('fwkit_zip_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $stage -Force | Out-Null

    $names = @('system', 'system_ext', 'vendor', 'product', 'odm', 'boot', 'recovery', 'vendor_boot')
    $made = @()
    foreach ($n in $names) {
        $img = Join-Path $Root ($n + '.img')
        $dir = Join-Path $Root $n
        if (Test-Path -LiteralPath $img -PathType Leaf) {
            Copy-Item -LiteralPath $img -Destination (Join-Path $stage ($n + '.img')) -Force
            $made += $n
            Say "  = $n.img（沿用已有镜像）" DarkGray
            continue
        }
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }

        # 目录 → img：大小按内容算，4K 对齐，留 20% 余量
        $bytes = 0
        Get-ChildItem -LiteralPath $dir -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $bytes += $_.Length }
        $len = [long]([math]::Ceiling(($bytes * 1.2 + 32MB) / 4096) * 4096)
        $target = Join-Path $stage ($n + '.img')
        Say "  + $n 目录 → $n.img（$([math]::Round($len / 1MB, 1)) MB）" DarkGray
        $mkArgs = @('-l', "$len", '-b', '4096')
        $fc = Get-ChildItem -LiteralPath $dir -Filter 'file_contexts' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        $fs = Get-ChildItem -LiteralPath $dir -Filter 'fs_config' -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($fc) { $mkArgs += @('-S', $fc.FullName) }
        if ($fs) { $mkArgs += @('-C', $fs.FullName) }
        $mkArgs += @('-a', "/$n", $target, $dir)
        $r = Invoke-Tool 'make_ext4fs.exe' $mkArgs
        if (-not (Test-Path -LiteralPath $target)) { Bad "$n 打包失败"; Say $r.Output; continue }
        $made += $n
    }

    if ($made.Count -eq 0) { throw "目录里没有可打包的分区（既没有 *.img，也没有 system/vendor 等目录）：$Root" }
    Say "分区：$($made -join ', ')" Gray

    # 可选：转 new.dat.br
    $datParts = @()
    if ($DatBr) {
        foreach ($n in $made) {
            if ($n -notin @('system', 'vendor', 'product', 'system_ext', 'odm')) { continue }
            $img = Join-Path $stage ($n + '.img')
            $sd = Join-Path $stage ('sdat_' + $n)
            New-Item -ItemType Directory -Path $sd -Force | Out-Null
            $r = Invoke-Tool 'img2sdat.exe' @($img, '-o', $sd, '-v', '4', '-p', $n)
            $dat = Join-Path $sd ($n + '.new.dat')
            if (-not (Test-Path -LiteralPath $dat)) { Warn "$n.img 转 dat 失败，保留原 img"; Say $r.Output; continue }
            Say "  $n.img → $n.new.dat.br" DarkGray
            $r2 = Invoke-Tool 'brotli.exe' @('-q', '9', '-f', '-o', (Join-Path $stage ($n + '.new.dat.br')), $dat)
            if (-not (Test-Path -LiteralPath (Join-Path $stage ($n + '.new.dat.br')))) { Warn "brotli 压缩失败：$n"; Say $r2.Output; continue }
            Copy-Item -LiteralPath (Join-Path $sd ($n + '.transfer.list')) -Destination (Join-Path $stage ($n + '.transfer.list')) -Force
            Remove-Item -LiteralPath $img -Force
            $datParts += $n
        }
    }

    # META-INF：优先用 _ota 里现成的，没有就生成 updater-script
    $meta = Join-Path $stage 'META-INF\com\google\android'
    New-Item -ItemType Directory -Path $meta -Force | Out-Null
    $otaSrc = Join-Path $Root '_ota'
    if (Test-Path -LiteralPath $otaSrc -PathType Container) {
        Copy-Item -LiteralPath (Join-Path $otaSrc '*') -Destination $stage -Recurse -Force
        Say 'META-INF 取自 _ota 目录' DarkGray
    } else {
        Say '按当前内容打包 updater-script（打包阶段不修改）' DarkGray
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine('# 由 fwkit 按当前分区自动生成')
        [void]$sb.AppendLine('ui_print("fwkit package");')
        [void]$sb.AppendLine('show_progress(0.1, 0);')
        foreach ($n in $made) {
            if ($datParts -contains $n) {
                [void]$sb.AppendLine("block_image_update(`"/dev/block/by-name/$n`", package_extract_file(`"$n.transfer.list`"), `"$n.new.dat.br`", `"$n.patch.dat`");")
            } else {
                [void]$sb.AppendLine("package_extract_file(`"$n.img`", `"/dev/block/by-name/$n`");")
            }
        }
        [void]$sb.AppendLine('show_progress(1, 0);')
        [void]$sb.AppendLine('ui_print("done");')
        $enc = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $meta 'updater-script'), $sb.ToString(), $enc)
        if (-not (Test-Path -LiteralPath (Join-Path $meta 'update-binary'))) {
            Warn '没找到 update-binary（把原固件里的 META-INF 放进 <解包目录>\_ota 即可带上）'
        }
    }

    if (Test-Path -LiteralPath $Out) { Remove-Item -LiteralPath $Out -Force }
    $sevenZip = Get-Tool '7z.exe'
    $r3 = Invoke-Tool '7z.exe' @('a', '-tzip', '-mx=5', '-y', $Out, (Join-Path $stage '*'))
    if (-not (Test-Path -LiteralPath $Out)) { Bad '压缩失败'; Say $r3.Output; return }
    Say "生成：$Out（$([math]::Round((Get-Item -LiteralPath $Out).Length / 1MB, 1)) MB）" Green

    Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
}
# ────────────────────────────── 规则引擎 ──────────────────────────────
function Read-RuleFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return @{} }
    $sec = @{}
    $cur = ''
    foreach ($line in (Get-Content -LiteralPath $Path -Encoding UTF8)) {
        $raw = $line.TrimEnd()
        $t = $raw.Trim()
        if ($t -match '^\[(.+?)\]$') { $cur = $Matches[1].Trim(); if (-not $sec.ContainsKey($cur)) { $sec[$cur] = @() }; continue }
        if (-not $t -or $t.StartsWith('#')) { continue }
        if (-not $cur) { continue }
        $sec[$cur] += $raw     # 保留原始缩进：服务规则 [添加] 的选项行必须缩进 4 空格
    }
    return $sec
}

function ConvertTo-WildcardRegex {
    param([string]$Pattern)
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $Pattern.Length; $i++) {
        $c = $Pattern[$i]
        if ($c -eq '*') { [void]$sb.Append('[^\\]*') }
        elseif ($c -eq '?') { [void]$sb.Append('[^\\]') }
        elseif ($c -eq '[') {
            $j = $Pattern.IndexOf(']', $i + 1)
            if ($j -gt $i) { [void]$sb.Append($Pattern.Substring($i, $j - $i + 1)); $i = $j }
            else { [void]$sb.Append('\[') }
        }
        else { [void]$sb.Append([regex]::Escape([string]$c)) }
    }
    return $sb.ToString()
}

function Resolve-CleanTargets {
    param([string]$RootPath, [string[]]$Patterns)
    $all = @(Get-ChildItem -LiteralPath $RootPath -Recurse -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -notmatch '\\_backup(\\|$)' })
    $hit = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $miss = @()

    foreach ($raw in $Patterns) {
        $p = $raw.Replace('/', '\').Trim().TrimStart('\').TrimEnd('\')
        if (-not $p) { continue }
        $hasSep = $p.Contains('\')
        $rx = ConvertTo-WildcardRegex $p
        $found = 0
        foreach ($it in $all) {
            if ($seen.ContainsKey($it.FullName)) { continue }
            $rel = $it.FullName.Substring($RootPath.Length).TrimStart('\')
            $ok = if ($hasSep) { $rel -match ('^(.*\\)?' + $rx + '$') } else { $it.Name -match ('^' + $rx + '$') }
            if ($ok) { $hit.Add([pscustomobject]@{ Item = $it; Rel = $rel; Pattern = $raw }); $seen[$it.FullName] = $true; $found++ }
        }
        if ($found -eq 0) { $miss += $raw.Trim() }
    }
    if ($miss.Count) { Say ("  · 本固件里没有、已跳过 {0} 条：{1}" -f $miss.Count, (($miss | Select-Object -First 8) -join '，')) DarkGray }
    return $hit
}

function Invoke-FileRules {
    param([string]$RootPath, [hashtable]$Rules, [string]$BackupRoot, [switch]$NoClean, [switch]$NoAppend)

    $clean = @($Rules['清理'])
    $append = @($Rules['追加'])

    # ---- 清理 ----
    if ($clean.Count -and -not $NoClean) {
        Head "文件规则 · 清理（$($clean.Count) 条规则）"
        $targets = Resolve-CleanTargets -RootPath $RootPath -Patterns $clean
        # 先深后浅，父目录被删后跳过子项
        $targets = $targets | Sort-Object { $_.Rel.Length } -Descending
        $removedDirs = [System.Collections.Generic.List[string]]::new()
        foreach ($t in $targets) {
            $skip = $false
            foreach ($d in $removedDirs) { if ($t.Rel.StartsWith($d + '\')) { $skip = $true; break } }
            if ($skip) { continue }
            Say ("  - " + $t.Rel) DarkYellow
            if (-not $Apply) { $script:Count.WouldDelete++; continue }
            try {
                if (-not $NoBackup) {
                    $dst = Join-Path $BackupRoot $t.Rel
                    New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
                    if ($t.Item.PSIsContainer) { Copy-Item -LiteralPath $t.Item.FullName -Destination $dst -Recurse -Force }
                    else { Copy-Item -LiteralPath $t.Item.FullName -Destination $dst -Force }
                }
                Remove-Item -LiteralPath $t.Item.FullName -Recurse -Force
                $script:Count.Deleted++
                if ($t.Item.PSIsContainer) { $removedDirs.Add($t.Rel) }
            } catch { Bad "$($t.Rel)：$($_.Exception.Message)"; $script:Count.Failed++ }
        }
    }

    # ---- 追加 ----
    if ($append.Count -and -not $NoAppend) {
        Head "文件规则 · 追加（$($append.Count) 条规则）"
        $touched = [System.Collections.Generic.List[object]]::new()
        foreach ($line in $append) {
            $i = $line.IndexOf('=>'); $spl = 2
            if ($i -lt 0) { $i = $line.IndexOf('='); $spl = 1 }
            if ($i -le 0) { Warn "格式不对，跳过：$line"; continue }
            $src = $line.Substring(0, $i).Trim()
            $dstRel = $line.Substring($i + $spl).Trim().Replace('/', '\').TrimStart('\')
            if (-not [System.IO.Path]::IsPathRooted($src)) {
                # 相对路径依次尝试：规则目录 -> 程序目录
                $cands = @(
                    (Join-Path $RulesDir $src),
                    (Join-Path $script:AppDir $src)
                )
                $src = $cands | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
                if (-not $src) { $src = $cands[0] }
            }
            if (-not (Test-Path -LiteralPath $src)) { Say "  · 来源不存在，跳过：$src" DarkGray; continue }
            $dst = Join-Path $RootPath $dstRel
            $part = ($dstRel -split '\\')[0]
            Say "  + $dstRel  <=  $src" DarkYellow

            if (-not $Apply) { $script:Count.WouldAppend++; continue }
            try {
                if ((Get-Item -LiteralPath $src).PSIsContainer) {
                    $files = @(Get-ChildItem -LiteralPath $src -Recurse -File -Force)
                    foreach ($f in $files) {
                        $sub = $f.FullName.Substring($src.Length).TrimStart('\')
                        $target = Join-Path $dst $sub
                        $same = $false
                        if (Test-Path -LiteralPath $target) {
                            $same = (Get-FileHash -LiteralPath $f.FullName -Algorithm MD5).Hash -eq (Get-FileHash -LiteralPath $target -Algorithm MD5).Hash
                        }
                        $targetRel = ($target.Substring($RootPath.Length).TrimStart('\'))
                        $isExec = [bool]($f.Extension -in @('.sh', '.bin') -or $targetRel -match '\\bin\\')
                        $touched.Add([pscustomobject]@{ Part = $part; Rel = $targetRel; IsDir = $false; Exec = $isExec })
                        if ($same) { $script:Count.Skipped++; continue }
                        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                        Copy-Item -LiteralPath $f.FullName -Destination $target -Force
                        $script:Count.Copied++
                    }
                } else {
                    $target = if (Test-Path -LiteralPath $dst -PathType Container) { Join-Path $dst (Split-Path -Leaf $src) } else { $dst }
                    $targetRel = $target.Substring($RootPath.Length).TrimStart('\')
                    $touched.Add([pscustomobject]@{ Part = $part; Rel = $targetRel; IsDir = $false; Exec = [bool](($target -match '\\bin\\') -or ($target -match '\.sh$')) })
                    $same = $false
                    if (Test-Path -LiteralPath $target) {
                        $same = (Get-FileHash -LiteralPath $src -Algorithm MD5).Hash -eq (Get-FileHash -LiteralPath $target -Algorithm MD5).Hash
                    }
                    if ($same) { $script:Count.Skipped++ }
                    else {
                        New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                        Copy-Item -LiteralPath $src -Destination $target -Force
                        $script:Count.Copied++
                    }
                }
            } catch { Bad "$dstRel：$($_.Exception.Message)"; $script:Count.Failed++ }
        }
        if ($Apply -and $touched.Count) { Update-FsMeta -RootPath $RootPath -Items $touched }
    }
}

function Update-FsMeta {
    param([string]$RootPath, $Items)
    $fc = Get-ChildItem -LiteralPath $RootPath -Recurse -Force -Filter 'file_contexts' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    $fcBin = Get-ChildItem -LiteralPath $RootPath -Recurse -Force -Filter 'file_contexts.bin' -File -ErrorAction SilentlyContinue | Select-Object -First 1
    $fsc = Get-ChildItem -LiteralPath $RootPath -Recurse -Force -Filter 'fs_config' -File -ErrorAction SilentlyContinue | Select-Object -First 1

    if (-not $fc -and $fcBin) { Warn '只有 file_contexts.bin（二进制），脚本不改它；如需 SELinux 标签生效请改用文本版 file_contexts。' }

    # 收集所有要补的条目，含父目录
    $paths = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    foreach ($it in $Items) {
        $rel = $it.Rel.Replace('/', '\')
        $segs = $rel -split '\\'
        $acc = ''
        for ($k = 0; $k -lt $segs.Count; $k++) {
            $acc = if ($acc) { $acc + '\' + $segs[$k] } else { $segs[$k] }
            if ($k -eq 0) { continue }   # 分区根目录（system/vendor…）本身不写元数据
            $isLast = ($k -eq $segs.Count - 1)
            $isDir = if ($isLast) { $it.IsDir } else { $true }
            $exec = if ($isLast) { $it.Exec } else { $false }
            $key = $acc.ToLower()
            if ($seen.ContainsKey($key)) { continue }
            $seen[$key] = $true
            $paths.Add([pscustomobject]@{ Path = $acc.Replace('\', '/'); IsDir = $isDir; Mode = if ($isDir) { '0755' } else { if ($exec) { '0755' } else { '0644' } } })
        }
    }

    if ($fsc) {
        $lines = @(Get-Content -LiteralPath $fsc.FullName -Encoding UTF8)
        $have = @{}
        foreach ($l in $lines) { $p = ($l -split '\s+')[0]; if ($p) { $have[$p.TrimStart('/').ToLower()] = $true } }
        $add = @()
        foreach ($p in $paths) { if (-not $have.ContainsKey($p.Path.ToLower())) { $add += ("{0} 0 0 {1}" -f $p.Path, $p.Mode) } }
        if ($add.Count) {
            [System.IO.File]::AppendAllText($fsc.FullName, (($add -join "`n") + "`n"), $script:Utf8NoBom)
            Say "  fs_config 补写 $($add.Count) 条 → $($fsc.Name)" DarkGray
        }
    }

    if ($fc) {
        $text = Get-Content -LiteralPath $fc.FullName -Raw -Encoding UTF8
        if (-not $text) { $text = '' }
        $add = @()
        foreach ($p in $paths) {
            if ($text -match ('(?m)^/' + [regex]::Escape($p.Path) + '\s')) { continue }
            $label = if ($p.Mode -eq '0755' -and -not $p.IsDir -and $p.Path -match '/bin/|/xbin/') { 'system_file' } else { 'system_file' }
            $add += ("/{0} u:object_r:{1}:s0" -f $p.Path, $label)
        }
        if ($add.Count) {
            if ($text -and -not $text.EndsWith("`n")) { $text += "`n" }
            [System.IO.File]::WriteAllText($fc.FullName, $text + ($add -join "`n") + "`n", $script:Utf8NoBom)
            Say "  file_contexts 补写 $($add.Count) 条 → $($fc.Name)" DarkGray
        }
    }
}

function Invoke-ServiceRules {
    param([string]$RootPath, [hashtable]$Rules)

    $cleanNames = @($Rules['清理'] | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    $addLines = @($Rules['添加'])

    $rcFiles = @(Get-ChildItem -LiteralPath $RootPath -Recurse -Force -Filter '*.rc' -File -ErrorAction SilentlyContinue)
    if (-not $rcFiles.Count) { Say '  （没有找到 *.rc 文件）' DarkGray; return }

    # ---- 清理 ----
    Head "服务规则 · 清理（$($cleanNames.Count) 个 service 名 + 可执行文件已缺失的 service）"
    foreach ($rc in $rcFiles) {
        $lines = [System.Collections.Generic.List[string]]::new()
        $lines.AddRange([string[]](Get-Content -LiteralPath $rc.FullName -Encoding UTF8))
        $drop = New-Object 'bool[]' $lines.Count
        $changed = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            $l = $lines[$i]
            if ($l -notmatch '^service\s+(\S+)\s+(\S+)') { continue }
            $name = $Matches[1]; $exe = $Matches[2]
            $reason = $null
            if ($cleanNames -contains $name) { $reason = '规则指定' }
            elseif ($exe.StartsWith('/')) {
                $p = Join-Path $RootPath ($exe.TrimStart('/').Replace('/', '\'))
                if (-not (Test-Path -LiteralPath $p)) { $reason = '可执行文件不存在' }
            }
            if ($reason) {
                $j = $i
                while ($j -lt $lines.Count) {
                    if ($j -ne $i -and $lines[$j] -match '^\S') { break }
                    $drop[$j] = $true; $j++
                }
                if ($Apply) { Say ("  - {0} :: service {1}（{2}）" -f $rc.Name, $name, $reason) DarkYellow }
                else { Say ("  - {0} :: service {1}（{2}）" -f $rc.Name, $name, $reason) DarkYellow }
                $script:Count.RcRemoved++
                $changed = $true
                $i = $j - 1
            }
        }
        if ($changed -and $Apply) {
            $keep = @()
            for ($i = 0; $i -lt $lines.Count; $i++) { if (-not $drop[$i]) { $keep += $lines[$i] } }
            [System.IO.File]::WriteAllText($rc.FullName, ($keep -join "`n") + "`n", $script:Utf8NoBom)
        }
    }

    # ---- 添加 ----
    if ($addLines.Count) {
        Head "服务规则 · 添加（$($addLines.Count) 行）"
        $cands = @('system\system\init.rc', 'boot\init.rc', 'system\etc\init\hw\init.rc', 'system\core\rootdir\init.rc', 'system\init.rc')
        $target = $null; $fallback = $null
        foreach ($c in $cands) { $full = Join-Path $RootPath $c; if (Test-Path -LiteralPath $full) { $target = $full; break } }
        if (-not $target) {
            $fallback = Join-Path $RootPath 'system\etc\init\blank_screen.rc'
            $target = $fallback
        }
        Say "  目标：$($target.Substring($RootPath.Length).TrimStart('\'))" DarkGray
        $text = if (Test-Path -LiteralPath $target) { Get-Content -LiteralPath $target -Raw -Encoding UTF8 } else { '' }
        if (-not $text) { $text = '' }

        # 按块拆分
        $blocks = [System.Collections.Generic.List[object]]::new()
        $curBlock = $null
        foreach ($l in $addLines) {
            if ($l -match '^\S') { if ($curBlock) { $blocks.Add($curBlock) }; $curBlock = [System.Collections.Generic.List[string]]::new(); $curBlock.Add($l) }
            elseif ($curBlock) { $curBlock.Add($l) }
        }
        if ($curBlock) { $blocks.Add($curBlock) }

        foreach ($b in $blocks) {
            $head = $b[0]
            $exists = $false
            if ($head -match '^service\s+(\S+)') { $n = $Matches[1]; $exists = $text -match ('(?m)^service\s+' + [regex]::Escape($n) + '\s') }
            else { $exists = $text -match ('(?m)^' + [regex]::Escape($head.Trim()) + '\s*$') }
            if ($exists) { Say "  · 已存在，跳过：$head" DarkGray; continue }
            Say "  + $head" DarkYellow
            if (-not $Apply) { $script:Count.WouldRcAdd++; continue }
            if ($text -and -not $text.EndsWith("`n")) { $text += "`n" }
            if ($text -and -not $text.EndsWith("`n`n")) { $text += "`n" }
            $text += ($b -join "`n") + "`n"
            $script:Count.RcAdded++
        }
        if ($Apply -and $script:Count.RcAdded) {
            New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
            [System.IO.File]::WriteAllText($target, $text, $script:Utf8NoBom)
        }
    }
}

# ────────────────────────────── 主流程 ──────────────────────────────
try {
    switch ($Action) {
        'info' {
            if (-not $Image) { throw '缺少 -Image' }
            $fmt = Get-ImageFormat $Image
            $fi = Get-Item -LiteralPath $Image
            Head '固件识别'
            Say ("  文件      : {0}" -f $fi.FullName)
            Say ("  大小      : {0} MB" -f [math]::Round($fi.Length / 1MB, 1))
            Say ("  格式      : {0}" -f $fmt)
            if ($Root) {
                $parts = @(Get-ChildItem -LiteralPath $Root -Directory -Force -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
                Say ("  解包目录  : {0}（{1} 个顶层目录：{2}）" -f $Root, $parts.Count, ($parts -join ', '))
            }
        }
        'unpack' { Invoke-Unpack }
        'pack' { Invoke-Pack }
        'check' { Invoke-Check -Target $(if ($Root) { $Root } else { $Image }) }
        'purge' { Invoke-Purge }
        'clean' { Invoke-CleanBackdoor }
        'rules' {
            if (-not $Root -or -not (Test-Path -LiteralPath $Root)) { throw '缺少有效的 -Root（已解包固件目录）' }
            $fr = Read-RuleFile (Join-Path $RulesDir '文件规则.txt')
            $sr = Read-RuleFile (Join-Path $RulesDir '服务规则.txt')
            Head ("处理目录：{0}" -f $Root)
            Say ("  模式：{0}" -f $(if ($Apply) { '执行（会改动文件）' } else { '预览（不改动，加 -Apply 执行）' })) $(if ($Apply) { 'Yellow' } else { 'DarkGray' })
            Say ("  规则：{0}" -f $RulesDir) DarkGray
            $backup = Join-Path $Root ('_backup\' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
            if ($Apply -and -not $NoBackup) { New-Item -ItemType Directory -Path $backup -Force | Out-Null; Say ("  备份：{0}" -f $backup) DarkGray }

            Invoke-FileRules -RootPath $Root -Rules $fr -BackupRoot $backup -NoClean:$SkipClean -NoAppend:$SkipAppend
            if (-not $SkipService) { Invoke-ServiceRules -RootPath $Root -Rules $sr }

            Head '汇总'
            if ($Apply) {
                Say ("  删除 {0} 项 / 复制 {1} 个文件 / 跳过未变 {2} 个 / rc 移除 {3} 个 service / rc 追加 {4} 块 / 失败 {5}" -f `
                        $script:Count.Deleted, $script:Count.Copied, $script:Count.Skipped, $script:Count.RcRemoved, $script:Count.RcAdded, $script:Count.Failed)
            } else {
                Say ("  将删除 {0} 项 / 将追加 {1} 条 / rc 将移除 {2} 个 service / rc 将追加 {3} 块" -f `
                        $script:Count.WouldDelete, $script:Count.WouldAppend, $script:Count.RcRemoved, $script:Count.WouldRcAdd) Yellow
                Say "  以上为预览结果，加 -Apply（或点「执行处理」）才会真正执行。" Yellow
            }
        }
    }
} catch {
    Bad $_.Exception.Message
    exit 1
}