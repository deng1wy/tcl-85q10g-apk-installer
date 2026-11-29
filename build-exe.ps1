# 打包成单文件 exe（需要 ps2exe 模块）
# 用法：改好下面三个路径后执行  pwsh -File .\build-exe.ps1

$ErrorActionPreference = 'Stop'

$ps2exePath = 'E:\文档\PowerShell\Modules\ps2exe\1.0.18\ps2exe.psd1'   # ps2exe 模块路径
$dir        = 'E:\豆包项目\TV装机助手'                                  # 源码目录（含 装机助手.ps1 / icon.ico）
$adbDir     = 'C:\platform-tools'                                       # platform-tools 目录
$outName    = 'TCL 85Q10G APK安装助手.exe'

Import-Module $ps2exePath -Force

$src = Join-Path $dir '装机助手.ps1'
$out = Join-Path $dir $outName
$ico = Join-Path $dir 'icon.ico'

if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force }

$emb = @{
    '%TEMP%\TCL85Q10G装机助手\adb.exe'          = (Join-Path $adbDir 'adb.exe')
    '%TEMP%\TCL85Q10G装机助手\AdbWinApi.dll'    = (Join-Path $adbDir 'AdbWinApi.dll')
    '%TEMP%\TCL85Q10G装机助手\AdbWinUsbApi.dll' = (Join-Path $adbDir 'AdbWinUsbApi.dll')
}

$params = @{
    inputFile  = $src
    outputFile = $out
    noConsole  = $true
    x64        = $true
    embedFiles = $emb
    version    = '1.1.0.0'
    title      = 'TCL 85Q10G APK安装助手'
}
if (Test-Path -LiteralPath $ico) { $params.iconFile = $ico }

Invoke-ps2exe @params

if (Test-Path -LiteralPath $out) {
    'OK 生成: {0}  {1} MB' -f $out, [math]::Round((Get-Item -LiteralPath $out).Length / 1MB, 2)
} else { 'FAILED' }
