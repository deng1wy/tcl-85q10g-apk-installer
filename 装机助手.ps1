<#  ============================================================
    TCL 85Q10G APK安装助手
    把 APK 拖进窗口（或丢进「待安装」文件夹），自动完成：
      adb 连接电视 -> 推送 U 盘 /APK -> MD5 校验
      -> 电视卫士 应用管理/应用安装/U盘/APK 目录 选中
      -> 确认未认证提示 -> 安装 -> 核对版本
      -> 清理 U 盘安装包（本机源文件保留）
    适用于 TCL 电视（电视卫士 com.tcl.guard）走 U 盘安装的固定流程。
    ============================================================ #>

param(
    [string]$Apk,          # 传入则直接处理该文件（不弹窗），用于测试/右键发送
    [switch]$DeleteLocal   # 加上则连本机源文件一起删除（默认保留）
)

$script:AppVersion = '1.1.3'   # 每次修复/更新递增，界面和日志都会显示

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# adb 输出是 UTF-8，避免被系统默认 GBK 解码导致中文变乱码
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
$OutputEncoding = [System.Text.Encoding]::UTF8

# 定位程序根目录：打包成 exe 时取 exe 所在目录，直接运行 ps1 时取脚本目录
function Get-AppRootPath {
    try {
        $mm = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($mm) {
            $n = [IO.Path]::GetFileNameWithoutExtension($mm).ToLower()
            if ($n -notin @('pwsh', 'powershell', 'powershell_ise', 'cmd', 'explorer', 'wscript', 'cscript')) {
                return (Split-Path -Parent $mm)
            }
        }
    } catch {}
    if ($PSScriptRoot) { return $PSScriptRoot }
    return (Split-Path -Parent $MyInvocation.MyCommand.Path)
}
$script:Root = Get-AppRootPath
$script:ConfigPath = Join-Path $script:Root 'config.json'
$script:InboxDir   = Join-Path $script:Root '待安装'
$script:LogDir     = Join-Path $script:Root '日志'
$script:LogFile    = Join-Path $script:LogDir ('install-{0:yyyyMMdd}.log' -f (Get-Date))

if (-not (Test-Path -LiteralPath $script:InboxDir)) { New-Item -ItemType Directory -Path $script:InboxDir -Force | Out-Null }
if (-not (Test-Path -LiteralPath $script:LogDir))   { New-Item -ItemType Directory -Path $script:LogDir  -Force | Out-Null }

# ---------- 配置 ----------
$script:Cfg = [ordered]@{
    DeviceIp  = '192.168.3.39'
    AdbPath   = 'C:\platform-tools\adb.exe'
    UsbApkDir = '/storage/0000-0000/APK'
    GuardPkg  = 'com.tcl.guard'
}
if (Test-Path -LiteralPath $script:ConfigPath) {
    try {
        $loaded = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in $script:Cfg.Keys) { if ($loaded.$k) { $script:Cfg[$k] = $loaded.$k } }
    } catch {}
}
$script:Adb  = $script:Cfg.AdbPath
if (-not (Test-Path -LiteralPath $script:Adb)) {
    $cand = @(
        (Join-Path $script:Root 'adb.exe'),
        (Join-Path $PSScriptRoot 'adb.exe'),
        (Join-Path $env:TEMP 'TCL85Q10G装机助手\adb.exe')     # 打包 exe 时 adb 解压到这里
    )
    foreach ($c in $cand) {
        if ($c -and (Test-Path -LiteralPath $c)) { $script:Adb = $c; break }
    }
    if (-not (Test-Path -LiteralPath $script:Adb)) {
        $cmdAdb = Get-Command adb -ErrorAction SilentlyContinue
        if ($cmdAdb) { $script:Adb = $cmdAdb.Source }
    }
}
$script:Dev  = "$($script:Cfg.DeviceIp):5555"
$script:UsbApkDir = $script:Cfg.UsbApkDir
$script:LogBox = $null

# ---------- 日志 ----------
function Add-Log {
    param([string]$Msg, [string]$Level = 'INFO')
    $ts = Get-Date -Format 'HH:mm:ss'
    $color = switch ($Level) { 'OK' {'#1B7F3B'} 'ERR' {'#C0392B'} 'STEP' {'#1F4E9C'} default {'#333333'} }
    $line = "[$ts] $Msg"
    if ($script:LogBox) {
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.SelectionLength = 0
        $script:LogBox.SelectionColor = [System.Drawing.ColorTranslator]::FromHtml($color)
        $script:LogBox.AppendText($line + "`r`n")
        $script:LogBox.ScrollToCaret()
        [System.Windows.Forms.Application]::DoEvents()
    } else { Write-Host $line }
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch {}
}

function Stop-WithError {
    param([string]$Msg)
    Add-Log $Msg 'ERR'
    throw $Msg
}

# ---------- adb ----------
function Save-Config {
    try {
        $j = "{`r`n" +
             "    `"DeviceIp`": `"$($script:Cfg.DeviceIp)`",`r`n" +
             "    `"AdbPath`": `"$($script:Cfg.AdbPath -replace '\\', '\\')`",`r`n" +
             "    `"UsbApkDir`": `"$($script:Cfg.UsbApkDir)`",`r`n" +
             "    `"GuardPkg`": `"$($script:Cfg.GuardPkg)`"`r`n" +
             "}`r`n"
        [System.IO.File]::WriteAllText($script:ConfigPath, $j, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Get-FileMd5 {
    param([string]$Path)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { $bytes = $md5.ComputeHash($fs) } finally { $fs.Dispose(); $md5.Dispose() }
    return ((([BitConverter]::ToString($bytes)) -replace '-', '').ToLower())
}

function Invoke-Adb {
    param([string[]]$Arguments)
    $out = & $script:Adb @Arguments 2>&1
    return ($out | Out-String)
}

function Assert-Adb {
    if (-not (Test-Path -LiteralPath $script:Adb)) { Stop-WithError "找不到 adb：$($script:Adb)，请在 config.json 里改 AdbPath" }
}

function Connect-Device {
    Assert-Adb
    Add-Log "连接电视 $($script:Cfg.DeviceIp) ..." 'STEP'
    Invoke-Adb @('connect', $script:Dev) | Out-Null
    for ($i = 1; $i -le 5; $i++) {
        Start-Sleep -Seconds 1
        $state = (Invoke-Adb @('-s', $script:Dev, 'get-state')).Trim()
        if ($state -eq 'device') {
            $model = (Invoke-Adb @('-s', $script:Dev, 'shell', 'getprop ro.product.model')).Trim()
            Add-Log "已连接：$model" 'OK'
            return $true
        }
    }
    Add-Log "连接失败。请确认电视已开机、和电脑在同一 WiFi、电视上已开启「ADB 调试」。" 'ERR'
    return $false
}

# ---------- UI 自动化 ----------
function Press {
    param([int]$Key, [int]$Delay = 380)
    Invoke-Adb @('-s', $script:Dev, 'shell', "input keyevent $Key") | Out-Null
    Start-Sleep -Milliseconds $Delay
    [System.Windows.Forms.Application]::DoEvents()
}

function Get-Nodes {
    param([int]$Retry = 5)
    $raw = ''
    $tmp = Join-Path $env:TEMP 'tv_ui_dump.xml'
    for ($i = 0; $i -lt $Retry; $i++) {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        $dumpOut = Invoke-Adb @('-s', $script:Dev, 'shell', 'uiautomator dump /sdcard/_d.xml')
        if ($dumpOut -match 'dumped to') {
            # 用 pull 取回来，直接按 UTF-8 读文件，避免控制台编码把中文弄成乱码
            Invoke-Adb @('-s', $script:Dev, 'pull', '/sdcard/_d.xml', $tmp) | Out-Null
            if (Test-Path -LiteralPath $tmp) {
                $raw = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)
                if ($raw -match '<node') { break }
            }
        }
        Start-Sleep -Milliseconds 1200
        [System.Windows.Forms.Application]::DoEvents()
    }
    if ($raw -notmatch '<node') { Stop-WithError '读取电视界面失败（uiautomator 无输出）' }

    $nodes = New-Object System.Collections.ArrayList
    foreach ($m in [regex]::Matches($raw, '<node\s[^>]*>')) {
        $s = $m.Value
        $t = [regex]::Match($s, 'text="([^"]*)"').Groups[1].Value
        $b = [regex]::Match($s, 'bounds="([^"]*)"').Groups[1].Value
        $f = [regex]::Match($s, 'focused="([^"]*)"').Groups[1].Value -eq 'true'
        if ($b -notmatch '\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]') { continue }
        $x1 = [int]$Matches[1]; $y1 = [int]$Matches[2]; $x2 = [int]$Matches[3]; $y2 = [int]$Matches[4]
        if ($x2 -lt $x1) { $tmp = $x1; $x1 = $x2; $x2 = $tmp }
        if ($y2 -lt $y1) { $tmp = $y1; $y1 = $y2; $y2 = $tmp }
        [void]$nodes.Add([pscustomobject]@{
            Text    = $t
            X1 = $x1; Y1 = $y1; X2 = $x2; Y2 = $y2
            CX = ($x1 + $x2) / 2; CY = ($y1 + $y2) / 2
            W = $x2 - $x1; H = $y2 - $y1
            Area = ($x2 - $x1) * ($y2 - $y1)
            Focused = $f
        })
    }
    return $nodes
}

function Get-Focused {
    param($Nodes)
    return ($Nodes | Where-Object { $_.Focused } | Sort-Object Area -Descending | Select-Object -First 1)
}

function Test-Overlap {
    param($a, $b)
    if ($a.Area -gt 1000000) { return $false }   # 全屏级节点不作为命中依据
    return ($a.X1 -lt $b.X2 -and $b.X1 -lt $a.X2 -and $a.Y1 -lt $b.Y2 -and $b.Y1 -lt $a.Y2)
}

# 网格类界面兜底：先归位到左上角，再按行列位移
function NavGrid {
    param($Target)
    $n = Get-Nodes
    $cells = $n | Where-Object { $_.Text -and $_.W -gt 100 -and $_.Y1 -gt 150 }
    $xset = @(); foreach ($c in $cells) { if (-not ($xset | Where-Object { [math]::Abs($_ - $c.X1) -lt 30 })) { $xset += $c.X1 } }
    $yset = @(); foreach ($c in $cells) { if (-not ($yset | Where-Object { [math]::Abs($_ - $c.Y1) -lt 60 })) { $yset += $c.Y1 } }
    $xset = @($xset | Sort-Object); $yset = @($yset | Sort-Object)
    $col = 0; for ($i = 0; $i -lt $xset.Count; $i++) { if ([math]::Abs($xset[$i] - $Target.X1) -lt 150) { $col = $i; break } }
    $row = 0; for ($i = 0; $i -lt $yset.Count; $i++) { if ([math]::Abs($yset[$i] - $Target.Y1) -lt 150) { $row = $i; break } }
    Add-Log "  网格定位：第 $($row+1) 行第 $($col+1) 列"
    for ($i = 0; $i -lt 5; $i++) { Press 19 -Delay 320 }
    for ($i = 0; $i -lt 8; $i++) { Press 21 -Delay 320 }
    for ($i = 0; $i -lt $col; $i++) { Press 22 -Delay 320 }
    for ($i = 0; $i -lt $row; $i++) { Press 20 -Delay 320 }
    Press 66 -Delay 2000
}

# 用遥控焦点导航到指定文本并确认进入
function NavTo {
    param([string]$Text, [int]$After = 2500, [switch]$Contains, [switch]$Grid)
    $target = $null
    for ($i = 0; $i -lt 10; $i++) {
        $nodes = Get-Nodes
        if ($Contains) { $t = $nodes | Where-Object { $_.Text -like "*$Text*" } | Select-Object -First 1 }
        else            { $t = $nodes | Where-Object { $_.Text -eq   $Text  } | Select-Object -First 1 }
        if (-not $t) {
            $cur = ($nodes | Where-Object { $_.Text } | ForEach-Object { $_.Text }) -join ' | '
            if ($i -lt 4) { Add-Log "  暂未看到「$Text」，当前界面：$cur"; Start-Sleep -Seconds 2; continue }
            Stop-WithError "界面上找不到「$Text」（界面：$cur）"
        }
        $target = $t
        if ($Grid) {
            NavGrid $t
            Start-Sleep -Milliseconds $After
            return
        }
        $f = Get-Focused $nodes
        if (-not $f) {
            Add-Log "  当前没有焦点，按方向键激活 ..."
            Press 20 -Delay 600
            Press 22 -Delay 600
            continue
        }

        if (Test-Overlap $f $t) {
            Add-Log "  已选中「$Text」，确认进入" 
            Press 66
            Start-Sleep -Milliseconds $After
            [System.Windows.Forms.Application]::DoEvents()
            return
        }
        $dx = $t.CX - $f.CX; $dy = $t.CY - $f.CY
        if ([math]::Abs($dx) -ge [math]::Abs($dy)) { if ($dx -gt 0) { Press 22 } else { Press 21 } }
        else                                       { if ($dy -gt 0) { Press 20 } else { Press 19 } }
    }
    if ($target) {
        Add-Log "  直接位移没走通，改用网格定位 ..."
        NavGrid $target
        Start-Sleep -Milliseconds $After
        return
    }
    Stop-WithError "无法把焦点移到「$Text」"
}

# ---------- 包信息 ----------
function Get-PackageStamps {
    $out = Invoke-Adb @('-s', $script:Dev, 'shell', 'dumpsys package')
    $map = @{}
    $cur = $null
    foreach ($line in ($out -split "`r?`n")) {
        if ($line -match '^\s*Package \[([^\]]{2,})\]\s*\(?') { $cur = $Matches[1]; continue }
        if ($cur -and $line -match '^\s*lastUpdateTime=(\S+ \S+)') { $map[$cur] = $Matches[1]; $cur = $null }
    }
    return $map
}

function Get-PackageVersion {
    param([string]$Pkg)
    $out = Invoke-Adb @('-s', $script:Dev, 'shell', "dumpsys package $Pkg")
    $v = [regex]::Match($out, 'versionName=(\S+)').Groups[1].Value
    $u = [regex]::Match($out, 'lastUpdateTime=([^\r\n]+)').Groups[1].Value.Trim()
    return [pscustomobject]@{ Version = $v; Updated = $u }
}

function Get-ForegroundPkg {
    # 当前前台窗口属于哪个包（电视卫士能否显示，靠它判断）
    try {
        $out = Invoke-Adb @('-s', $script:Dev, 'shell', 'dumpsys window windows | grep mCurrentFocus')
        if ($out -match 'mCurrentFocus=Window\{[^\s]+\s+u0\s+([A-Za-z0-9_.]+)/') { return $Matches[1] }
    } catch { }
    return ''
}

function Get-AccessibilityServiceComponent {
    param([string]$Pkg)
    # 从 dumpsys package 里找该包注册的无障碍服务组件名（图标被隐藏的应用，靠它把进程拉起来）
    try {
        $out = Invoke-Adb @('-s', $script:Dev, 'shell', "dumpsys package $Pkg")
        if ($out -match ([regex]::Escape($Pkg) + '/[A-Za-z0-9_.]*AccessibilityService')) { return $Matches[0] }
    } catch { }
    return ''
}

function Restart-KilledApp {
    param([string]$Pkg)
    # 工具在安装过程中停掉过的应用，装完负责把它拉回来（后台服务不能就这么中断）
    Add-Log "重新拉起被停掉的「$Pkg」..." 'STEP'
    # 1) 有桌面入口的应用：直接 monkey 启动
    $r1 = Invoke-Adb @('-s', $script:Dev, 'shell', "monkey -p $Pkg -c android.intent.category.LAUNCHER 1")
    Start-Sleep -Milliseconds 1500
    if ($r1 -match 'No activities found') {
        Invoke-Adb @('-s', $script:Dev, 'shell', "monkey -p $Pkg -c android.intent.category.LEANBACK_LAUNCHER 1") | Out-Null
        Start-Sleep -Milliseconds 1500
    }
    $ps = (Invoke-Adb @('-s', $script:Dev, 'shell', "ps -A | grep $Pkg")).Trim()
    if ($ps) { Add-Log "「$Pkg」已恢复运行" 'OK'; return $true }

    # 2) 没有可用桌面入口（图标被应用自己隐藏，如「题了个题」）：用无障碍服务绑定把进程拉起来
    $svc = Get-AccessibilityServiceComponent $Pkg
    if (-not $svc) { Add-Log "「$Pkg」没有启动入口，需在电视上手动打开一次" 'ERR'; return $false }
    $key = 'enabled_accessibility_services'
    $cur = (Invoke-Adb @('-s', $script:Dev, 'shell', "settings get secure $key")).Trim()
    if ($cur -eq 'null') { $cur = '' }
    if ($cur -notlike "*$svc*") {
        $new = if ($cur) { "$($cur):$($svc)" } else { $svc }
    } else {
        $new = $cur   # 已包含：原值重写一次，触发系统重新绑定
    }
    Invoke-Adb @('-s', $script:Dev, 'shell', "settings put secure $key '$new'") | Out-Null
    Start-Sleep -Seconds 6
    $ps2 = (Invoke-Adb @('-s', $script:Dev, 'shell', "ps -A | grep $Pkg")).Trim()
    if ($ps2) { Add-Log "「$Pkg」已通过无障碍绑定拉起" 'OK'; return $true }
    Add-Log "「$Pkg」仍未能自动拉起，请在电视上手动打开一次" 'ERR'
    return $false
}

# ---------- 主流程 ----------
function Install-One {
    param([string]$LocalPath)

    if (-not (Test-Path -LiteralPath $LocalPath)) {
        Add-Log "跳过：文件不存在 —— $LocalPath" 'ERR'
        return @{ OK = $false; Reason = '文件不存在' }
    }
    $size = (Get-Item -LiteralPath $LocalPath).Length
    if ([IO.Path]::GetExtension($LocalPath).ToLower() -ne '.apk') {
        Add-Log "跳过：不是 APK 文件 —— $LocalPath" 'ERR'
        return @{ OK = $false; Reason = '不是 APK 文件' }
    }

    Add-Log ("=" * 60) 'STEP'
    Add-Log "开始处理：$(Split-Path -Leaf $LocalPath)  ($([math]::Round($size/1MB,2)) MB)" 'STEP'
    $script:KilledPkgs = @()   # 本次流程里被工具停掉的应用，装完要负责拉回来

    if (-not (Connect-Device)) { return @{ OK = $false; Reason = 'adb 未连接' } }

    # 1) 推送
    $ascii = [regex]::Replace([IO.Path]::GetFileNameWithoutExtension($LocalPath), '[^A-Za-z0-9\.\-_]', '-')
    if ($ascii.Length -gt 40) { $ascii = $ascii.Substring(0, 40) }
    if (-not $ascii) { $ascii = 'apk-' + (Get-Date -Format 'yyMMddHHmmss') }
    $remoteName = "$ascii.apk"
    $remotePath = "$($script:UsbApkDir)/$remoteName"

    Add-Log "推送安装包到电视 U 盘 ..." 'STEP'
    Invoke-Adb @('-s', $script:Dev, 'shell', "mkdir -p $($script:UsbApkDir)") | Out-Null
    $pushOk = $false
    for ($try = 1; $try -le 2; $try++) {
        $r = Invoke-Adb @('-s', $script:Dev, 'push', $LocalPath, $remotePath)
        if ($r -match '1 file pushed') { $pushOk = $true; break }
        Add-Log "推送第 $try 次失败，重试 ..." 'ERR'
        Start-Sleep -Seconds 2
    }
    if (-not $pushOk) { return @{ OK = $false; Reason = '推送 U 盘失败' } }

    $localMd5 = Get-FileMd5 $LocalPath
    $remoteMd5 = (Invoke-Adb @('-s', $script:Dev, 'shell', "md5sum '$remotePath'")).Trim().Split(' ')[0].ToLower()
    if ($localMd5 -ne $remoteMd5) {
        Add-Log "MD5 不一致（本地 $localMd5 / 电视 $remoteMd5）" 'ERR'
        Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
        return @{ OK = $false; Reason = 'MD5 校验失败' }
    }
    Add-Log ("已拷入 U 盘并校验通过（MD5 " + $localMd5.Substring(0, 8) + "…）") 'OK'

    # 2) 清空 APK 目录里的残留（保证列表只有这一个包）
    $existing = ((Invoke-Adb @('-s', $script:Dev, 'shell', "ls -A $($script:UsbApkDir) 2>/dev/null")).Trim() -split "`r?`n" | Where-Object { $_ })
    $others = $existing | Where-Object { $_ -ne $remoteName }
    if ($others) {
        Add-Log "清除 U 盘 APK 目录里的旧残留：$($others -join ', ')" 
        foreach ($o in $others) { Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$($script:UsbApkDir)/$o'") | Out-Null }
    }

    $before = Get-PackageStamps

    # 3) 打开电视卫士（先按 HOME 回桌面：有应用（如家长锁界面）霸着前台时，电视卫士会被顶回去）
    Add-Log "打开电视卫士 · 应用管理 ..." 'STEP'
    Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 3') | Out-Null
    Start-Sleep -Milliseconds 900
    Invoke-Adb @('-s', $script:Dev, 'shell', "am force-stop $($script:Cfg.GuardPkg)") | Out-Null
    Start-Sleep -Seconds 1
    Invoke-Adb @('-s', $script:Dev, 'shell', "am start -n $($script:Cfg.GuardPkg)/.appmanager.activity.AppManagerActivity") | Out-Null
    Start-Sleep -Seconds 2
    [System.Windows.Forms.Application]::DoEvents()

    # 校验电视卫士是否真到前台；被别的应用顶住时：先试返回键，仍不行才停掉它（记下来，装完负责拉起）
    $skipPkgs = @('com.tcl.cyberui', 'com.android.systemui', 'com.android.launcher3', $script:Cfg.GuardPkg)
    if ((Get-ForegroundPkg) -ne $script:Cfg.GuardPkg) {
        $fg = Get-ForegroundPkg
        if ($fg -and ($skipPkgs -notcontains $fg)) {
            Add-Log "电视卫士被「$fg」顶住前台，先试返回键 ..."
            Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 4') | Out-Null
            Start-Sleep -Milliseconds 1200
            [System.Windows.Forms.Application]::DoEvents()
        }
        for ($try = 1; $try -le 2; $try++) {
            if ((Get-ForegroundPkg) -eq $script:Cfg.GuardPkg) { break }
            $fg = Get-ForegroundPkg
            if ($fg -and ($skipPkgs -notcontains $fg)) {
                Add-Log "停掉顶住前台的「$fg」（本轮结束会自动拉回）"
                Invoke-Adb @('-s', $script:Dev, 'shell', "am force-stop $fg") | Out-Null
                if ($script:KilledPkgs -notcontains $fg) { $script:KilledPkgs += $fg }
                Start-Sleep -Milliseconds 900
            }
            Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 3') | Out-Null
            Start-Sleep -Milliseconds 600
            Invoke-Adb @('-s', $script:Dev, 'shell', "am start -n $($script:Cfg.GuardPkg)/.appmanager.activity.AppManagerActivity") | Out-Null
            Start-Sleep -Seconds 3
            [System.Windows.Forms.Application]::DoEvents()
        }
        if ((Get-ForegroundPkg) -ne $script:Cfg.GuardPkg) {
            Add-Log "电视卫士仍无法到前台，本轮安装中止" 'ERR'
            foreach ($kp in $script:KilledPkgs) { Restart-KilledApp $kp | Out-Null }
            Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
            return @{ OK = $false; Reason = '电视卫士无法启动（被其它应用占用前台）' }
        }
    }
    Start-Sleep -Seconds 4
    [System.Windows.Forms.Application]::DoEvents()
    Press 20 -Delay 700      # 让焦点落到左栏

    # 4) 应用安装 -> U 盘 -> APK 目录
    NavTo '应用安装' -After 3000
    NavTo 'GB/' -Contains -After 3000      # U 盘容量文字，选中磁盘
    NavTo 'APK' -After 2000 -Grid       # APK 文件夹（网格定位）

    # 5) 选中列表里的唯一 APK
    Add-Log "选中 APK 并安装 ..." 'STEP'
    Press 66 -Delay 2200

    # 6) 未认证提示 -> 点「安装」
    $nodes = Get-Nodes
    if ($nodes | Where-Object { $_.Text -eq '安装' }) {
        NavTo '安装' -After 1200
    } else {
        Add-Log "未出现未认证提示，直接等待安装结果" 
    }

    # 7) 等待结果
    Add-Log "安装中，等待电视完成 ..." 'STEP'
    $failWords = @('安装失败', '解析包', '无法安装', '不兼容', '签名', '已停止', '失败')
    $result = 'unknown'
    Start-Sleep -Seconds 6
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Seconds 3
        [System.Windows.Forms.Application]::DoEvents()
        try { $n2 = Get-Nodes -Retry 2 } catch { continue }
        $txt = ($n2 | Where-Object { $_.Text } | ForEach-Object { $_.Text }) -join '|'
        if ($n2 | Where-Object { $_.Text -eq '打开' -or $_.Text -eq '完成' }) { $result = 'done-dialog'; break }
        if ($txt -match '进行安装') { $result = 'back-to-list'; break }
        foreach ($w in $failWords) { if ($txt -like "*$w*") { $result = "fail:$txt"; break } }
        if ($result -like 'fail:*') { break }
    }

    # 8) 核对安装结果
    $after = Get-PackageStamps
    $changed = @()
    foreach ($k in $after.Keys) {
        if ($k -eq $script:Cfg.GuardPkg) { continue }
        if (-not $before.ContainsKey($k) -or $before[$k] -ne $after[$k]) { $changed += $k }
    }

    if ($changed.Count -eq 0) {
        Add-Log "未检测到任何应用被更新/安装。电视上的提示：$result" 'ERR'
        Add-Log "（常见原因：新包版本不高于已装版本，电视拒绝降级；或包不兼容）" 'ERR'
        if ($script:KilledPkgs) {
            foreach ($kp in $script:KilledPkgs) { Restart-KilledApp $kp | Out-Null }
            $script:KilledPkgs = @()
        }
        Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
        return @{ OK = $false; Reason = "安装未生效（$result）" }
    }

    $main = $changed | Sort-Object { $after[$_] } -Descending | Select-Object -First 1
    $info = Get-PackageVersion $main
    Add-Log "安装成功：$main  版本 $($info.Version)  更新于 $($info.Updated)" 'OK'

    # 8.5) 安装完成弹窗：点「打开」把新版本启动起来（更新场景下，应用的后台服务能立刻恢复）
    $launched = $false
    try {
        $pop = Get-Nodes -Retry 2
        $popText = ($pop | Where-Object { $_.Text } | ForEach-Object { $_.Text }) -join '|'
        if ($popText) { Add-Log "安装完成弹窗：$popText" }
        if ($pop | Where-Object { $_.Text -eq '打开' }) {
            NavTo '打开' -After 3000
            $launched = $true
            Add-Log "已点「打开」，新版本应用已启动" 'OK'
            Start-Sleep -Seconds 3
        }
    } catch { Add-Log "点「打开」失败：$($_.Exception.Message)" 'ERR' }

    # 9) 收尾界面（没启动应用时才退回桌面；启动了就把应用留在前台）
    if (-not $launched) {
        Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 4') | Out-Null
        Start-Sleep -Milliseconds 800
        Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 3') | Out-Null
        Start-Sleep -Seconds 1
    }
    # 9.5) 过程中被工具停掉的应用：装完拉回来，避免它的后台服务（如「题了个题」8099）中断
    if ($script:KilledPkgs) {
        foreach ($kp in $script:KilledPkgs) { Restart-KilledApp $kp | Out-Null }
        $script:KilledPkgs = @()
    }
    Invoke-Adb @('-s', $script:Dev, 'shell', 'rm -f /sdcard/_d.xml') | Out-Null

    # 10) 清理
    Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
    $left = ((Invoke-Adb @('-s', $script:Dev, 'shell', "ls -A $($script:UsbApkDir) 2>/dev/null")).Trim())
    if ($left) { Add-Log "U 盘 APK 目录仍有残留：$left" 'ERR' } else { Add-Log 'U 盘安装包已清理' 'OK' }

    if ($DeleteLocal) {
        try { Remove-Item -LiteralPath $LocalPath -Force; Add-Log "本机安装包已删除：$LocalPath" 'OK' }
        catch { Add-Log "本机安装包删除失败：$LocalPath" 'ERR' }
    } else {
        Add-Log "本机安装包已保留：$LocalPath" 'OK'
    }

    return @{ OK = $true; Pkg = $main; Version = $info.Version }
}

# ---------- 无人值守入口 ----------
if ($Apk) {
    try { $r = Install-One $Apk; if (-not $r.OK) { exit 1 } }
    catch { Add-Log "失败：$($_.Exception.Message)" 'ERR'; exit 1 }
    exit 0
}

# ---------- GUI ----------
[System.Windows.Forms.Application]::EnableVisualStyles()

$form = New-Object System.Windows.Forms.Form
$form.Text = "TCL 85Q10G APK安装助手 v$($script:AppVersion)"
$form.Size = New-Object System.Drawing.Size(920, 640)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
# 窗口标题栏图标：直接取 exe 自带图标
try {
    $exePath = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
    if ($exePath -and $exePath.ToLower().EndsWith('.exe')) {
        $form.Icon = [System.Drawing.Icon]::ExtractAssociatedIcon($exePath)
    }
} catch {}

$lblTitle = New-Object System.Windows.Forms.Label
$lblTitle.Text = 'TCL 85Q10G APK安装助手'
$lblTitle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 15, [System.Drawing.FontStyle]::Bold)
$lblTitle.ForeColor = [System.Drawing.Color]::FromArgb(31, 78, 156)
$lblTitle.Location = New-Object System.Drawing.Point(16, 14)
$lblTitle.AutoSize = $true
$form.Controls.Add($lblTitle)

$lblVer = New-Object System.Windows.Forms.Label
$lblVer.Text = "v$($script:AppVersion)"
$lblVer.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$lblVer.ForeColor = [System.Drawing.Color]::FromArgb(140, 145, 155)
$lblVer.AutoSize = $true
$form.Controls.Add($lblVer)

$lblSub = New-Object System.Windows.Forms.Label
$lblSub.Text = '把 APK 拖进下面的方框，自动拷到电视 U 盘并安装，装完清理 U 盘安装包，本机源文件保留'
$lblSub.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
$lblSub.Location = New-Object System.Drawing.Point(18, 52)
$lblSub.AutoSize = $true
$form.Controls.Add($lblSub)

# 电视地址
$lblIp = New-Object System.Windows.Forms.Label
$lblIp.Text = '电视 IP'
$lblIp.Location = New-Object System.Drawing.Point(16, 90)
$lblIp.AutoSize = $true
$form.Controls.Add($lblIp)

$tbIp = New-Object System.Windows.Forms.TextBox
$tbIp.Text = $script:Cfg.DeviceIp
$tbIp.Location = New-Object System.Drawing.Point(72, 87)
$tbIp.Size = New-Object System.Drawing.Size(110, 26)
$form.Controls.Add($tbIp)

$btnConn = New-Object System.Windows.Forms.Button
$btnConn.Text = '检测连接'
$btnConn.Location = New-Object System.Drawing.Point(192, 85)
$btnConn.Size = New-Object System.Drawing.Size(90, 30)
$form.Controls.Add($btnConn)

$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.Text = '待机'
$lblStatus.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
$lblStatus.Location = New-Object System.Drawing.Point(292, 91)
$lblStatus.AutoSize = $true
$form.Controls.Add($lblStatus)

# 拖拽区
$pnlDrop = New-Object System.Windows.Forms.Panel
$pnlDrop.Location = New-Object System.Drawing.Point(16, 130)
$pnlDrop.Size = New-Object System.Drawing.Size(872, 150)
$pnlDrop.BackColor = [System.Drawing.Color]::White
$pnlDrop.BorderStyle = 'FixedSingle'
$pnlDrop.AllowDrop = $true
$form.Controls.Add($pnlDrop)

$lblDrop = New-Object System.Windows.Forms.Label
$lblDrop.Text = '⬇  把 APK 文件拖到这里'
$lblDrop.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 18)
$lblDrop.ForeColor = [System.Drawing.Color]::FromArgb(150, 155, 165)
$lblDrop.Dock = 'Fill'
$lblDrop.TextAlign = 'MiddleCenter'
$pnlDrop.Controls.Add($lblDrop)

$btnPick = New-Object System.Windows.Forms.Button
$btnPick.Text = '选择 APK 文件…'
$btnPick.Location = New-Object System.Drawing.Point(16, 292)
$btnPick.Size = New-Object System.Drawing.Size(145, 32)
$form.Controls.Add($btnPick)

$btnInbox = New-Object System.Windows.Forms.Button
$btnInbox.Text = '打开「待安装」文件夹'
$btnInbox.Location = New-Object System.Drawing.Point(174, 292)
$btnInbox.Size = New-Object System.Drawing.Size(165, 32)
$form.Controls.Add($btnInbox)

$btnClean = New-Object System.Windows.Forms.Button
$btnClean.Text = '一键清理待安装'
$btnClean.Location = New-Object System.Drawing.Point(352, 292)
$btnClean.Size = New-Object System.Drawing.Size(145, 32)
$form.Controls.Add($btnClean)

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = '也可以把 APK 丢进「待安装」，会自动发现并安装'
$lblHint.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
$lblHint.Location = New-Object System.Drawing.Point(508, 299)
$lblHint.AutoSize = $true
$form.Controls.Add($lblHint)

# 日志
$rtbLog = New-Object System.Windows.Forms.RichTextBox
$rtbLog.Location = New-Object System.Drawing.Point(16, 336)
$rtbLog.Size = New-Object System.Drawing.Size(872, 249)
$rtbLog.ScrollBars = 'Vertical'
$rtbLog.BackColor = [System.Drawing.Color]::FromArgb(252, 252, 253)
$rtbLog.BorderStyle = 'FixedSingle'
$rtbLog.ReadOnly = $true
$rtbLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$rtbLog.WordWrap = $false
$form.Controls.Add($rtbLog)
$script:LogBox = $rtbLog

# ---------- 队列 ----------
$script:Queue = New-Object System.Collections.ArrayList
$script:Busy  = $false
$script:InboxSeen = @{}
$script:Done  = @{}

function Set-Status {
    param([string]$txt, [string]$color = '110,115,125')
    $lblStatus.Text = $txt
    $lblStatus.ForeColor = [System.Drawing.Color]::FromArgb([int]($color.Split(',')[0]), [int]($color.Split(',')[1]), [int]($color.Split(',')[2]))
    [System.Windows.Forms.Application]::DoEvents()
}

function Move-FailedFile {
    param([string]$file)
    if (-not (Test-Path -LiteralPath $file)) { return }
    $inbox = $script:InboxDir.TrimEnd('\')
    if (-not ($file.ToLower().StartsWith($inbox.ToLower()))) { return }   # 只处理「待安装」里的
    $failDir = Join-Path $script:InboxDir '_失败'
    if (-not (Test-Path -LiteralPath $failDir)) { New-Item -ItemType Directory -Path $failDir -Force | Out-Null }
    $dest = Join-Path $failDir ((Get-Date -Format 'MMdd-HHmm-') + (Split-Path -Leaf $file))
    try {
        Move-Item -LiteralPath $file -Destination $dest -Force
        Add-Log "已把失败包移到：$dest" 'ERR'
    } catch {}
}

function Archive-Done {
    param([string]$file)
    if (-not (Test-Path -LiteralPath $file)) { return }
    $inbox = $script:InboxDir.TrimEnd('\')
    if (-not ($file.ToLower().StartsWith($inbox.ToLower()))) { return }   # 拖拽进来的就留在原处
    $dir = Join-Path $script:InboxDir '_已安装'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $dest = Join-Path $dir ((Get-Date -Format 'MMdd-HHmm-') + (Split-Path -Leaf $file))
    try {
        Move-Item -LiteralPath $file -Destination $dest -Force
        Add-Log "安装包已归档到：$dest"
    } catch {}
}

function Pump-Queue {
    if ($script:Busy -or $script:Queue.Count -eq 0) { return }
    $script:Busy = $true
    while ($script:Queue.Count -gt 0) {
        $file = $script:Queue[0]
        [void]$script:Queue.RemoveAt(0)
        try {
            Set-Status '处理中…' '31,78,156'
            $r = Install-One $file
            if ($r.OK) { Archive-Done $file; Set-Status "完成：$($r.Pkg) $($r.Version)" '27,127,59' }
            else       { Move-FailedFile $file; Set-Status "失败：$($r.Reason)" '192,57,43' }
        } catch {
            Add-Log "失败：$($_.Exception.Message)" 'ERR'
            Move-FailedFile $file
            Set-Status '失败，请看日志' '192,57,43'
        }
        [System.Windows.Forms.Application]::DoEvents()
    }
    Set-Status '待机' '110,115,125'
    $script:Busy = $false
}

function Add-Files {
    param($paths)
    $bad = @()
    foreach ($p in @($paths)) {
        if ([IO.Path]::GetExtension("$p").ToLower() -eq '.apk' -and (Test-Path -LiteralPath "$p")) {
            [void]$script:Queue.Add("$p")
            Add-Log "已加入队列：$(Split-Path -Leaf "$p")"
        } else {
            $bad += "$p"
        }
    }
    if ($bad.Count -gt 0) {
        foreach ($b in $bad) { Add-Log "只接受 .apk 文件，已忽略：$b" 'ERR' }
        if ($script:Queue.Count -eq 0) { Set-Status '只接受 .apk 文件' '192,57,43' }
    }
    Pump-Queue
}

# 拖放
$pnlDrop.Add_DragEnter({ param($s, $e)
    if ($e.Data.GetDataPresent([System.Windows.Forms.DataFormats]::FileDrop)) { $e.Effect = 'Copy' }
})
$pnlDrop.Add_DragDrop({ param($s, $e)
    try {
        $files = $e.Data.GetData([System.Windows.Forms.DataFormats]::FileDrop)
        Add-Files $files
    } catch {
        Add-Log "拖拽处理出错：$($_.Exception.Message)" 'ERR'
    }
})

# 选择文件
$btnPick.Add_Click({
    try {
        $dlg = New-Object System.Windows.Forms.OpenFileDialog
        $dlg.Filter = 'APK 文件 (*.apk)|*.apk'
        $dlg.Multiselect = $true
        if ($dlg.ShowDialog() -eq 'OK') { Add-Files $dlg.FileNames }
    } catch {
        Add-Log "选择文件出错：$($_.Exception.Message)" 'ERR'
    }
})

$btnInbox.Add_Click({
    Set-Location -LiteralPath $script:InboxDir
    Invoke-Item $script:InboxDir
})

$btnClean.Add_Click({
    try {
        if ($script:Busy) {
            [System.Windows.Forms.MessageBox]::Show('正在安装中，等这一轮结束再清理。', '一键清理待安装', 'OK', 'Information') | Out-Null
            return
        }
        $inbox = $script:InboxDir
        $apks = @(Get-ChildItem -LiteralPath $inbox -Filter *.apk -File -ErrorAction SilentlyContinue)
        $arch = @(Get-ChildItem -LiteralPath (Join-Path $inbox '_已安装') -File -ErrorAction SilentlyContinue)
        $fail = @(Get-ChildItem -LiteralPath (Join-Path $inbox '_失败') -File -ErrorAction SilentlyContinue)
        $total = $apks.Count + $arch.Count + $fail.Count
        if ($total -eq 0) {
            Add-Log '「待安装」已经是干净的，没有可清理的文件'
            Set-Status '无需清理' '110,115,125'
            return
        }
        $msg = "将删除：`r`n· 待安装里的安装包：$($apks.Count) 个`r`n· 已安装归档：$($arch.Count) 个`r`n· 失败记录：$($fail.Count) 个`r`n`r`n删除后无法恢复，确定清理吗？"
        $r = [System.Windows.Forms.MessageBox]::Show($msg, '一键清理待安装', 'YesNo', 'Question')
        if ($r -ne 'Yes') { return }
        foreach ($f in $apks) { try { Remove-Item -LiteralPath $f.FullName -Force } catch {} }
        foreach ($f in $arch) { try { Remove-Item -LiteralPath $f.FullName -Force } catch {} }
        foreach ($f in $fail) { try { Remove-Item -LiteralPath $f.FullName -Force } catch {} }
        $script:Done = @{}
        $script:InboxSeen = @{}
        Add-Log "已清理「待安装」：安装包 $($apks.Count) 个、已安装归档 $($arch.Count) 个、失败记录 $($fail.Count) 个" 'OK'
        Set-Status '已清理' '27,127,59'
    } catch {
        Add-Log "清理出错：$($_.Exception.Message)" 'ERR'
    }
})

$btnConn.Add_Click({
    $script:Cfg.DeviceIp = $tbIp.Text.Trim()
    $script:Dev = "$($script:Cfg.DeviceIp):5555"
    Set-Status '连接中…' '31,78,156'
    if (Connect-Device) { Save-Config; Set-Status '已连接' '27,127,59' } else { Set-Status '连接失败' '192,57,43' }
})

# 监听「待安装」文件夹
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 2500
$timer.Add_Tick({
    if ($script:Busy) { return }
    try {
    $ipNow = $tbIp.Text.Trim()
    if ($ipNow -and $ipNow -ne $script:Cfg.DeviceIp) {
        $script:Cfg.DeviceIp = $ipNow
        $script:Dev = "$ipNow`:5555"
    }
    $files = Get-ChildItem -LiteralPath $script:InboxDir -Filter *.apk -File -ErrorAction SilentlyContinue
    foreach ($f in $files) {
        $key = $f.FullName
        if ($script:Done.ContainsKey($key)) { continue }
        $lastSize = $script:InboxSeen[$key]
        if ($lastSize -eq $f.Length) {
            [void]$script:Queue.Add($f.FullName)
            $script:Done[$key] = $true
            $script:InboxSeen.Remove($key)
        } else {
            $script:InboxSeen[$key] = $f.Length   # 等大小稳定再处理
        }
    }
    if ($script:Queue.Count -gt 0) { Pump-Queue }
    } catch {
        Add-Log "监视线程出错：$($_.Exception.Message)" 'ERR'
    }
})
$timer.Start()

# 窗口出现后提示
$form.Add_Shown({
    $lblVer.Location = New-Object System.Drawing.Point(($lblTitle.Right + 10), 26)
    Add-Log "TCL 85Q10G APK安装助手 v$($script:AppVersion) 已就绪"
    Add-Log "电视地址 $($script:Cfg.DeviceIp)，adb：$($script:Adb)"
    Add-Log "把 APK 拖进来，或丢进「$($script:InboxDir)」"
    Set-Status '待机' '110,115,125'
})

[void]$form.ShowDialog()


