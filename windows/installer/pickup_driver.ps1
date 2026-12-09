if ($PSVersionTable.PSVersion.Major -lt 5) { exit 10 }
$ErrorActionPreference = 'Stop'

$source = $env:LVPAI_PICKUP_DRIVER_PACKAGE
if ([string]::IsNullOrWhiteSpace($source) -or -not (Test-Path -LiteralPath $source -PathType Leaf)) { exit 11 }
try {
    $signature = Get-AuthenticodeSignature -LiteralPath $source
    if ($signature.Status -ne 'Valid' -or
        $signature.SignerCertificate.Thumbprint -ne $env:LVPAI_PICKUP_DRIVER_SIGNER -or
        (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash -ne $env:LVPAI_PICKUP_DRIVER_SHA256) {
        exit 11
    }
} catch { exit 11 }

try {
    $destination = Join-Path ([IO.Path]::GetDirectoryName($source)) 'driver'
    $extract = Start-Process -FilePath $source -ArgumentList ('/x "{0}"' -f $destination) -Wait -PassThru
    if ($extract.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $destination -PathType Container)) { exit 12 }
    $inf = @(Get-ChildItem -LiteralPath $destination -Recurse -File -Filter 'zenpert.inf')
    if ($inf.Count -ne 1) { exit 12 }
    $inputJson = @{ path = $inf[0].FullName; sha256 = (Get-FileHash -LiteralPath $inf[0].FullName -Algorithm SHA256).Hash } | ConvertTo-Json -Compress
    $inputBase64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($inputJson))
} catch { exit 12 }

$registerDriver = @'
if ($PSVersionTable.PSVersion.Major -lt 5) { exit 10 }
$ErrorActionPreference = 'Stop'
try {
    $model = 'Zenpert 4T530'
    if (-not (Get-PrinterDriver -Name $model -ErrorAction SilentlyContinue)) {
        $inputJson = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('__DRIVER_INPUT__'))
        $driver = ConvertFrom-Json -InputObject $inputJson
        if (-not (Test-Path -LiteralPath $driver.path -PathType Leaf) -or
            (Get-FileHash -LiteralPath $driver.path -Algorithm SHA256).Hash -ne $driver.sha256) { exit 14 }
        $pnp = Join-Path $env:SystemRoot 'System32\pnputil.exe'
        & $pnp /add-driver $driver.path | Out-Null
        if ($LASTEXITCODE -eq 3010) { exit 15 }
        if ($LASTEXITCODE -ne 0) { exit 14 }
        $stored = Get-WindowsDriver -Online -All | Where-Object {
            [IO.Path]::GetFileName($_.OriginalFileName) -eq 'zenpert.inf' -and
            (Test-Path -LiteralPath $_.OriginalFileName -PathType Leaf) -and
            (Get-FileHash -LiteralPath $_.OriginalFileName -Algorithm SHA256).Hash -eq $driver.sha256
        } | Select-Object -First 1
        if (-not $stored) { exit 14 }
        Add-PrinterDriver -Name $model -InfPath $stored.OriginalFileName
    }
    if (-not (Get-PrinterDriver -Name $model)) { exit 14 }
} catch { exit 14 }

try {
    $queues = @(Get-Printer)
    if ($queues | Where-Object { $_.DriverName -eq $model -or $_.Name -eq $model }) { exit 0 }
    $devices = @(Get-PnpDevice -PresentOnly | Where-Object {
        $_.InstanceId -like 'USBPRINT\ZENPERT4T530\*' -and
        (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName 'DEVPKEY_Device_HardwareIds').Data -contains 'USBPRINT\zenpert4T53059A9'
    })
    if ($devices.Count -ne 1) { exit 0 }
    $deviceKey = Join-Path 'HKLM:\SYSTEM\CurrentControlSet\Enum' $devices[0].InstanceId
    $parameters = Join-Path $deviceKey 'Device Parameters'
    $port = Get-ItemPropertyValue -LiteralPath $parameters -Name PortName -ErrorAction SilentlyContinue
    if ($port -match '^USB[0-9]+$' -and
        (Get-PrinterPort -Name $port -ErrorAction SilentlyContinue) -and
        -not ($queues | Where-Object { ($_.PortName -split ',') -contains $port })) {
        Add-Printer -Name $model -DriverName $model -PortName $port
    }
} catch { exit 16 }
exit 0
'@

try {
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($registerDriver.Replace('__DRIVER_INPUT__', $inputBase64)))
    $windowsPowerShell = Join-Path $PSHOME 'powershell.exe'
    $register = Start-Process -FilePath $windowsPowerShell -ArgumentList @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encoded) -Verb RunAs -Wait -PassThru
    exit $register.ExitCode
} catch [System.ComponentModel.Win32Exception] {
    if ($_.Exception.NativeErrorCode -eq 1223 -or $_.Exception.NativeErrorCode -eq 5) { exit 13 }
    exit 14
} catch { exit 14 }
