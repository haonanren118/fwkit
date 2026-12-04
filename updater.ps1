# updater.ps1 —— fwkit 热更新替换脚本（由程序自动调用，不用手点）
# 作用：等 fwkit / fwkitd 退出 → 备份旧文件到 _backup_update → 覆盖新文件 → 重启程序
param(
    [Parameter(Mandatory = $true)][string]$Stage,
    [Parameter(Mandatory = $true)][string]$Target,
    [string]$Restart = '',
    [string]$Log = '',
    [string[]]$Delete = @()
)

$ErrorActionPreference = 'Continue'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

function Note([string]$m) {
    $line = "[" + (Get-Date -Format 'HH:mm:ss') + "] " + $m
    if ($Log) { Add-Content -LiteralPath $Log -Value $line -Encoding UTF8 }
}

Note "更新开始：$Stage -> $Target"

# 1) 等主程序与接口服务退出（最多 60 秒）
$names = @('fwkit', 'fwkitd', 'fwkit-cli')
for ($i = 0; $i -lt 120; $i++) {
    $alive = @()
    foreach ($n in $names) {
        $p = Get-Process -Name $n -ErrorAction SilentlyContinue
        if ($p) { $alive += $n }
    }
    if ($alive.Count -eq 0) { break }
    Start-Sleep -Milliseconds 500
}
Note "主程序已退出，开始替换"

# 2) 备份将被覆盖的旧文件
$backup = Join-Path $Target ('_backup_update\' + $stamp)
$copied = 0
$failed = @()

Get-ChildItem -LiteralPath $Stage -Recurse -File | ForEach-Object {
    $rel = $_.FullName.Substring($Stage.Length).TrimStart('\')
    $dst = Join-Path $Target $rel
    try {
        if (Test-Path -LiteralPath $dst) {
            $bk = Join-Path $backup $rel
            New-Item -ItemType Directory -Path (Split-Path -Parent $bk) -Force | Out-Null
            Copy-Item -LiteralPath $dst -Destination $bk -Force
        }
        New-Item -ItemType Directory -Path (Split-Path -Parent $dst) -Force | Out-Null
        Copy-Item -LiteralPath $_.FullName -Destination $dst -Force
        $copied++
        Note "替换 $rel"
    }
    catch {
        $failed += $rel
        Note ("失败 " + $rel + "：" + $_.Exception.Message)
    }
}

# 3) 删除清单里标记要删的文件
foreach ($d in $Delete) {
    if (-not $d) { continue }
    $p = Join-Path $Target $d
    try {
        if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force; Note "删除 $d" }
    }
    catch { Note ("删除失败 " + $d + "：" + $_.Exception.Message) }
}

Note ("替换完成：$copied 个文件" + $(if ($failed.Count) { "，失败 " + ($failed -join ', ') } else { '' }))
Note "备份目录：$backup"

# 4) 清理暂存目录
try { Remove-Item -LiteralPath $Stage -Recurse -Force -ErrorAction SilentlyContinue } catch { }

# 5) 重新打开程序
if ($Restart -and (Test-Path -LiteralPath $Restart)) {
    Note "重新启动：$Restart"
    Start-Process -FilePath $Restart
}