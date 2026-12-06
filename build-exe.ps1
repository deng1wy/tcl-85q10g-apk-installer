# 打包成单文件 exe（需要 ps2exe 模块）
#
# 用法：
#   pwsh -File .\build-exe.ps1
#   pwsh -File .\build-exe.ps1 -Version 1.0.1.0
#
# 产物：
#   TCL 85Q10G APK安装助手.exe          含 ADB：内嵌 adb 三件套 + scrcpy，开箱即用
#   TCL 85Q10G APK安装助手-无ADB版.exe  不含 ADB：体积小，需自备 adb.exe

param(
    [string]$Ps2exePath = 'E:\文档\PowerShell\Modules\ps2exe\1.0.18\ps2exe.psd1',
    [string]$AdbDir = 'C:\platform-tools',
    [string]$Version = ''
)

$ErrorActionPreference = 'Stop'

$dir = $PSScriptRoot
if (-not $dir) { $dir = (Get-Location).Path }

$src     = Join-Path $dir '装机助手.ps1'
$ico     = Join-Path $dir 'icon.ico'
$outFull = Join-Path $dir 'TCL 85Q10G APK安装助手.exe'
$outLite = Join-Path $dir 'TCL 85Q10G APK安装助手-无ADB版.exe'

# 版本号默认从源码里的 $script:AppVersion 读，保证 exe 和界面显示的版本一致
if (-not $Version) {
    $m = Select-String -LiteralPath $src -Pattern "\`$script:AppVersion\s*=\s*'([\d.]+)'" | Select-Object -First 1
    if ($m) { $Version = "$($m.Matches[0].Groups[1].Value).0" }
    else { throw '没能从源码里读到版本号，请用 -Version 指定' }
}

Import-Module $Ps2exePath -Force

foreach ($old in @($outFull, $outLite)) {
    if (Test-Path -LiteralPath $old) { Remove-Item -LiteralPath $old -Force }
}

# 含 ADB 版：内嵌 adb 三件套 + scrcpy
$emb = @{}
foreach ($n in @('adb.exe', 'AdbWinApi.dll', 'AdbWinUsbApi.dll')) {
    $p = Join-Path $AdbDir $n
    if (Test-Path -LiteralPath $p) { $emb["%TEMP%\TCL85Q10G装机助手\$n"] = $p }
}

$scDir = Join-Path $dir 'scrcpy'
if (Test-Path -LiteralPath $scDir) {
    # 排除 adb 三件套：ps2exe 用文件名当资源名，和根目录那份重名会 CS1508
    $skip = @('adb.exe', 'AdbWinApi.dll', 'AdbWinUsbApi.dll')
    Get-ChildItem -LiteralPath $scDir -File |
        Where-Object { $_.Extension -ne '.orig' -and $skip -notcontains $_.Name } |
        ForEach-Object {
            $emb["%TEMP%\TCL85Q10G装机助手\scrcpy\$($_.Name)"] = $_.FullName
        }
}

$common = @{
    inputFile = $src
    noConsole = $true
    x64       = $true
    version   = $Version
    product   = 'TCL 85Q10G APK安装助手'
    company   = 'TCL 85Q10G'
}
if (Test-Path -LiteralPath $ico) { $common.iconFile = $ico }

Invoke-ps2exe @common -outputFile $outFull `
    -title 'TCL 85Q10G APK安装助手' `
    -description '把 APK 自动拷到 TCL 85Q10G 电视 U 盘并安装（含 ADB）' `
    -embedFiles $emb

Invoke-ps2exe @common -outputFile $outLite `
    -title 'TCL 85Q10G APK安装助手（无ADB版）' `
    -description '把 APK 自动拷到 TCL 85Q10G 电视 U 盘并安装（需自备 ADB）'

foreach ($f in @($outFull, $outLite)) {
    if (Test-Path -LiteralPath $f) {
        'OK 生成: {0}  {1} MB' -f $f, [math]::Round((Get-Item -LiteralPath $f).Length / 1MB, 2)
    } else { "FAILED: $f" }
}
