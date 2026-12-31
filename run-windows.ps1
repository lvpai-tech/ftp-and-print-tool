#Requires -Version 7.0
<#
.SYNOPSIS
从源码启动 Windows 工作台，保留 Flutter 热重载终端。

.EXAMPLE
.\run-windows.ps1

.EXAMPLE
pwsh -NoProfile -ExecutionPolicy Bypass -File .\run-windows.ps1

.EXAMPLE
.\run-windows.ps1 -WhatIf

.EXAMPLE
.\run-windows.ps1 -HardwareGraphics
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Flutter,
    [switch]$HardwareGraphics
)

$ErrorActionPreference = 'Stop'
if (-not $IsWindows) { throw '请在 Windows 上运行此脚本。' }

if (-not $Flutter) {
    $command = Get-Command flutter.bat -CommandType Application -ErrorAction SilentlyContinue |
        Select-Object -First 1
    $Flutter = if ($command) { $command.Source } else {
        Join-Path $env:USERPROFILE 'develop/flutter/bin/flutter.bat'
    }
}
if (-not (Test-Path -LiteralPath $Flutter -PathType Leaf)) {
    throw '找不到 Flutter。请将 Flutter 加入 PATH，或用 -Flutter 指定 flutter.bat。'
}
$Flutter = (Resolve-Path -LiteralPath $Flutter).Path

$epsonDriver = 'EPSON L8050 Series'
try {
    $drivers = @(Get-PrinterDriver -ErrorAction Stop)
    if ($drivers.Name -contains $epsonDriver) {
        $queues = @(Get-Printer -ErrorAction Stop | Where-Object DriverName -EQ $epsonDriver)
        if ($queues.Count) {
            Write-Host "Epson L8050 专用驱动已安装。已添加队列：$($queues.Name -join '、')"
        }
        else {
            Write-Host 'Epson L8050 专用驱动已安装。请先在 Windows「打印机和扫描仪」添加打印机，再回工作台刷新列表。'
        }
    }
    else {
        Write-Host '系统未登记 Epson L8050 专用驱动。使用 L8050 时，可通过工作台 Setup.exe 安装官方驱动。'
    }
}
catch {
    Write-Warning "无法读取 Windows 打印机状态，仍可启动工作台。$($_.Exception.Message)"
}

if (-not $PSCmdlet.ShouldProcess($PSScriptRoot, "运行 $Flutter run -d windows --debug")) { return }

$session = Join-Path $PSScriptRoot "../.local/pc-debug/$(Get-Date -Format yyyyMMdd-HHmmss-fff)-$PID"
$session = (New-Item -ItemType Directory -Path $session -Force).FullName
Write-Host "本次诊断目录：$session"
$previousDir = $env:LVPAI_DEBUG_DIR
$flutterExit = $null
$watcher = Start-Process -FilePath (Join-Path $PSHOME 'pwsh.exe') -WindowStyle Hidden -PassThru -ArgumentList @(
    '-NoProfile', '-NonInteractive', '-File', "`"$PSScriptRoot/tool/watch-windows.ps1`"", "`"$session`"", $PID
)
Push-Location -LiteralPath $PSScriptRoot
try {
    $env:LVPAI_DEBUG_DIR = $session
    Write-Host 'Flutter 调试键：r 热重载，R 热重启，q 退出。'
    Write-Host '修改 Windows 标题栏图标或原生代码后，请按 q 退出，再运行 .\run-windows.ps1 重新编译。'
    $graphicsArgs = @()
    if ($HardwareGraphics) { $graphicsArgs += '--dart-entrypoint-args=--graphics-hardware' }
    & $Flutter run -d windows --debug @graphicsArgs
    $flutterExit = $LASTEXITCODE
    if ($flutterExit -ne 0) {
        throw "Flutter 启动命令失败，退出码 $flutterExit。请查看上面的日志。"
    }
}
finally {
    $env:LVPAI_DEBUG_DIR = $previousDir
    Pop-Location
    "$(Get-Date -Format o) flutter=$($flutterExit ?? 'interrupted')" | Set-Content (Join-Path $session 'flutter.log')
    $result = Join-Path $session 'process.log'
    if ($watcher.WaitForExit(2500)) {
        if (Test-Path -LiteralPath $result) { Get-Content -LiteralPath $result }
        if ($watcher.ExitCode -ne 0) { Write-Warning '未捕获工作台退出码，请检查诊断目录。' }
    } else {
        Write-Host "工作台退出后将记录到 $result"
    }
    $watcher.Dispose()
}
