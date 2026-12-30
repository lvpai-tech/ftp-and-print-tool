#Requires -Version 7.0
param([string]$Session, [int]$LauncherId)

# 独立等待应用句柄，Flutter 断开或按 d 分离后仍能取得真实退出码。
$ErrorActionPreference = 'Stop'
$log = Join-Path $Session 'process.log'
$pidFile = Join-Path $Session 'app.pid'
try {
    while (-not (Test-Path -LiteralPath $pidFile)) {
        if ((Test-Path -LiteralPath (Join-Path $Session 'flutter.log')) -or
            -not (Get-Process -Id $LauncherId -ErrorAction SilentlyContinue)) {
            throw '未收到工作台 PID'
        }
        Start-Sleep -Milliseconds 150
    }
    $appId = [int](Get-Content -LiteralPath $pidFile -Raw)
    $app = Get-Process -Id $appId
    if ($app.ProcessName -ne 'lvpai_ftp_client') { throw '工作台进程不匹配' }
    $null = $app.Handle
    "$(Get-Date -Format o) pid=$appId" | Set-Content -LiteralPath $log
    New-Item -ItemType File -Path (Join-Path $Session 'watching') | Out-Null
    $app.WaitForExit()
    $code = $app.ExitCode
    $dump = Test-Path -LiteralPath (Join-Path $Session 'crash.dmp')
    "$(Get-Date -Format o) app=$code (0x$($code.ToString('X8'))) dump=$dump" | Add-Content -LiteralPath $log
} catch {
    "$(Get-Date -Format o) monitor error: $_" | Add-Content -LiteralPath $log
    exit 1
}
