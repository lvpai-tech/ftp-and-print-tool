# Bundled Windows PowerShell adapter for WinRT PDF rendering and the selected driver.
param([switch]$CheckPaper, [switch]$RegisterPaper)

$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSVersion.Major -ne 5) { throw 'Windows PowerShell 5 is required for WinRT' }
if (-not ($CheckPaper -or $RegisterPaper) -and (-not $env:LVPAI_PICKUP_PDF -or -not (Test-Path -LiteralPath $env:LVPAI_PICKUP_PDF -PathType Leaf))) { exit 22 }

Add-Type -AssemblyName System.Drawing
[double]$widthMm = 54
[double]$heightMm = 90
if ($env:LVPAI_PICKUP_WIDTH_MM -or $env:LVPAI_PICKUP_HEIGHT_MM) {
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $style = [Globalization.NumberStyles]::Float
    if (-not [double]::TryParse($env:LVPAI_PICKUP_WIDTH_MM, $style, $culture, [ref]$widthMm) -or
        -not [double]::TryParse($env:LVPAI_PICKUP_HEIGHT_MM, $style, $culture, [ref]$heightMm) -or
        [double]::IsNaN($widthMm) -or [double]::IsNaN($heightMm) -or
        $widthMm -lt 30 -or $widthMm -gt 300 -or $heightMm -lt 30 -or $heightMm -gt 400) { exit 23 }
}
$width = $widthMm / 25.4 * 100
$height = $heightMm / 25.4 * 100
if ([string]::IsNullOrWhiteSpace($env:LVPAI_PICKUP_PRINTER)) { exit 23 }
$settings = [System.Drawing.Printing.PrinterSettings]::new()
$settings.PrinterName = $env:LVPAI_PICKUP_PRINTER
if (-not $settings.IsValid) {
    if ($CheckPaper -or $RegisterPaper) { exit 23 }
    exit 21
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class PickupPaperDriver {
    [StructLayout(LayoutKind.Sequential)]
    private struct PrinterDefaults {
        public IntPtr DataType, DevMode;
        public int Access;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct FormInfo {
        public int Flags;
        public string Name;
        public int Width, Height, Left, Top, Right, Bottom;
    }

    [DllImport("kernel32.dll")] private static extern IntPtr GlobalLock(IntPtr handle);
    [DllImport("kernel32.dll")] private static extern bool GlobalUnlock(IntPtr handle);
    [DllImport("kernel32.dll")] private static extern IntPtr GlobalFree(IntPtr handle);
    [DllImport("gdi32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateDC(string driver, string device, string port, IntPtr mode);
    [DllImport("gdi32.dll")] private static extern int GetDeviceCaps(IntPtr dc, int index);
    [DllImport("gdi32.dll")] private static extern bool DeleteDC(IntPtr dc);
    [DllImport("winspool.drv", CharSet = CharSet.Unicode)]
    private static extern bool OpenPrinter(string queue, out IntPtr printer, ref PrinterDefaults defaults);
    [DllImport("winspool.drv")] private static extern bool ClosePrinter(IntPtr printer);
    [DllImport("winspool.drv", CharSet = CharSet.Unicode)]
    private static extern bool GetForm(IntPtr printer, string name, int level, IntPtr buffer, int length, out int needed);
    [DllImport("winspool.drv", CharSet = CharSet.Unicode)]
    private static extern bool AddForm(IntPtr printer, int level, ref FormInfo form);

    public static bool Matches(string queue, IntPtr handle, double width, double height) {
        const int dpiX = 88, dpiY = 90, physicalWidth = 110, physicalHeight = 111;
        if (handle == IntPtr.Zero) return false;
        IntPtr mode = GlobalLock(handle);
        try {
            if (mode == IntPtr.Zero) return false;
            IntPtr dc = CreateDC("WINSPOOL", queue, null, mode);
            if (dc == IntPtr.Zero) return false;
            try {
                int x = GetDeviceCaps(dc, dpiX), y = GetDeviceCaps(dc, dpiY);
                return x > 0 && y > 0 &&
                    Math.Abs(100.0 * GetDeviceCaps(dc, physicalWidth) / x - width) <= 2 &&
                    Math.Abs(100.0 * GetDeviceCaps(dc, physicalHeight) / y - height) <= 2;
            } finally { DeleteDC(dc); }
        } finally {
            if (mode != IntPtr.Zero) GlobalUnlock(handle);
            GlobalFree(handle);
        }
    }

    public static bool Register(string queue, string name, int width, int height) {
        const int administerAndUse = 0xC, printerForm = 2;
        IntPtr printer;
        var defaults = new PrinterDefaults { Access = administerAndUse };
        if (!OpenPrinter(queue, out printer, ref defaults)) return false;
        try {
            var form = new FormInfo { Flags = printerForm, Name = name, Width = width,
                Height = height, Right = width, Bottom = height };
            AddForm(printer, 1, ref form);
            int needed;
            GetForm(printer, name, 1, IntPtr.Zero, 0, out needed);
            if (needed <= 0) return false;
            IntPtr buffer = Marshal.AllocHGlobal(needed);
            try {
                if (!GetForm(printer, name, 1, buffer, needed, out needed)) return false;
                var saved = (FormInfo)Marshal.PtrToStructure(buffer, typeof(FormInfo));
                return saved.Width == width && saved.Height == height;
            } finally { Marshal.FreeHGlobal(buffer); }
        } finally { ClosePrinter(printer); }
    }
}
'@

$pageSettings = $settings.DefaultPageSettings
$pageSettings.Landscape = $false
function Test-PaperSize($Candidate) {
    $pageSettings.PaperSize = $Candidate
    $mode = $settings.GetHdevmode($pageSettings)
    return [PickupPaperDriver]::Matches($settings.PrinterName, $mode, $width, $height)
}

$paper = $settings.PaperSizes | Where-Object {
    [Math]::Abs($_.Width - $width) -le 2 -and [Math]::Abs($_.Height - $height) -le 2
} | Sort-Object { [Math]::Abs($_.Width - $width) + [Math]::Abs($_.Height - $height) } |
    Where-Object { Test-PaperSize $_ } | Select-Object -First 1
if ($null -eq $paper) {
    $paper = [System.Drawing.Printing.PaperSize]::new('Zhenji Pickup', [int]$width, [int]$height)
    if (-not (Test-PaperSize $paper)) { exit 21 }
    if ($RegisterPaper) {
        $formWidth = [int]($widthMm * 1000)
        $formHeight = [int]($heightMm * 1000)
        $invariant = [Globalization.CultureInfo]::InvariantCulture
        $formName = 'Zhenji {0}x{1}mm' -f ($formWidth / 1000).ToString($invariant), ($formHeight / 1000).ToString($invariant)
        if ([PickupPaperDriver]::Register($settings.PrinterName, $formName, $formWidth, $formHeight)) {
            Write-Output 'registered'
        } else {
            Write-Output 'custom'
        }
    }
} elseif ($RegisterPaper) {
    Write-Output 'listed'
}
if ($RegisterPaper) { exit 0 }
if ($CheckPaper) { exit 0 }

Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Data.Pdf.PdfDocument, Windows.Data.Pdf, ContentType = WindowsRuntime]
$null = [Windows.Data.Pdf.PdfPageRenderOptions, Windows.Data.Pdf, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.DataReader, Windows.Storage.Streams, ContentType = WindowsRuntime]
$methods = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1
}
$operationTask = $methods | Where-Object {
    $_.IsGenericMethodDefinition -and $_.GetGenericArguments().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
}
$actionTask = $methods | Where-Object {
    -not $_.IsGenericMethodDefinition -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
}

function Wait-PdfOperation($Operation, [type]$ResultType) {
    $task = $operationTask.MakeGenericMethod($ResultType).Invoke($null, @($Operation))
    return $task.GetAwaiter().GetResult()
}

function Read-PdfPageBitmap($Page, [uint32]$Width, [uint32]$Height) {
    $output = [Windows.Storage.Streams.InMemoryRandomAccessStream]::new()
    try {
        $options = [Windows.Data.Pdf.PdfPageRenderOptions]::new()
        $options.DestinationWidth = $Width
        $options.DestinationHeight = $Height
        $task = $actionTask.Invoke($null, @($Page.RenderToStreamAsync($output, $options)))
        $null = $task.GetAwaiter().GetResult()
        $reader = [Windows.Storage.Streams.DataReader]::new($output.GetInputStreamAt(0))
        try {
            $size = Wait-PdfOperation ($reader.LoadAsync([uint32]$output.Size)) ([uint32])
            $bytes = [byte[]]::new($size)
            $reader.ReadBytes($bytes)
            return ,$bytes
        } finally {
            $reader.Dispose()
        }
    } finally {
        $output.Dispose()
    }
}

try {
    $file = Wait-PdfOperation ([Windows.Storage.StorageFile]::GetFileFromPathAsync($env:LVPAI_PICKUP_PDF)) ([Windows.Storage.StorageFile])
    $pdf = Wait-PdfOperation ([Windows.Data.Pdf.PdfDocument]::LoadFromFileAsync($file)) ([Windows.Data.Pdf.PdfDocument])
    if ($pdf.PageCount -lt 1 -or $pdf.PageCount -gt 500) { exit 22 }
    for ($index = 0; $index -lt $pdf.PageCount; $index++) {
        $page = $pdf.GetPage($index)
        try {
            if ([Math]::Abs($page.Size.Width / 96 * 100 - $width) -gt 1 -or
                [Math]::Abs($page.Size.Height / 96 * 100 - $height) -gt 1) { exit 22 }
        } finally {
            $page.Dispose()
        }
    }
} catch {
    Write-Error -ErrorAction Continue $_
    exit 22
}

$document = [System.Drawing.Printing.PrintDocument]::new()
try {
    $settings.Copies = 1
    if ($settings.CanDuplex) { $settings.Duplex = [System.Drawing.Printing.Duplex]::Simplex }
    $document.PrinterSettings = $settings
    $document.DocumentName = [IO.Path]::GetFileName($env:LVPAI_PICKUP_PDF)
    $document.DefaultPageSettings.PaperSize = $paper
    $document.DefaultPageSettings.Landscape = $false
    $document.PrintController = [System.Drawing.Printing.StandardPrintController]::new()
    $progress = @{ Page = 0 }
    $document.add_PrintPage({
        param($sender, $eventArgs)
        if ([Math]::Abs($eventArgs.PageBounds.Width - $width) -gt 2 -or
            [Math]::Abs($eventArgs.PageBounds.Height - $height) -gt 2) {
            throw 'The printer driver changed the requested card size'
        }
        $page = $pdf.GetPage($progress.Page)
        try {
            # Render one page at 600 DPI, then draw in physical units from the paper origin.
            $bytes = Read-PdfPageBitmap $page ([uint32]($width * 6)) ([uint32]($height * 6))
            $stream = [IO.MemoryStream]::new($bytes)
            try {
                $image = [System.Drawing.Image]::FromStream($stream)
                try {
                    $eventArgs.Graphics.PageUnit = [System.Drawing.GraphicsUnit]::Inch
                    $rectangle = [System.Drawing.RectangleF]::new(
                        -$eventArgs.PageSettings.HardMarginX / 100, -$eventArgs.PageSettings.HardMarginY / 100,
                        $width / 100, $height / 100)
                    $eventArgs.Graphics.DrawImage($image, $rectangle)
                } finally {
                    $image.Dispose()
                }
            } finally {
                $stream.Dispose()
            }
        } finally {
            $page.Dispose()
        }
        $progress.Page++
        $eventArgs.HasMorePages = $progress.Page -lt $pdf.PageCount
    })
    $document.Print()
    if ($progress.Page -ne $pdf.PageCount) { throw 'The driver did not accept all pages' }
} finally {
    $document.Dispose()
}
