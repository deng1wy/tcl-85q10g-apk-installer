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

$script:AppVersion = '1.0.0'   # 每次修复/更新递增，界面和日志都会显示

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
# 程序自己的数据（配置/待安装/日志/清单/历史/版本缓存）统一收在 data 子目录，
# 这样便携版解压后目录里只有一个 exe + 一个 data，不会散落一堆文件
$script:DataDir    = Join-Path $script:Root 'data'
$script:ConfigPath = Join-Path $script:DataDir 'config.json'
$script:InboxDir   = Join-Path $script:DataDir '待安装'
$script:LogDir     = Join-Path $script:DataDir '日志'
$script:LogFile    = Join-Path $script:LogDir ('install-{0:yyyyMMdd}.log' -f (Get-Date))

if (-not (Test-Path -LiteralPath $script:DataDir))  { New-Item -ItemType Directory -Path $script:DataDir  -Force | Out-Null }
if (-not (Test-Path -LiteralPath $script:InboxDir)) { New-Item -ItemType Directory -Path $script:InboxDir -Force | Out-Null }
if (-not (Test-Path -LiteralPath $script:LogDir))   { New-Item -ItemType Directory -Path $script:LogDir   -Force | Out-Null }

# ---------- 配置 ----------
$script:Cfg = [ordered]@{
    DeviceIp  = '192.168.3.39'
    AdbPath   = 'C:\platform-tools\adb.exe'
    UsbApkDir = '/storage/0000-0000/APK'
    GuardPkg  = 'com.tcl.guard'
    UpdateRepo         = 'chadyi/StudyOnTV'   # GitHub 仓库 owner/repo，留空则不检查
    UpdateAssetKeyword = 'Android-TV-v'       # APK 资产名精确匹配（标准 TV 版，避开 EU-LocalOnly / Mobile / Parent）
    UpdatePkg          = 'com.studyontv.tv'   # 电视上要检查/更新的包名
}
if (Test-Path -LiteralPath $script:ConfigPath) {
    try {
        $loaded = Get-Content -LiteralPath $script:ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
        # 先把键复制成数组再遍历：边遍历 Keys 边写字典会抛「Collection was modified」
        $keys = @($script:Cfg.Keys)
        foreach ($k in $keys) { if ($null -ne $loaded.$k -and "$($loaded.$k)" -ne '') { $script:Cfg[$k] = $loaded.$k } }
    } catch {
        Write-Host "读取 config.json 失败：$($_.Exception.Message)"
    }
}
$script:Adb  = $script:Cfg.AdbPath
if (-not (Test-Path -LiteralPath $script:Adb)) {
    $cand = @(
        (Join-Path $script:Root 'adb.exe'),
        (Join-Path $script:Root 'adb\adb.exe'),                 # 安装包模式：adb 装在子目录
        (Join-Path $PSScriptRoot 'adb.exe'),
        (Join-Path $PSScriptRoot 'adb\adb.exe'),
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
$script:LogWriter = $null
$script:LogCount = 0
$script:GhDirectDown = $false      # 直连 api.github.com 不通时置位，后续应用不再等
$script:GhProxyDown = $false       # 系统代理也走不通时置位
$script:ReleaseCache = @{}         # owner/repo -> @{ At=时间; Data=release }，10 分钟内复用

# scrcpy 电视画面：优先程序目录下的 scrcpy 文件夹，其次打包解压的临时目录
# 注意：ps2exe 打包后 $PSScriptRoot 可能是空串，Join-Path 会直接抛错，先判空
$script:ScrcpyExe = ''
$scCand = New-Object System.Collections.ArrayList
if ($script:Root)    { [void]$scCand.Add((Join-Path $script:Root 'scrcpy\scrcpy.exe')) }
if ($PSScriptRoot)   { [void]$scCand.Add((Join-Path $PSScriptRoot 'scrcpy\scrcpy.exe')) }
if ($env:TEMP)       { [void]$scCand.Add((Join-Path $env:TEMP 'TCL85Q10G装机助手\scrcpy\scrcpy.exe')) }
foreach ($c in $scCand) {
    if ($c -and (Test-Path -LiteralPath $c)) { $script:ScrcpyExe = $c; break }
}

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
    try {
        # 日志文件常开句柄、每 10 条刷一次盘：原来每条 Add-Content 都要开/关文件，安装一轮上百条很亏
        if (-not $script:LogWriter) {
            $script:LogWriter = New-Object System.IO.StreamWriter($script:LogFile, $true, (New-Object System.Text.UTF8Encoding($false)))
            $script:LogWriter.AutoFlush = $false
            $script:LogCount = 0
        }
        $script:LogWriter.WriteLine($line)
        $script:LogCount++
        if (($script:LogCount % 10) -eq 0) { $script:LogWriter.Flush() }
    } catch {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch {}
    }
}

function Stop-WithError {
    param([string]$Msg)
    Add-Log $Msg 'ERR'
    throw $Msg
}

function Wait-Ui {
    # 等待但保持窗口可拖动：消息泵每 40ms 跑一次。
    # 安装流程里有不少 1~3 秒的界面等待，直接 Start-Sleep 会把 UI 线程锁死，窗口拖不动。
    param([int]$Ms)
    if ($Ms -le 0) { return }
    $swWaitUi = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        [System.Windows.Forms.Application]::DoEvents()
        $left = $Ms - $swWaitUi.ElapsedMilliseconds
        if ($left -le 0) { break }
        Start-Sleep -Milliseconds ([Math]::Min(40, $left))
    }
    [System.Windows.Forms.Application]::DoEvents()
}

# ---------- adb ----------
function Save-Config {
    try {
        $j = "{`r`n" +
             "    `"DeviceIp`": `"$($script:Cfg.DeviceIp)`",`r`n" +
             "    `"AdbPath`": `"$($script:Cfg.AdbPath -replace '\\', '\\')`",`r`n" +
             "    `"UsbApkDir`": `"$($script:Cfg.UsbApkDir)`",`r`n" +
             "    `"GuardPkg`": `"$($script:Cfg.GuardPkg)`",`r`n" +
             "    `"UpdateRepo`": `"$($script:Cfg.UpdateRepo)`",`r`n" +
             "    `"UpdateAssetKeyword`": `"$($script:Cfg.UpdateAssetKeyword)`",`r`n" +
             "    `"UpdatePkg`": `"$($script:Cfg.UpdatePkg)`"`r`n" +
             "}`r`n"
        [System.IO.File]::WriteAllText($script:ConfigPath, $j, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

function Get-FileMd5 {
    param([string]$Path)
    $md5 = [System.Security.Cryptography.MD5]::Create()
    # 只读算 MD5，就别申请写权限、也别要求独占：别的进程（adb、杀毒）正读着这个包时，
    # 申请 ReadWrite 会被系统拒绝，报「另一个进程正在使用此文件」
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try { $bytes = $md5.ComputeHash($fs) } finally { $fs.Dispose(); $md5.Dispose() }
    return ((([BitConverter]::ToString($bytes)) -replace '-', '').ToLower())
}

function Quote-ProcArg {
    # 按 Windows 命令行规则给单个参数加引号，供 ProcessStartInfo.Arguments 使用
    param([string]$S)
    if ($null -eq $S) { return '""' }
    if ($S.Length -gt 0 -and $S -notmatch '[\s"]') { return $S }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    for ($i = 0; $i -lt $S.Length; $i++) {
        $c = $S[$i]
        if ($c -eq '\') { $bs++; continue }
        if ($c -eq '"') {
            [void]$sb.Append(('\' * ($bs * 2 + 1)))
            [void]$sb.Append('"')
            $bs = 0
            continue
        }
        if ($bs -gt 0) { [void]$sb.Append(('\' * $bs)); $bs = 0 }
        [void]$sb.Append($c)
    }
    if ($bs -gt 0) { [void]$sb.Append(('\' * ($bs * 2))) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-Adb {
    # 用 Process + CreateNoWindow 调 adb。
    # 原来直接 & adb：本程序是无控制台的 exe，系统会为每次调用新建一个控制台，
    # 一次「检查更新」要调上百次 adb，黑窗就反复闪；这里彻底禁止创建窗口。
    # stdout/stderr 用异步读取，避免 push 大包时把管道写满导致卡死。
    param([string[]]$Arguments, [int]$TimeoutSec = 180)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Adb
    $parts = @()
    foreach ($a in $Arguments) { $parts += (Quote-ProcArg "$a") }
    $psi.Arguments = ($parts -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
    try { $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch { }
    $p = [System.Diagnostics.Process]::Start($psi)
    $oTask = $p.StandardOutput.ReadToEndAsync()
    $eTask = $p.StandardError.ReadToEndAsync()
    # 等待期间跑消息泵：一次 adb 调用 0.2~3 秒，死等会让窗口拖不动、日志也不刷新
    $swWaitAdb = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $p.HasExited) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 15
        if ($swWaitAdb.Elapsed.TotalSeconds -gt $TimeoutSec) { break }   # 保险：异常挂死时别无限等
    }
    if (-not $p.WaitForExit(5000)) {
        # 超时保险触发过：进程还赖着就直接收掉，避免 WaitForExit 把 UI 线程锁死
        try { $p.Kill() } catch { }
        try { $p.WaitForExit(2000) | Out-Null } catch { }
    }
    # 大输出（如 dumpsys package）在进程退出后流可能还没读完，轮询等一会，别在 UI 线程上死等
    $swT = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not $oTask.IsCompleted -or -not $eTask.IsCompleted) -and $swT.ElapsedMilliseconds -lt 3000) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 10
    }
    $so = ''; $se = ''
    try { if ($oTask.IsCompleted) { $so = $oTask.Result } } catch { }
    try { if ($eTask.IsCompleted) { $se = $eTask.Result } } catch { }
    return ("" + $so + "`n" + $se)
}

function Assert-Adb {
    if (-not (Test-Path -LiteralPath $script:Adb)) { Stop-WithError "找不到 adb：$($script:Adb)，请在 config.json 里改 AdbPath" }
}

function Connect-Device {
    Assert-Adb
    Add-Log "连接电视 $($script:Cfg.DeviceIp) ..." 'STEP'
    Invoke-Adb @('connect', $script:Dev) | Out-Null
    for ($i = 1; $i -le 5; $i++) {
        Wait-Ui 1000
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
    Wait-Ui $Delay
}

function PressMany {
    param([int[]]$Keys, [int]$Delay = 0)
    # 一次 adb 调用发送多个按键：每次单发都要启动 adb 进程（约 170ms），网格归位要按十几次，很亏
    if (-not $Keys -or $Keys.Count -eq 0) { return }
    if ($Keys.Count -eq 1) { Press $Keys[0] -Delay $Delay; return }
    $seq = ($Keys | ForEach-Object { "$_" }) -join ' '
    Invoke-Adb @('-s', $script:Dev, 'shell', "input keyevent $seq") | Out-Null
    if ($Delay -gt 0) { Wait-Ui $Delay }
    [System.Windows.Forms.Application]::DoEvents()
}

function PressRepeat {
    param([int]$Key, [int]$Count, [int]$Delay = 130)
    if ($Count -le 0) { return }
    $keys = New-Object 'System.Collections.Generic.List[int]'
    for ($i = 0; $i -lt $Count; $i++) { $keys.Add($Key) }
    PressMany -Keys $keys.ToArray() -Delay $Delay
}

function Get-Nodes {
    param([int]$Retry = 5)
    $raw = ''
    for ($i = 0; $i -lt $Retry; $i++) {
        # 单次 dump 给 20 秒：uiautomator 在电视上偶尔会挂死，等 3 分钟会把整轮安装卡住
        $dumpOut = Invoke-Adb -Arguments @('-s', $script:Dev, 'shell', 'uiautomator dump /sdcard/_d.xml') -TimeoutSec 20
        if ($dumpOut -match 'dumped to') {
            # exec-out 直接取内容：省掉一次 adb pull 进程启动（约 170ms），安装一轮要 dump 20 多次
            $raw = Invoke-Adb -Arguments @('-s', $script:Dev, 'exec-out', 'cat', '/sdcard/_d.xml') -TimeoutSec 20
            if ($raw -match '<node') { break }
        } else {
            # dump 失败常见原因是上一个 uiautomator 进程还占着，先收掉再重试
            try { Invoke-Adb -Arguments @('-s', $script:Dev, 'shell', 'pkill -f uiautomator') -TimeoutSec 8 | Out-Null } catch { }
        }
        Wait-Ui 1200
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
        if ($x2 -lt $x1) { $swp = $x1; $x1 = $x2; $x2 = $swp }
        if ($y2 -lt $y1) { $swp = $y1; $y1 = $y2; $y2 = $swp }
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
    param($Target, $Nodes)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    # 复用调用方已 dump 的界面结构，省一次 uiautomator dump（约 2.7 秒）
    $n = if ($Nodes) { $Nodes } else { Get-Nodes }
    $cells = $n | Where-Object { $_.Text -and $_.W -gt 100 -and $_.Y1 -gt 150 }
    $xset = @(); foreach ($c in $cells) { if (-not ($xset | Where-Object { [math]::Abs($_ - $c.X1) -lt 30 })) { $xset += $c.X1 } }
    $yset = @(); foreach ($c in $cells) { if (-not ($yset | Where-Object { [math]::Abs($_ - $c.Y1) -lt 60 })) { $yset += $c.Y1 } }
    $xset = @($xset | Sort-Object); $yset = @($yset | Sort-Object)
    $col = 0; for ($i = 0; $i -lt $xset.Count; $i++) { if ([math]::Abs($xset[$i] - $Target.X1) -lt 150) { $col = $i; break } }
    $row = 0; for ($i = 0; $i -lt $yset.Count; $i++) { if ([math]::Abs($yset[$i] - $Target.Y1) -lt 150) { $row = $i; break } }
    Add-Log "  网格定位：第 $($row+1) 行第 $($col+1) 列"

    # 关键：所有按键合成一次 adb 调用。每次单发 adb 有约 740ms 固定开销，按十几次若分开发就是好几秒，
    # 真正按键本身只有每键约 30ms。
    $keys = New-Object 'System.Collections.Generic.List[int]'

    # 优先用当前焦点直接算差值，不走盲归位（省掉十几下归位键）
    $f = Get-Focused $n
    $fcol = -1; $frow = -1
    if ($f) {
        for ($i = 0; $i -lt $xset.Count; $i++) { if ([math]::Abs($xset[$i] - $f.X1) -lt 150) { $fcol = $i; break } }
        for ($i = 0; $i -lt $yset.Count; $i++) { if ([math]::Abs($yset[$i] - $f.Y1) -lt 150) { $frow = $i; break } }
    }
    if ($fcol -ge 0 -and $frow -ge 0) {
        $dc = $col - $fcol; $dr = $row - $frow
        $kc = if ($dc -gt 0) { 22 } else { 21 }
        for ($i = 0; $i -lt [math]::Abs($dc); $i++) { $keys.Add($kc) }
        $kr = if ($dr -gt 0) { 20 } else { 19 }
        for ($i = 0; $i -lt [math]::Abs($dr); $i++) { $keys.Add($kr) }
        Add-Log "  按当前焦点直接位移：列 $dc、行 $dr"
    } else {
        # 没有可用焦点才盲归位：行列数多按一格保底，归位和位移一次发完
        $upCount   = [math]::Min([math]::Max($yset.Count, 1) + 1, 6)
        $leftCount = [math]::Min([math]::Max($xset.Count, 1) + 1, 9)
        for ($i = 0; $i -lt $upCount; $i++)   { $keys.Add(19) }
        for ($i = 0; $i -lt $leftCount; $i++) { $keys.Add(21) }
        for ($i = 0; $i -lt $col; $i++)       { $keys.Add(22) }
        for ($i = 0; $i -lt $row; $i++)       { $keys.Add(20) }
        Add-Log "  无焦点，盲归位后位移（共 $($keys.Count) 下）"
    }

    PressMany -Keys $keys.ToArray() -Delay 250
    $sw.Stop()
    Add-Log "  网格移动耗时 $([math]::Round($sw.Elapsed.TotalSeconds,1)) 秒"
    Press 66 -Delay 1500
}

# 用遥控焦点导航到指定文本并确认进入
function NavTo {
    param([string]$Text, [int]$After = 800, [switch]$Contains, [switch]$Grid, $Nodes)
    $target = $null
    $pre = $Nodes      # 调用方已经 dump 过的结构，直接用，省一次约 2.5 秒的界面读取
    for ($i = 0; $i -lt 10; $i++) {
        if ($pre) { $nodes = $pre; $pre = $null } else { $nodes = Get-Nodes }
        if ($Contains) { $t = $nodes | Where-Object { $_.Text -like "*$Text*" } | Select-Object -First 1 }
        else            { $t = $nodes | Where-Object { $_.Text -eq   $Text  } | Select-Object -First 1 }
        if (-not $t) {
            $cur = ($nodes | Where-Object { $_.Text } | ForEach-Object { $_.Text }) -join ' | '
            if ($i -lt 4) { Add-Log "  暂未看到「$Text」，当前界面：$cur"; Wait-Ui 900; continue }
            Stop-WithError "界面上找不到「$Text」（界面：$cur）"
        }
        $target = $t
        if ($Grid) {
            NavGrid $t $nodes
            Wait-Ui $After
            return
        }
        $f = Get-Focused $nodes
        if (-not $f) {
            Add-Log "  当前没有焦点，按方向键激活 ..."
            Press 20 -Delay 400
            Press 22 -Delay 400
            continue
        }

        if (Test-Overlap $f $t) {
            Add-Log "  已选中「$Text」，确认进入" 
            Press 66 -Delay 250
            Wait-Ui $After
            [System.Windows.Forms.Application]::DoEvents()
            return
        }
        $dx = $t.CX - $f.CX; $dy = $t.CY - $f.CY
        if ([math]::Abs($dx) -ge [math]::Abs($dy)) { if ($dx -gt 0) { Press 22 -Delay 220 } else { Press 21 -Delay 220 } }
        else                                       { if ($dy -gt 0) { Press 20 -Delay 220 } else { Press 19 -Delay 220 } }
    }
    if ($target) {
        Add-Log "  直接位移没走通，改用网格定位 ..."
        NavGrid $target $nodes
        Wait-Ui $After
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

function Get-AccBackupPath {
    # 无障碍原值的落盘备份：程序中途崩了，下次启动也能把电视恢复回去
    return (Join-Path $env:TEMP 'tcl_apk_installer_acc_backup.txt')
}

function Save-AccBackup {
    param([string]$Value)
    $script:AccBackup = $Value
    try { [System.IO.File]::WriteAllText((Get-AccBackupPath), $Value, [System.Text.UTF8Encoding]::new($false)) } catch {}
}

function Suspend-AccessibilityForPackage {
    param([string]$Pkg)
    # 安装前先用：把该包的无障碍服务从启用列表里摘掉，并把原值记下来。
    # 原因：无障碍绑定会让被 force-stop 的包立刻重绑拉起，它的家长锁界面（GateActivity）又抢回前台，
    #       电视卫士就被顶掉，安装根本走不下去。
    $key = 'enabled_accessibility_services'
    $cur = (Invoke-Adb @('-s', $script:Dev, 'shell', "settings get secure $key")).Trim()
    if ($cur -eq 'null') { $cur = '' }
    if ($cur -notmatch [regex]::Escape($Pkg)) { return $false }
    Save-AccBackup $cur
    $keep = $cur -split ':' | Where-Object { $_ -and ($_ -notmatch [regex]::Escape($Pkg)) }
    $new = ($keep -join ':')
    Invoke-Adb @('-s', $script:Dev, 'shell', "settings put secure $key '$new'") | Out-Null
    Wait-Ui 2000
    Add-Log "已临时摘除「$Pkg」的无障碍绑定（避免安装时被重绑抢回前台）"
    return $true
}

function Suspend-ThirdPartyAccessibility {
    # 无条件把无障碍列表里所有第三方（非 TCL / 非系统）的服务摘掉并备份，返回涉及的包名。
    # 不按"当前前台包"判断——按 HOME 后前台立刻变桌面，判断会落空，家长锁类应用随后又抢回前台。
    $sysPattern = '^(com\.tcl\.|com\.android\.|com\.google\.|com\.hisense\.)'
    $key = 'enabled_accessibility_services'
    $cur = (Invoke-Adb @('-s', $script:Dev, 'shell', "settings get secure $key")).Trim()
    if ($cur -eq 'null' -or -not $cur) { return @() }
    $items = @($cur -split ':' | Where-Object { $_ })
    $third = @($items | Where-Object { $_ -notmatch $sysPattern })
    if ($third.Count -eq 0) { return @() }
    # 保留厂商/系统自带的服务，只摘第三方
    $keep = @($items | Where-Object { $_ -match $sysPattern })
    if ($keep.Count -eq 0) {
        # 一个都不剩说明规则异常，宁可不动
        Add-Log "无障碍列表异常（未识别出系统项），跳过临时摘除" 'ERR'
        return @()
    }
    Save-AccBackup $cur
    $new = ($keep -join ':')
    Invoke-Adb @('-s', $script:Dev, 'shell', "settings put secure $key '$new'") | Out-Null
    Wait-Ui 2000
    # 写完校验一次，确认系统项没被误删
    $chk = (Invoke-Adb @('-s', $script:Dev, 'shell', "settings get secure $key")).Trim()
    foreach ($k in $keep) {
        if ($chk -notlike "*$k*") {
            Add-Log "无障碍设置写入异常，回滚" 'ERR'
            Invoke-Adb @('-s', $script:Dev, 'shell', "settings put secure $key '$cur'") | Out-Null
            $script:AccBackup = ''
            try { Remove-Item -LiteralPath (Get-AccBackupPath) -Force -ErrorAction SilentlyContinue } catch {}
            return @()
        }
    }
    $pkgs = @($third | ForEach-Object { ($_ -split '/')[0] } | Select-Object -Unique)
    Add-Log "已临时摘除第三方无障碍绑定：$($pkgs -join '、')"
    return $pkgs
}

function Restore-Accessibility {
    # 安装结束后恢复无障碍原值，让被停掉的应用重新被系统拉起（后台服务恢复）
    $key = 'enabled_accessibility_services'
    $val = $script:AccBackup
    if (-not $val -and (Test-Path -LiteralPath (Get-AccBackupPath))) {
        try { $val = ([System.IO.File]::ReadAllText((Get-AccBackupPath), [System.Text.Encoding]::UTF8)).Trim() } catch {}
    }
    if (-not $val) { return $false }
    Invoke-Adb @('-s', $script:Dev, 'shell', "settings put secure $key '$val'") | Out-Null
    Wait-Ui 6000
    Add-Log "已恢复无障碍设置"
    $script:AccBackup = ''
    try { Remove-Item -LiteralPath (Get-AccBackupPath) -Force -ErrorAction SilentlyContinue } catch {}
    return $true
}

function Restore-PendingAccBackup {
    # 上次程序中途退出留下的备份：连上电视后先补一次恢复，别把电视晾在残废状态
    $p = Get-AccBackupPath
    if (-not (Test-Path -LiteralPath $p)) { return $false }
    $val = ''
    try { $val = ([System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8)).Trim() } catch {}
    if (-not $val) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue; return $false }
    Add-Log "发现上次未恢复的无障碍备份，先补恢复 ..." 'STEP'
    $script:AccBackup = $val
    return (Restore-Accessibility)
}

function Restart-KilledApp {
    param([string]$Pkg)
    # 工具在安装过程中停掉过的应用，装完负责把它拉回来（后台服务不能就这么中断）
    Add-Log "重新拉起被停掉的「$Pkg」..." 'STEP'
    # 1) 有桌面入口的应用：直接 monkey 启动
    $r1 = Invoke-Adb @('-s', $script:Dev, 'shell', "monkey -p $Pkg -c android.intent.category.LAUNCHER 1")
    Wait-Ui 1500
    if ($r1 -match 'No activities found') {
        Invoke-Adb @('-s', $script:Dev, 'shell', "monkey -p $Pkg -c android.intent.category.LEANBACK_LAUNCHER 1") | Out-Null
        Wait-Ui 1500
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
    Wait-Ui 6000
    $ps2 = (Invoke-Adb @('-s', $script:Dev, 'shell', "ps -A | grep $Pkg")).Trim()
    if ($ps2) { Add-Log "「$Pkg」已通过无障碍绑定拉起" 'OK'; return $true }
    Add-Log "「$Pkg」仍未能自动拉起，请在电视上手动打开一次" 'ERR'
    return $false
}

# ---------- 主流程 ----------
# ---------- 安装历史记录 ----------
function Get-HistoryPath {
    # 跟 exe 放同一目录，方便直接查看、备份、拷走
    return (Join-Path $script:DataDir 'install-history.csv')
}

function Add-InstallHistory {
    param($ApkName, $Pkg, $Version, [bool]$OK, $Note, $Seconds)
    try {
        $p = Get-HistoryPath
        if (-not (Test-Path -LiteralPath $p)) {
            [System.IO.File]::WriteAllText($p, "时间,APK 文件,包名,版本,结果,耗时(秒),备注`r`n", [System.Text.UTF8Encoding]::new($true))
        }
        $fields = @(
            (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),
            "$ApkName",
            "$Pkg",
            "$Version",
            $(if ($OK) { '成功' } else { '失败' }),
            $(if ($Seconds) { "$Seconds" } else { '' }),
            "$Note"
        )
        $line = ($fields | ForEach-Object { '"' + (($_ -replace '"', '""')) + '"' }) -join ','
        [System.IO.File]::AppendAllText($p, $line + "`r`n", [System.Text.UTF8Encoding]::new($true))
    } catch { }
}

function Read-HistoryRows {
    $p = Get-HistoryPath
    if (-not (Test-Path -LiteralPath $p)) { return @() }
    $lines = [System.IO.File]::ReadAllLines($p, [System.Text.Encoding]::UTF8)
    $rows = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]
        if (-not $l) { continue }
        $cells = New-Object 'System.Collections.Generic.List[string]'
        $sb = New-Object System.Text.StringBuilder
        $inQ = $false
        for ($j = 0; $j -lt $l.Length; $j++) {
            $ch = $l[$j]
            if ($inQ) {
                if ($ch -eq '"') {
                    if ($j + 1 -lt $l.Length -and $l[$j + 1] -eq '"') { [void]$sb.Append('"'); $j++ }
                    else { $inQ = $false }
                } else { [void]$sb.Append($ch) }
            } else {
                if ($ch -eq '"') { $inQ = $true }
                elseif ($ch -eq ',') { $cells.Add($sb.ToString()); [void]$sb.Clear() }
                else { [void]$sb.Append($ch) }
            }
        }
        $cells.Add($sb.ToString())
        $rows.Add($cells.ToArray())
    }
    # 必须禁止枚举，否则 List 里的每个字段数组会被管道展开成一串散字符串
    Write-Output -NoEnumerate $rows
}

function Invoke-InstallJob {
    # 统一入口：跑完一轮安装就把结果落一条历史记录（成功失败都记）
    param([string]$LocalPath)
    $apkName = Split-Path -Leaf $LocalPath
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $r = $null
    try { $r = Install-One $LocalPath }
    catch {
        $r = @{ OK = $false; Reason = $_.Exception.Message }
        Add-Log "失败：$($_.Exception.Message)" 'ERR'
    }
    if (-not $r) { $r = @{ OK = $false; Reason = '未知错误' } }
    $sw.Stop()
    Add-InstallHistory -ApkName $apkName -Pkg $r.Pkg -Version $r.Version -OK ([bool]$r.OK) -Note $r.Reason -Seconds ([math]::Round($sw.Elapsed.TotalSeconds, 1))
    return $r
}

# ---------- 在线更新检查（GitHub Releases） ----------
function Get-AppsPath { return (Join-Path $script:DataDir 'apps.json') }

function Load-UpdateApps {
    # 读 apps.json：[{Pkg, Repo, Keyword}, ...]；老配置里的单应用会迁移过来
    $script:Apps = New-Object 'System.Collections.Generic.List[object]'
    $p = Get-AppsPath
    if (Test-Path -LiteralPath $p) {
        try {
            $arr = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($a in @($arr)) {
                if (-not $a) { continue }
                if ("$($a.Pkg)".Trim()) {
                    $script:Apps.Add([pscustomobject]@{
                        Pkg     = "$($a.Pkg)".Trim()
                        Name    = "$($a.Name)".Trim()
                        Repo    = "$($a.Repo)".Trim()
                        Keyword = "$($a.Keyword)".Trim()
                    })
                }
            }
        } catch { }
    }
    if ($script:Apps.Count -eq 0 -and "$($script:Cfg.UpdateRepo)".Trim() -and "$($script:Cfg.UpdatePkg)".Trim()) {
        $script:Apps.Add([pscustomobject]@{
            Pkg     = "$($script:Cfg.UpdatePkg)".Trim()
            Name    = ''
            Repo    = "$($script:Cfg.UpdateRepo)".Trim()
            Keyword = "$($script:Cfg.UpdateAssetKeyword)".Trim()
        })
        Save-UpdateApps
    }
}

function Save-UpdateApps {
    try {
        $items = New-Object 'System.Collections.Generic.List[object]'
        foreach ($a in $script:Apps) {
            $items.Add([ordered]@{ Pkg = "$($a.Pkg)"; Name = "$($a.Name)"; Repo = "$($a.Repo)"; Keyword = "$($a.Keyword)" })
        }
        if ($items.Count -eq 0) {
            $json = '[]'
        } else {
            $json = ConvertTo-Json -InputObject $items -Depth 4
            if ($items.Count -eq 1 -and "$json".TrimStart().StartsWith('{')) { $json = '[' + $json + ']' }
        }
        [System.IO.File]::WriteAllText((Get-AppsPath), $json, [System.Text.UTF8Encoding]::new($false))
    } catch { Add-Log "保存 apps.json 失败：$($_.Exception.Message)" 'ERR' }
}

function Sync-AppsWithTv {
    # 把配置里「电视上已经卸载」的条目清掉并落盘。
    # 之前只删表格行不写文件，所以每次打开窗口/检查更新时这些残留都会重新冒出来。
    param($TvMap)
    if (-not $script:Apps -or $script:Apps.Count -eq 0) { return 0 }
    if (-not $TvMap -or $TvMap.Count -eq 0) { return 0 }   # 电视没连上时一律不乱删
    $dead = New-Object 'System.Collections.Generic.List[object]'
    foreach ($a in $script:Apps) {
        $p = "$($a.Pkg)".Trim()
        if ($p -and -not $TvMap.Contains($p)) { $dead.Add($a) }
    }
    if ($dead.Count -eq 0) { return 0 }
    foreach ($d in $dead) { [void]$script:Apps.Remove($d) }
    Save-UpdateApps
    return $dead.Count
}

function Get-ApkManifestInfo {
    # 直接读 APK 里的 AndroidManifest.xml（二进制 AXML），拿 package / versionName / versionCode。
    # 原来的 Get-ApkPackageName 只取包名；直链更新源拿不到远端标注的版本号，
    # 只能把包下来读包里的真实版本，所以统一扩展成一次解析全拿到。
    param([string]$ApkPath)
    $info = [pscustomobject]@{ Package = ''; VersionName = ''; VersionCode = [long]0 }
    if (-not $ApkPath) { return $info }
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ApkPath)
    } catch { return $info }
    try {
        $entry = $zip.Entries | Where-Object { $_.FullName -eq 'AndroidManifest.xml' } | Select-Object -First 1
        if (-not $entry) { return $info }
        $ms = New-Object System.IO.MemoryStream
        $s = $entry.Open(); $s.CopyTo($ms); $s.Dispose()
        $b = $ms.ToArray(); $ms.Dispose()
    } finally { $zip.Dispose() }
    if ($b.Length -lt 8) { return $info }
    $strings = New-Object 'System.Collections.Generic.List[string]'
    $off = 8
    while ($off -lt $b.Length - 4) {
        $type = [BitConverter]::ToUInt16($b, $off)
        $sz   = [BitConverter]::ToInt32($b, $off + 4)
        if ($sz -le 0 -or $off + $sz -gt $b.Length) { break }
        if ($type -eq 0x0001) {
            $cnt = [BitConverter]::ToInt32($b, $off + 8)
            $flags = [BitConverter]::ToInt32($b, $off + 16)
            $strStart = [BitConverter]::ToInt32($b, $off + 20)
            $utf8 = ($flags -band 0x100) -ne 0
            for ($i = 0; $i -lt $cnt; $i++) {
                $p = $off + $strStart + [BitConverter]::ToInt32($b, $off + 28 + $i * 4)
                if ($utf8) {
                    $p1 = $p
                    if ($b[$p1] -band 0x80) { $p1 += 2 } else { $p1 += 1 }
                    $len = $b[$p1]
                    if ($len -band 0x80) { $len = (($len -band 0x7F) -shl 8) -bor $b[$p1 + 1]; $p1 += 2 } else { $p1 += 1 }
                    $strings.Add([System.Text.Encoding]::UTF8.GetString($b, $p1, $len))
                } else {
                    $len = [BitConverter]::ToUInt16($b, $p)
                    $p1 = $p + 2
                    if ($len -band 0x8000) { $len = (($len -band 0x7FFF) -shl 16) -bor [BitConverter]::ToUInt16($b, $p + 2); $p1 = $p + 4 }
                    $strings.Add([System.Text.Encoding]::Unicode.GetString($b, $p1, $len * 2))
                }
            }
        }
        elseif ($type -eq 0x0102) {
            $nameIdx = [BitConverter]::ToInt32($b, $off + 20)
            $elemName = if ($nameIdx -ge 0 -and $nameIdx -lt $strings.Count) { $strings[$nameIdx] } else { '' }
            if ($elemName -eq 'manifest') {
                $attrStart = [BitConverter]::ToUInt16($b, $off + 24)
                $attrSize  = [BitConverter]::ToUInt16($b, $off + 26)
                $attrCount = [BitConverter]::ToUInt16($b, $off + 28)
                if ($attrSize -lt 20) { $attrSize = 20 }
                for ($a = 0; $a -lt $attrCount; $a++) {
                    $ap = $off + 16 + $attrStart + $a * $attrSize
                    if ($ap + 20 -gt $b.Length) { break }
                    $anIdx = [BitConverter]::ToInt32($b, $ap + 4)
                    if ($anIdx -lt 0 -or $anIdx -ge $strings.Count) { continue }
                    $an = $strings[$anIdx]
                    if (-not $an) { continue }
                    $rawIdx = [BitConverter]::ToInt32($b, $ap + 8)
                    $dtype  = [int]$b[$ap + 15]
                    $data   = [BitConverter]::ToInt32($b, $ap + 16)
                    $rawVal = ''
                    if ($rawIdx -ge 0 -and $rawIdx -lt $strings.Count) { $rawVal = $strings[$rawIdx] }
                    switch ($an) {
                        'package' {
                            if ($rawVal) { $info.Package = $rawVal }
                            elseif ($data -ge 0 -and $data -lt $strings.Count) { $info.Package = $strings[$data] }
                        }
                        'versionName' {
                            if ($rawVal) { $info.VersionName = $rawVal }
                            elseif ($data -ge 0 -and $data -lt $strings.Count) { $info.VersionName = $strings[$data] }
                        }
                        'versionCode' {
                            if ($dtype -eq 0x10 -or $dtype -eq 0x11) { $info.VersionCode = [long]$data }
                            elseif ($rawVal -match '^\d+$') { $info.VersionCode = [long]$rawVal }
                        }
                    }
                }
            }
        }
        $off += $sz
    }
    # versionName 有时不是字面量而是指向资源表（@string/xxx），属性里读不到。
    # 这时从整份 AXML 的字符串池兜底捞一个形如 1.2.3 的值，总比空着强。
    if (-not $info.VersionName) {
        $uni = [System.Text.Encoding]::Unicode.GetString($b)
        $best = ''
        foreach ($mm in [regex]::Matches($uni, '\b(\d+\.\d+(?:\.\d+){0,2})\b')) {
            $v = $mm.Groups[1].Value
            if (-not $best -or (Compare-VersionStr $v $best) -gt 0) { $best = $v }
        }
        if ($best) { $info.VersionName = $best }
    }
    return $info
}

function Get-ApkPackageName {
    # 只要包名时的薄封装，保持原有调用点不变
    param([string]$ApkPath)
    $i = Get-ApkManifestInfo $ApkPath
    if ($i) { return "$($i.Package)" }
    return ''
}

function Get-AppFriendlyName {
    # 电视端读不到应用中文名（Android 9 的 dumpsys package 不含 label），这里内置常见包名对照
    param([string]$Pkg)
    if (-not $Pkg) { return '' }
    $m = @{
        'com.studyontv.tv'                      = '题了个题'
        'com.duanju.duanju_app.tv'              = '龙龙短剧'
        'com.hongguotv.nativeapp'               = '红果TV'
        'rocks.aston.hongguotv.android5test'    = '红果TV（测试版）'
        'cn.hongguo.tv'                         = '红果短剧'
        'com.dangbei.zhushou'                   = '当贝助手'
        'com.dangbeimarket'                     = '当贝市场'
        'com.tencent.start.tv'                  = '腾讯视频TV'
        'com.ktcp.csvideo'                      = '云视听极光'
        'com.ktcp.osvideo'                      = '云视听OSTV'
        'com.kwai.tv.yst'                       = '快手TV'
        'com.tcl.qiyiguo'                       = '奇异果TV'
        'com.xiaodianshi.tv.yst'                = '小电视'
        'com.fongmi.android.tv'                 = 'FongMi影视'
        'com.estrongs.android.pop'              = 'ES文件浏览器'
        'bin.mt.plus'                           = 'MT管理器'
        'com.xiaobaifile.tv'                    = '小白文件管理器'
        'fun.yecao.helper'                      = '野草助手'
        'io.github.tsukiyo_zero.guoyingtv'      = '果影TV'
        'com.tcl.atomic.servicecenter'          = 'TCL服务中心'
        'com.tcl.usagestats'                    = 'TCL使用统计'
    }
    if ($m.ContainsKey($Pkg)) { return $m[$Pkg] }
    return ''
}

function Test-SystemAppPkg {
    # 判断是不是电视自带的应用（TCL 预装 / 安卓系统组件）。
    # 这些包同样落在 /data/app 下，但用户不会给它们配更新，读名字纯属浪费时间
    param([string]$Pkg)
    if (-not $Pkg) { return $false }
    if ($Pkg -match '^com\.tcl\.') { return $true }
    if ($Pkg -match '^com\.android\.') { return $true }
    if ($Pkg -match '^android\.') { return $true }
    if ($Pkg -match '^com\.google\.') { return $true }
    return $false
}

function Get-TVThirdPartyApps {
    # 列出电视上用户装的应用并读版本号。
    # 不能用 pm list packages -3：TCL 会把电视卫士装进去的应用标记成系统应用，-3 直接看不到
    # （实测 -3 只有 28 个，/data/app 下实际 54 个）。改成按安装路径判断，只取 /data/app/ 下的。
    # 两处提速（实测 27 秒 → 13 秒左右）：
    #   1) 不再把整份 dumpsys package 拉回本地（6.7 MB / 10 秒），改成电视端先 grep 出
    #      「Package [xxx]」和「versionName=」两类行，回传只剩 11 KB / 4 秒
    #   2) -ThirdOnly 时直接跳过 com.tcl.* 这类电视自带组件（配置窗口默认只要第三方的）
    param([switch]$ThirdOnly)
    $paths = ''
    try { $paths = Invoke-Adb @('-s', $script:Dev, 'shell', 'pm list packages -f') } catch { return @{} }
    $pkgSet = @{}
    foreach ($line in ($paths -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -match '^package:(.+)=([A-Za-z0-9_\.]+)$') {
            if ($Matches[1] -like '/data/app/*') {
                if ($ThirdOnly -and (Test-SystemAppPkg $Matches[2])) { continue }
                $pkgSet[$Matches[2]] = $true
            }
        }
    }
    if ($pkgSet.Count -eq 0) { return @{} }

    $dump = ''
    try { $dump = Invoke-Adb @('-s', $script:Dev, 'shell', "dumpsys package | grep -E '^  Package \[|versionName='") } catch { return @{} }
    $map = @{}
    $cur = ''
    $want = $false
    foreach ($line in ($dump -split "`r?`n")) {
        $mPkg = [regex]::Match($line, '^\s*Package \[([^\]]{2,})\]')
        if ($mPkg.Success) {
            $cur = $mPkg.Groups[1].Value
            $want = $pkgSet.ContainsKey($cur)
            continue
        }
        if ($want -and $line -match '^\s*versionName=(\S+)') {
            $v = $Matches[1]
            if ($v -eq 'null') { $v = '' }
            $map[$cur] = $v
            $want = $false
        }
    }
    return $map
}

function Invoke-AdbShellScript {
    # 把一段 sh 脚本经 stdin 喂给 adb shell sh，避开 PowerShell 传参时把引号吃掉的问题。
    # 和 Invoke-Adb 一样禁止建窗口；脚本里的 \r\n 必须先换成 \n，否则电视端 sh 会当成语法错
    param([string]$Script)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:Adb
    $psi.Arguments = "$(Quote-ProcArg '-s') $(Quote-ProcArg $script:Dev) shell sh"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
    try { $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch { }
    $p = [System.Diagnostics.Process]::Start($psi)
    $oTask = $p.StandardOutput.ReadToEndAsync()
    $eTask = $p.StandardError.ReadToEndAsync()
    try {
        $p.StandardInput.Write(($Script -replace "`r`n", "`n"))
        $p.StandardInput.Close()
    } catch { }
    $swWaitSh = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $p.HasExited) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 15
        if ($swWaitSh.Elapsed.TotalSeconds -gt 600) { break }
    }
    $p.WaitForExit()
    $swT = [System.Diagnostics.Stopwatch]::StartNew()
    while ((-not $oTask.IsCompleted -or -not $eTask.IsCompleted) -and $swT.ElapsedMilliseconds -lt 3000) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 10
    }
    $so = ''; $se = ''
    try { if ($oTask.IsCompleted) { $so = $oTask.Result } } catch { }
    try { if ($eTask.IsCompleted) { $se = $eTask.Result } } catch { }
    return ("" + $so + "`n" + $se)
}

# ---------- 从 APK 里读应用显示名 ----------
# Android 9 的 dumpsys package 里没有 label 字段，取不到应用名。只能把 APK 里的
# AndroidManifest.xml（二进制 AXML）和 resources.arsc 解出来，自己解析
# <application android:label>；label 若是 @string 引用，再按资源 ID 去 arsc 里查默认配置的值。

function Read-AxmlStrPool {
    param([byte[]]$D, [int]$Off)
    $count = [BitConverter]::ToUInt32($D, $Off + 8)
    $flags = [BitConverter]::ToUInt32($D, $Off + 16)
    $strStart = [BitConverter]::ToUInt32($D, $Off + 20)
    $utf8 = ($flags -band 0x100) -ne 0
    $base = $Off + $strStart
    $out = New-Object 'System.Collections.Generic.List[string]'
    for ($i = 0; $i -lt $count; $i++) {
        $o = [BitConverter]::ToUInt32($D, $Off + 28 + $i * 4)
        $p = $base + [int]$o
        try {
            if ($utf8) {
                # UTF-8 池里每个串有两个长度：先 UTF-16 字符数、再 UTF-8 字节数，截取要用后者
                $n16 = [int]$D[$p]; $p++
                if ($n16 -band 0x80) { $n16 = (($n16 -band 0x7f) -shl 8) -bor [int]$D[$p]; $p++ }
                $n8 = [int]$D[$p]; $p++
                if ($n8 -band 0x80) { $n8 = (($n8 -band 0x7f) -shl 8) -bor [int]$D[$p]; $p++ }
                $out.Add([System.Text.Encoding]::UTF8.GetString($D, $p, $n8))
            } else {
                $n = [int][BitConverter]::ToUInt16($D, $p); $p += 2
                if ($n -band 0x8000) { $n = (($n -band 0x7fff) -shl 16) -bor [int][BitConverter]::ToUInt16($D, $p); $p += 2 }
                $out.Add([System.Text.Encoding]::Unicode.GetString($D, $p, $n * 2))
            }
        } catch { $out.Add('') }
    }
    return $out
}

function Get-AxmlLabel {
    # 在二进制 AndroidManifest 里找 <application android:label>，返回 @{Raw;Type;Data;Strings}
    param([byte[]]$D)
    $strings = $null
    $off = 8
    while ($off + 8 -le $D.Length) {
        $typ = [BitConverter]::ToUInt16($D, $off)
        $size = [BitConverter]::ToUInt32($D, $off + 4)
        if ($size -eq 0) { break }
        if ($typ -eq 1) {
            if (-not $strings) { $strings = Read-AxmlStrPool $D $off }
        } elseif ($typ -eq 0x0102 -and $strings) {
            $nameIdx = [BitConverter]::ToUInt32($D, $off + 20)
            if ($nameIdx -lt $strings.Count -and $strings[[int]$nameIdx] -eq 'application') {
                $attrStart = [int][BitConverter]::ToUInt16($D, $off + 24)
                $attrSize = [int][BitConverter]::ToUInt16($D, $off + 26)
                $attrCount = [int][BitConverter]::ToUInt16($D, $off + 28)
                if ($attrSize -le 0) { $attrSize = 20 }
                $aoff = $off + 16 + $attrStart
                for ($i = 0; $i -lt $attrCount; $i++) {
                    $p = $aoff + $i * $attrSize
                    if ($p + 20 -gt $D.Length) { break }
                    $anameIdx = [BitConverter]::ToUInt32($D, $p + 4)
                    $rawIdx = [BitConverter]::ToUInt32($D, $p + 8)
                    $dtype = [int]$D[$p + 15]
                    $tdata = [BitConverter]::ToUInt32($D, $p + 16)
                    $aname = if ($anameIdx -lt $strings.Count) { $strings[[int]$anameIdx] } else { '' }
                    if ($aname -eq 'label') {
                        $raw = ''
                        if ([long]$rawIdx -ne 4294967295 -and $rawIdx -lt $strings.Count) { $raw = $strings[[int]$rawIdx] }
                        return @{ Raw = $raw; Type = $dtype; Data = $tdata; Strings = $strings }
                    }
                }
            }
        }
        $off += [int]$size
    }
    return $null
}

function Get-ArscString {
    # 按资源 ID（0xPPTTEEEE）在 resources.arsc 里取字符串值。
    # 同一个资源可能有多套语言配置（FongMi 的 app_name：默认是 TV、zh-CN 是「影视」、zh-TW 是「影視」），
    # 电视桌面上显示哪一套由系统语言决定，所以要按 $Locale 挑，不能只认默认配置。
    # 优先级：语言+地区都匹配 > 只匹配语言 > zh 兜底 > 默认配置 > 其他。
    param([byte[]]$D, [long]$ResId, [string]$Locale = '')
    $wantPkg = [int](($ResId -shr 24) -band 0xFF)
    $wantType = [int](($ResId -shr 16) -band 0xFF)
    $wantEntry = [int]($ResId -band 0xFFFF)
    $wantLang = ''
    $wantCtry = ''
    if ($Locale -match '^([a-zA-Z]{2,3})[-_]([a-zA-Z]{2})$') {
        $wantLang = $Matches[1].ToLower()
        $wantCtry = $Matches[2].ToUpper()
    } elseif ($Locale -match '^([a-zA-Z]{2,3})$') {
        $wantLang = $Matches[1].ToLower()
    }
    $gs = $null
    $cl = New-Object 'System.Collections.Generic.List[string]'
    $cc = New-Object 'System.Collections.Generic.List[string]'
    $cv = New-Object 'System.Collections.Generic.List[string]'
    $off = 12
    while ($off + 8 -le $D.Length) {
        $typ = [BitConverter]::ToUInt16($D, $off)
        $hsz = [int][BitConverter]::ToUInt16($D, $off + 2)
        $size = [BitConverter]::ToUInt32($D, $off + 4)
        if ($size -eq 0) { break }
        if ($typ -eq 1) {
            if (-not $gs) { $gs = Read-AxmlStrPool $D $off }
        } elseif ($typ -eq 0x0200) {
            $pkgId = [int][BitConverter]::ToUInt32($D, $off + 8)
            if ($pkgId -eq $wantPkg) {
                $sub = $off + $hsz
                $lim = $off + [int]$size
                while ($sub + 8 -le $lim) {
                    $st = [BitConverter]::ToUInt16($D, $sub)
                    $sh = [int][BitConverter]::ToUInt16($D, $sub + 2)
                    $ss = [BitConverter]::ToUInt32($D, $sub + 4)
                    if ($ss -eq 0) { break }
                    if ($st -eq 0x0201) {
                        $t2 = [int]$D[$sub + 8]
                        $ecount = [int][BitConverter]::ToUInt32($D, $sub + 12)
                        $estart = [int][BitConverter]::ToUInt32($D, $sub + 16)
                        $cfg = $sub + 20
                        if ($t2 -eq $wantType -and $wantEntry -lt $ecount) {
                            $eo = [BitConverter]::ToUInt32($D, $sub + $sh + $wantEntry * 4)
                            # 0xFFFFFFFF 表示这条配置里没有这个资源；必须转成 long 比，
                            # 直接跟字面量 0xFFFFFFFF 比会因有符号/无符号差异判成「不相等」
                            if ([long]$eo -ne 4294967295) {
                                $ep = $sub + $estart + [int]$eo
                                $esz = [int][BitConverter]::ToUInt16($D, $ep)
                                $vp = $ep + $esz
                                $vtype = [int]$D[$vp + 3]
                                $vdata = [BitConverter]::ToUInt32($D, $vp + 4)
                                $val = ''
                                if ($vtype -eq 3 -and $gs -and $vdata -lt $gs.Count) { $val = $gs[[int]$vdata] }
                                # 语言/地区各占 2 字节，只有真字母才算（0x00 表示「未指定」）
                                $l = ''
                                $b0 = [int]$D[$cfg + 8]; $b1 = [int]$D[$cfg + 9]
                                if ($b0 -ge 97 -and $b0 -le 122 -and $b1 -ge 97 -and $b1 -le 122) { $l = ([string]([char]$b0)) + ([string]([char]$b1)) }
                                $c = ''
                                $x0 = [int]$D[$cfg + 10]; $x1 = [int]$D[$cfg + 11]
                                if ($x0 -ge 65 -and $x0 -le 90 -and $x1 -ge 65 -and $x1 -le 90) { $c = ([string]([char]$x0)) + ([string]([char]$x1)) }
                                $cl.Add($l); $cc.Add($c); $cv.Add($val)
                            }
                        }
                    }
                    $sub += [int]$ss
                }
            }
        }
        $off += [int]$size
    }
    $best = ''
    $bestRank = 99
    for ($i = 0; $i -lt $cv.Count; $i++) {
        $l = $cl[$i]
        $c = $cc[$i]
        $rank = 4
        if ($wantLang -and $l -eq $wantLang -and $c -eq $wantCtry) { $rank = 0 }
        elseif ($wantLang -and $l -eq $wantLang) { $rank = 1 }
        elseif (-not $l) { $rank = 2 }
        elseif ($l -eq 'zh') { $rank = 3 }
        if ($rank -lt $bestRank) { $bestRank = $rank; $best = $cv[$i] }
    }
    return $best
}

function Get-TvLocale {
    # 电视当前系统语言，决定 APK 里多语言 label 用哪一套
    try {
        $l = (Invoke-Adb @('-s', $script:Dev, 'shell', 'getprop persist.sys.locale')).Trim()
        if (-not $l -or $l -eq 'null') { $l = (Invoke-Adb @('-s', $script:Dev, 'shell', 'getprop ro.product.locale')).Trim() }
        if ($l -eq 'null') { $l = '' }
        return $l
    } catch { return '' }
}

function Get-ApkLabel {
    param([string]$ManifestPath, [string]$ArscPath, [string]$Locale = '')
    if (-not (Test-Path -LiteralPath $ManifestPath)) { return '' }
    try {
        $D = [System.IO.File]::ReadAllBytes($ManifestPath)
        $lab = Get-AxmlLabel $D
        if (-not $lab) { return '' }
        if ($lab.Type -eq 3) {
            if ($lab.Raw) { return $lab.Raw }
            if ($lab.Data -lt $lab.Strings.Count) { return $lab.Strings[[int]$lab.Data] }
            return ''
        }
        if ($lab.Type -eq 1) {
            if (-not (Test-Path -LiteralPath $ArscPath)) { return '' }
            $A = [System.IO.File]::ReadAllBytes($ArscPath)
            return (Get-ArscString $A ([long]$lab.Data) $Locale)
        }
        return ''
    } catch { return '' }
}

function Get-TvAppLabels {
    # 批量取电视上应用的显示名。做法：电视端用 busybox 的 unzip 把每个 APK 的
    # AndroidManifest.xml + resources.arsc 解到 /sdcard/.tclname/<包名>/，
    # 再用 tar czf 打成一个包整体 pull 回来本地解压解析。
    # 逐文件 pull 几十个零散小文件要 90 秒，打包压缩后只有 6 MB，整体 10 秒内跑完。
    # -Packages 只解析指定的几个包（配置窗口用）；不传则全量。
    param([string[]]$Packages)
    $res = @{}
    $local = Join-Path $env:TEMP ('tcllabels_' + [Guid]::NewGuid().ToString('N'))
    $tgz = ''
    try {
        $sh = @'
want="__WANT__"
rm -rf /sdcard/.tclname
mkdir -p /sdcard/.tclname
pm list packages -f | while read line; do
  p=${line#package:}
  path=${p%=*}
  pkg=${p##*=}
  case "$path" in
    /data/app/*)
      if [ -n "$want" ]; then
        case " $want " in
          *" $pkg "*) ;;
          *) continue ;;
        esac
      fi
      d=/sdcard/.tclname/$pkg
      mkdir -p "$d"
      /vendor/bin/busybox unzip -o "$path" AndroidManifest.xml resources.arsc -d "$d" >/dev/null 2>&1
      ;;
  esac
done
cd /sdcard/.tclname 2>/dev/null && /vendor/bin/busybox tar czf /sdcard/.tclname.tgz . 2>/dev/null
echo TCLNAME_DONE
'@
        $want = ''
        if ($Packages) { $want = (@($Packages) | Where-Object { "$_".Trim() }) -join ' ' }
        $sh = $sh.Replace('__WANT__', $want)
        $out = Invoke-AdbShellScript $sh
        if ($out -notmatch 'TCLNAME_DONE') {
            Add-Log '电视端解包没跑通（可能是 busybox 不在预期位置），本次跳过应用名' 'ERR'
            return $res
        }
        [void](New-Item -ItemType Directory -Path $local -Force)
        $tgz = "$local.tgz"
        $tarExe = Join-Path $env:windir 'System32\tar.exe'
        $pullOut = Invoke-Adb @('-s', $script:Dev, 'pull', '/sdcard/.tclname.tgz', $tgz)
        if ((Test-Path -LiteralPath $tgz) -and (Test-Path -LiteralPath $tarExe) -and ((Get-Item -LiteralPath $tgz).Length -gt 0)) {
            & $tarExe -xzf $tgz -C $local 2>&1 | Out-Null
        } else {
            # 没打成包就退回逐文件拉，慢但保险
            $pullOut = Invoke-Adb @('-s', $script:Dev, 'pull', '/sdcard/.tclname/.', $local)
            if ($pullOut -match '(?i)error|failed|cannot') {
                $first = (($pullOut -split "`r?`n") | Where-Object { "$_".Trim() } | Select-Object -First 1)
                Add-Log "拉取应用信息有问题：$first" 'ERR'
            }
        }
        $locale = ''
        try { $locale = Get-TvLocale } catch { }
        if ($locale) { Add-Log "电视系统语言：$locale" }
        foreach ($d in (Get-ChildItem -LiteralPath $local -Directory -ErrorAction SilentlyContinue)) {
            $mf = Join-Path $d.FullName 'AndroidManifest.xml'
            $ar = Join-Path $d.FullName 'resources.arsc'
            $nm = Get-ApkLabel $mf $ar $locale
            if ($nm) { $res[$d.Name] = $nm }
        }
    } catch {
        Add-Log "读取应用名出错：$($_.Exception.Message)" 'ERR'
    } finally {
        try { Remove-Item -LiteralPath $local -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        try { if ($tgz) { Remove-Item -LiteralPath $tgz -Force -ErrorAction SilentlyContinue } } catch { }
        try { Invoke-Adb @('-s', $script:Dev, 'shell', 'rm', '-rf', '/sdcard/.tclname') | Out-Null } catch { }
        try { Invoke-Adb @('-s', $script:Dev, 'shell', 'rm', '-f', '/sdcard/.tclname.tgz') | Out-Null } catch { }
    }
    return $res
}

function Get-TVAbiList {
    # 电视实际支持的 CPU 架构。TCL 85Q10G 只报 armeabi-v7a / armeabi（纯 32 位），
    # 拿 arm64-v8a 的 APK 去装一定失败，所以选资产前必须先知道这个
    try {
        $a = (Invoke-Adb @('-s', $script:Dev, 'shell', 'getprop ro.product.cpu.abilist')).Trim()
        if (-not $a) { $a = (Invoke-Adb @('-s', $script:Dev, 'shell', 'getprop ro.product.cpu.abi')).Trim() }
        if (-not $a) { return @() }
        return @($a -split ',' | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    } catch { return @() }
}

function Get-GitHubErrorDetail {
    # 从 WebException 里把 GitHub 返回的正文捞出来：403 到底是「限流」还是「仓库私有/不存在」
    param($Err)
    try {
        $resp = $Err.Exception.Response
        if (-not $resp) { return '' }
        $st = $resp.GetResponseStream()
        if (-not $st) { return '' }
        $body = Read-TextAfter $st 5000
        if (-not $body) { return '' }
        try {
            $j = $body | ConvertFrom-Json
            if ($j.message) { return "$($j.message)" }
        } catch { }
        $body = ($body -replace '\s+', ' ').Trim()
        if ($body.Length -gt 160) { $body = $body.Substring(0, 160) }
        return $body
    } catch { return '' }
}

function Get-ResponseAfter {
    # 异步取 HTTP 响应，等待期间跑消息泵：网络慢时窗口照样能拖动、能重绘。
    # 同步的 GetResponse() 会一直占着 UI 线程，检查更新/下载那几分钟窗口就死了。
    param([System.Net.HttpWebRequest]$Req, [int]$TimeoutMs = 30000)
    $iar = $Req.BeginGetResponse($null, $null)
    $swA = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $iar.AsyncWaitHandle.WaitOne(30)) {
        [System.Windows.Forms.Application]::DoEvents()
        if ($swA.ElapsedMilliseconds -gt $TimeoutMs) {
            try { $Req.Abort() } catch { }
            throw "请求超时（$($TimeoutMs)ms）：$($Req.RequestUri)"
        }
    }
    [System.Windows.Forms.Application]::DoEvents()
    return $Req.EndGetResponse($iar)
}

function Read-TextAfter {
    # 异步读完整个响应流，等待期间跑消息泵（ReadToEnd 会把 UI 线程占住几十秒）
    param([System.IO.Stream]$Stream, [int]$TimeoutMs = 30000)
    $sr = New-Object System.IO.StreamReader($Stream, [System.Text.Encoding]::UTF8)
    $task = $sr.ReadToEndAsync()
    $swR = [System.Diagnostics.Stopwatch]::StartNew()
    while (-not $task.IsCompleted) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 20
        if ($swR.ElapsedMilliseconds -gt $TimeoutMs) { break }
    }
    $txt = ''
    if ($task.IsCompleted -and -not $task.IsFaulted) {
        try { $txt = $task.Result } catch { }
    }
    try { $sr.Close() } catch { }
    return $txt
}

function Invoke-GitHubApiJson {
    # GitHub API 统一入口：显式禁用系统代理（Proxy=$null）。
    # 开着 Hiddify/Clash 这类工具时，系统代理的出口是共享 IP，未认证的 60 次/小时配额
    # 早被同节点的人用光，一走代理就 403「API rate limit exceeded」；国内直连 api.github.com 反而稳。
    # 配了 GithubToken 就带上，认证后配额 5000 次/小时。
    param([string]$Url, [int]$TimeoutSec = 20)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.UserAgent = 'TCL85Q10G-APK-Installer'
    $req.Accept = 'application/vnd.github+json'
    $req.Proxy = $null
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $tok = ''
    if ($script:Cfg -and $script:Cfg.GithubToken) { $tok = "$($script:Cfg.GithubToken)".Trim() }
    if ($tok) { $req.Headers['Authorization'] = "token $tok" }
    $resp = Get-ResponseAfter $req ($TimeoutSec * 1000)
    try {
        $txt = Read-TextAfter $resp.GetResponseStream() ($TimeoutSec * 1000)
    } finally { $resp.Close() }
    return $txt
}

function Get-LatestReleaseFromWeb {
    # API 走不通时的兜底：网页 /releases/latest 是 302 跳到 /releases/tag/<tag>，
    # 再从 expanded_assets 片段里抠出 APK 文件名和下载地址。这条路不受 API 配额限制。
    param([string]$Repo, [int]$TimeoutSec = 20)
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TCL85Q10G-APK-Installer'
    $req = [System.Net.HttpWebRequest]::Create("https://github.com/$Repo/releases/latest")
    $req.UserAgent = $ua
    $req.AllowAutoRedirect = $false
    $req.Timeout = $TimeoutSec * 1000
    $resp = Get-ResponseAfter $req ($TimeoutSec * 1000)
    try {
        $loc = "$($resp.Headers['Location'])"
    } finally { $resp.Close() }
    if (-not $loc) { return $null }
    $m = [regex]::Match($loc, '/releases/tag/([^/?#]+)')
    if (-not $m.Success) { return $null }
    $tag = [System.Uri]::UnescapeDataString($m.Groups[1].Value)

    $html = ''
    try {
        $u2 = "https://github.com/$Repo/releases/expanded_assets/$([System.Uri]::EscapeDataString($tag))"
        $req2 = [System.Net.HttpWebRequest]::Create($u2)
        $req2.UserAgent = $ua
        $req2.Timeout = $TimeoutSec * 1000
        $resp2 = Get-ResponseAfter $req2 ($TimeoutSec * 1000)
        try {
            $html = Read-TextAfter $resp2.GetResponseStream() ($TimeoutSec * 1000)
        } finally { $resp2.Close() }
    } catch { }

    $assets = @()
    $seen = @{}
    foreach ($mm in [regex]::Matches($html, '/releases/download/([^"''<>\s]+)')) {
        $href = $mm.Groups[1].Value
        $fn = $href.Substring($href.LastIndexOf('/') + 1)
        if ($fn -notmatch '(?i)\.apk$') { continue }
        if ($seen.ContainsKey($fn)) { continue }
        $seen[$fn] = 1
        $assets += [pscustomobject]@{
            name                 = $fn
            browser_download_url = "https://github.com/$Repo/releases/download/$href"
            size                 = 0
        }
    }
    return [pscustomobject]@{ tag_name = $tag; assets = $assets }
}

function Format-GhErr {
    # 把 GitHub 的英文报错翻译成一句能看懂的话
    param([string]$Msg)
    $m = [regex]::Match($Msg, 'API rate limit exceeded for ([\d\.]+)')
    if ($m.Success) { return "GitHub 未认证配额被出口 IP $($m.Groups[1].Value) 用光（代理节点共享导致，不是仓库配错）" }
    if ($Msg -match 'rate limit') { return "GitHub 未认证配额用光（60 次/小时）" }
    if ($Msg -match 'Not Found') { return "仓库或 Release 不存在（检查仓库名，私有仓库也查不到）" }
    return $Msg
}

function Get-LatestReleaseFromPage {
    # 通用网页更新源：从普通下载页里抠 APK 直链，供没有 GitHub Releases 的站点使用。
    # 约定：页面里得有 <a href="xxx.apk"> 这样的直接下载链接（相对/绝对都行），
    # 版本号优先取页面上「Android TV · x.y.z」这类标注，取不到再从文件名里挑最大的。
    param([string]$PageUrl, [int]$TimeoutSec = 25)
    if (-not $PageUrl) { throw '网页地址为空' }
    $PageUrl = ($PageUrl -replace '#.*$', '').Trim()
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TCL85Q10G-APK-Installer'
    $html = ''
    $errs = @()

    # 这类站点直连常被 Cloudflare 挡 403，先走系统代理，再退回直连
    foreach ($useProxy in @($true, $false)) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($PageUrl)
            $req.UserAgent = $ua
            $req.Timeout = $TimeoutSec * 1000
            $req.ReadWriteTimeout = $TimeoutSec * 1000
            if ($useProxy) { $req.Proxy = [System.Net.WebRequest]::DefaultWebProxy } else { $req.Proxy = $null }
            $resp = Get-ResponseAfter $req ($TimeoutSec * 1000)
            try {
                $html = Read-TextAfter $resp.GetResponseStream() ($TimeoutSec * 1000)
            } finally { $resp.Close() }
            if ($html) { break }
        } catch {
            if ($useProxy) { $errs += "代理 $($_.Exception.Message)" } else { $errs += "直连 $($_.Exception.Message)" }
        }
    }
    if (-not $html) { throw ($errs -join '；') }

    $pageBase = New-Object System.Uri($PageUrl)
    $assets = @()
    $seen = @{}
    foreach ($mm in [regex]::Matches($html, '(?i)href\s*=\s*"([^"]+\.apk[^"]*)"')) {
        $href = $mm.Groups[1].Value
        $full = ''
        try { $full = (New-Object System.Uri($pageBase, $href)).AbsoluteUri } catch { continue }
        $fn = ''
        try { $fn = [System.Uri]::UnescapeDataString($full.Substring($full.LastIndexOf('/') + 1)) } catch { $fn = $full }
        if (-not $fn) { continue }
        if ($seen.ContainsKey($fn)) { continue }
        $seen[$fn] = 1
        $assets += [pscustomobject]@{ name = $fn; browser_download_url = $full; size = 0 }
    }
    if ($assets.Count -eq 0) { throw '页面里没找到 .apk 下载链接（需要 href 直接指向 apk）' }

    $tag = ''
    $mv = [regex]::Match($html, '(?i)android\s*tv[^0-9]{0,24}(\d+(?:\.\d+){1,3})')
    if ($mv.Success) { $tag = $mv.Groups[1].Value }
    if (-not $tag) {
        $best = ''
        foreach ($a in $assets) {
            $m1 = [regex]::Match($a.name, '(\d+(?:\.\d+){1,3})')
            if (-not $m1.Success) { continue }
            $v = $m1.Groups[1].Value
            if (-not $best -or (Compare-VersionStr $v $best) -gt 0) { $best = $v }
        }
        $tag = $best
    }
    if (-not $tag) { throw '没能从页面判断版本号' }
    return [pscustomobject]@{ tag_name = $tag; assets = $assets }
}

function Get-RemoteApkHead {
    # 只拿响应头（自动跟随 302）：给直链更新源判断「远端包有没有变化」。
    # 不走 Download-UpdateFile，避免为了看一眼大小就把十几兆的包重新下一遍。
    param([string]$Url, [int]$TimeoutSec = 15)
    if (-not $Url) { throw '地址为空' }
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) TCL85Q10G-APK-Installer'
    $errs = @()
    # 直连优先，其次走系统代理：这类直链接口大多在国内，代理反而绕远
    foreach ($useProxy in @($false, $true)) {
        try {
            $req = [System.Net.HttpWebRequest]::Create($Url)
            $req.Method = 'HEAD'
            $req.UserAgent = $ua
            $req.Timeout = $TimeoutSec * 1000
            $req.ReadWriteTimeout = $TimeoutSec * 1000
            $req.AllowAutoRedirect = $true
            $req.MaximumAutomaticRedirections = 8
            if ($useProxy) { $req.Proxy = [System.Net.WebRequest]::DefaultWebProxy } else { $req.Proxy = $null }
            $resp = Get-ResponseAfter $req ($TimeoutSec * 1000)
            try {
                $h = $resp.Headers
                return [pscustomobject]@{
                    OK     = $true
                    Length = [long]$resp.ContentLength
                    Type   = "$($h['Content-Type'])"
                    LM     = "$($h['Last-Modified'])"
                    ETag   = "$($h['ETag'])"
                    Disp   = "$($h['Content-Disposition'])"
                    Final  = "$($resp.ResponseUri.AbsoluteUri)"
                }
            } finally { $resp.Close() }
        } catch {
            if ($useProxy) { $errs += "代理 $($_.Exception.Message)" } else { $errs += "直连 $($_.Exception.Message)" }
        }
    }
    throw ($errs -join '；')
}

function Test-UrlIsDirectApk {
    # 判断「更新地址」给的是 APK 直链（允许 302 跳到 apk），还是下载页 HTML。
    # 判据：最终落地地址以 .apk 结尾 / Content-Type 是安卓包 / 响应头里带 apk 文件名。
    param([string]$Url, [int]$TimeoutSec = 12)
    try { $h = Get-RemoteApkHead $Url $TimeoutSec } catch { return $false }   # 探测不了就按老路子当网页
    if (-not $h) { return $false }
    if ($h.Final -match '(?i)\.apk(\?|$)') { return $true }
    if ($h.Type -match '(?i)android\.package|vnd\.android|octet-stream|x-zip') { return $true }
    if ($h.Disp -match '(?i)\.apk') { return $true }
    return $false
}

function Get-DirectCachePath { return (Join-Path $script:DataDir 'direct-cache.json') }

function Load-DirectCache {
    # 直链源没有「版本号」可查，只能下载后读包内 versionName；
    # 把「上次下载的大小 / Last-Modified / 版本」缓存下来，没变化就不再重复下载
    $script:DirectCache = @{}
    $p = Get-DirectCachePath
    if (-not (Test-Path -LiteralPath $p)) { return }
    try {
        $o = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @($o.PSObject.Properties)) { $script:DirectCache[$k.Name] = $k.Value }
    } catch { }
}

function Save-DirectCache {
    try {
        $json = ConvertTo-Json -InputObject $script:DirectCache -Depth 4
        [System.IO.File]::WriteAllText((Get-DirectCachePath), $json, [System.Text.UTF8Encoding]::new($false))
    } catch { Add-Log "保存直链缓存失败：$($_.Exception.Message)" 'ERR' }
}

function New-DirectRelease {
    # 把「一个直链 + 一个本地已下载的包」包装成和 GitHub Release 一样的结构，方便上游统一处理
    param([string]$Url, [string]$File, [string]$Ver, [long]$Size, [string]$Pkg)
    $fn = 'update.apk'
    if ($Pkg) { $fn = "$Pkg-v$Ver.apk" }
    return [pscustomobject]@{
        tag_name   = $Ver
        assets     = @([pscustomobject]@{ name = $fn; browser_download_url = $Url; size = $Size })
        local_file = $File
        real_pkg   = $Pkg
    }
}

function Get-LatestReleaseFromDirect {
    # 直链更新源：地址直接返回 APK（可以 302 跳到 APK），例如野草的
    # https://api.yecao.me/apk/tv/download。远端不给版本号，只能下下来读包里的真实版本。
    # 命中缓存（大小 + Last-Modified 都没变）就跳过下载，第二次检查几乎瞬间完成。
    param([string]$Url, [int]$TimeoutSec = 180)
    if (-not $Url) { throw '直链地址为空' }
    if (-not $script:DirectCache) { Load-DirectCache }
    $key = $Url
    $c = $null
    if ($script:DirectCache.ContainsKey($key)) { $c = $script:DirectCache[$key] }

    $head = $null
    try { $head = Get-RemoteApkHead $Url 15 } catch { $head = $null }

    if ($c -and $c.Ver -and $c.File -and (Test-Path -LiteralPath "$($c.File)")) {
        $same = $false
        if ($head -and $head.Length -gt 0 -and [long]$c.Len -eq [long]$head.Length) {
            if (-not $head.LM -or -not $c.LM -or "$($c.LM)" -eq "$($head.LM)") { $same = $true }
        }
        if ($same) {
            Add-Log "    直链未变化（$([math]::Round([long]$head.Length / 1MB, 2)) MB，版本 $($c.Ver)），复用上次下载的包"
            return (New-DirectRelease $Url "$($c.File)" "$($c.Ver)" ([long]$c.Len) "$($c.Pkg)")
        }
    }

    $tmpDir = Join-Path $env:TEMP 'TCL85Q10G装机助手'
    try { $tmpDir = [System.IO.Path]::GetFullPath($tmpDir) } catch { }   # $env:TEMP 可能是 8.3 短路径，展开好认
    if (-not (Test-Path -LiteralPath $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
    $hx = ('{0:x8}' -f ($key.GetHashCode() -band 0xFFFFFFFF))
    $tmp = Join-Path $tmpDir "direct-$hx.apk"
    # 上一次的半截包先删掉：留着会被当成完整包，读出版本号是错的
    if (Test-Path -LiteralPath $tmp) {
        $usable = $false
        try { $chk = [System.IO.File]::Open($tmp, 'Open', 'Read', 'ReadWrite'); $chk.Close(); $usable = $true } catch { $usable = $false }
        if ($usable) { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction Stop } catch { } }
    }

    Add-Log "    直链源需要先下载才能读版本号，正在下载 ..."
    Download-UpdateFile -Url $Url -Dest $tmp
    $fi = Get-Item -LiteralPath $tmp
    $mi = Get-ApkManifestInfo $tmp
    if (-not $mi.VersionName) { throw '下载回来的文件里读不出版本号（可能不是 APK）' }
    Add-Log "    包内版本 $($mi.VersionName)，包名 $($mi.Package)，$([math]::Round($fi.Length / 1MB, 2)) MB"

    $lmVal = ''
    if ($head) { $lmVal = "$($head.LM)" }
    $script:DirectCache[$key] = [pscustomobject]@{
        Len  = [long]$fi.Length
        LM   = $lmVal
        Ver  = "$($mi.VersionName)"
        Pkg  = "$($mi.Package)"
        File = $tmp
        At   = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    Save-DirectCache
    return (New-DirectRelease $Url $tmp "$($mi.VersionName)" ([long]$fi.Length) "$($mi.Package)")
}

function Get-LatestReleaseFor {
    # 三级取 release：API 直连 → API 走系统代理 → 网页 302 + 资产片段
    param([string]$Repo)
    if (-not $Repo) { return $null }
    # 只接受 GitHub 仓库：owner/repo，或 github.com 的页面地址。
    # 填成普通下载站网页时直接说清楚，别拿它去撞 API 换回一串 403
    $orig = "$Repo"
    if ($Repo -match 'github\.com/([^/]+)/([^/#?\s]+)') {
        $Repo = "$($Matches[1])/$($Matches[2])"
    } elseif ($Repo -match '^([A-Za-z0-9_.\-]+)/([A-Za-z0-9_.\-]+)/?$') {
        $Repo = "$($Matches[1])/$($Matches[2])"
    } else {
        throw "「$orig」不是 GitHub 仓库地址，只支持 owner/repo（如 Silent1566/webhtv）或 Releases 页面地址"
    }
    $apiUrl = "https://api.github.com/repos/$Repo/releases/latest"
    $why = @()

    # 0) 10 分钟缓存：连续点「检查更新」不重复打 GitHub，也不重复等超时
    $ck = $Repo.ToLower()
    if ($script:ReleaseCache.ContainsKey($ck)) {
        $c = $script:ReleaseCache[$ck]
        if (((Get-Date) - $c.At).TotalMinutes -lt 10) { return $c.Data }
    }

    # 1) 直连 API：主路径，不吃代理节点的共享配额
    if (-not $script:GhDirectDown) {
        try {
            $one = ((Invoke-GitHubApiJson $apiUrl 8) | ConvertFrom-Json)
            $script:ReleaseCache[$ck] = @{ At = (Get-Date); Data = $one }
            return $one
        }
        catch {
            if (-not $_.Exception.Response) { $script:GhDirectDown = $true }   # 网络层都不通，后面别再傻等
            $d = Get-GitHubErrorDetail $_
            if ($d) { $why += "直连 $d" } else { $why += "直连 $($_.Exception.Message)" }
        }
    }

    # 2) 走系统代理的 API：有些网络直连 api.github.com 不通
    if (-not $script:GhProxyDown) {
        try {
            $reqP = [System.Net.HttpWebRequest]::Create($apiUrl)
            $reqP.UserAgent = 'TCL85Q10G-APK-Installer'
            $reqP.Accept = 'application/vnd.github+json'
            $reqP.Timeout = 8000
            $reqP.ReadWriteTimeout = 8000
            $tok = ''
            if ($script:Cfg -and $script:Cfg.GithubToken) { $tok = "$($script:Cfg.GithubToken)".Trim() }
            if ($tok) { $reqP.Headers['Authorization'] = "token $tok" }
            $respP = Get-ResponseAfter $reqP 8000
            try {
                $txtP = Read-TextAfter $respP.GetResponseStream() 8000
            } finally { $respP.Close() }
            $oneP = ($txtP | ConvertFrom-Json)
            $script:ReleaseCache[$ck] = @{ At = (Get-Date); Data = $oneP }
            return $oneP
        } catch {
            if (-not $_.Exception.Response) { $script:GhProxyDown = $true }   # 代理这条腿也断了，后续应用别再等
            $d = Get-GitHubErrorDetail $_
            if ($d) { $why += "代理 $d" } else { $why += "代理 $($_.Exception.Message)" }
        }
    }

    # 3) 网页兜底：不受 API 配额限制
    try {
        $w = Get-LatestReleaseFromWeb $Repo 8
        if ($w -and $w.tag_name) {
            $script:ReleaseCache[$ck] = @{ At = (Get-Date); Data = $w }
            return $w
        }
        $why += '网页没解析到版本号'
    } catch {
        $why += "网页 $($_.Exception.Message)"
    }

    throw ($why -join '；')
}

function Get-LatestRelease {
    return (Get-LatestReleaseFor "$($script:Cfg.UpdateRepo)")
}

function Compare-NumSeg {
    # 按「长度优先、再逐位字典序」比两段纯数字，任意长度都不会溢出
    param([string]$A, [string]$B)
    $a = "$A".TrimStart('0'); $b = "$B".TrimStart('0')
    if (-not $a) { $a = '0' }
    if (-not $b) { $b = '0' }
    if ($a.Length -ne $b.Length) {
        if ($a.Length -gt $b.Length) { return 1 } else { return -1 }
    }
    return [math]::Sign([string]::CompareOrdinal($a, $b))
}

function Get-VersionCore {
    # tag 形如 v5.6.0-202609241253（版本号 + 构建日期）时，只保留开头的版本号；
    # 纯日期号 202609241253 这类没有后缀的，原样返回，避免把日期当成"比 5.6.0 大"的版本
    param([string]$V)
    $s = "$V".Trim() -replace '^[vV]', ''
    $m = [regex]::Match($s, '^(\d+(\.\d+)*)(.*)$')
    if ($m.Success -and $m.Groups[3].Value.Trim() -ne '') { return $m.Groups[1].Value }
    return $s
}

function Compare-VersionStr {
    # 只比数字段：v0.5.18 > v0.5.8，返回 1/0/-1
    param([string]$A, [string]$B)
    $ca = Get-VersionCore $A
    $cb = Get-VersionCore $B
    $pa = @(($ca -split '[^0-9]+') | Where-Object { $_ -ne '' })
    $pb = @(($cb -split '[^0-9]+') | Where-Object { $_ -ne '' })
    $n = [math]::Max($pa.Count, $pb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = if ($i -lt $pa.Count) { $pa[$i] } else { '0' }
        $y = if ($i -lt $pb.Count) { $pb[$i] } else { '0' }
        $c = Compare-NumSeg $x $y
        if ($c -ne 0) { return $c }
    }
    return 0
}

function Get-TVAppVersion {
    param([string]$Pkg)
    if (-not $Pkg) { return '' }
    try {
        $out = Invoke-Adb @('-s', $script:Dev, 'shell', "dumpsys package $Pkg")
        # 包不存在时 dumpsys 会把所有包都吐出来，这里核对第一段是不是目标包
        $m0 = [regex]::Match($out, 'Package \[([^\]]+)\]')
        if (-not $m0.Success -or $m0.Groups[1].Value -ne $Pkg) { return '' }
        $m = [regex]::Match($out, 'versionName=(\S+)')
        if ($m.Success) { return $m.Groups[1].Value }
    } catch { }
    return ''
}

function Download-UpdateFile {
    # 边下边刷新状态，避免界面卡死看不出进度
    # 关键：必须核对收到的字节数。读超时/断流时抛异常，绝不能把半截 APK 当成功，
    # 否则后面会推一个损坏的包上去，安装必然失败。
    param([string]$Url, [string]$Dest)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.UserAgent = 'TCL85Q10G-APK-Installer'
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 120000
    $resp = $null; $in = $null; $out = $null
    try {
        $resp = Get-ResponseAfter $req 30000
        $total = [long]$resp.ContentLength
        $in = $resp.GetResponseStream()
        # FileShare.Read：万一别处要诊断还能只读打开；File.Create 默认是独占，出问题查不了
        $out = New-Object System.IO.FileStream($Dest, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::Read)
        $buf = New-Object byte[] 65536
        $got = [long]0; $lastPct = -10
        while ($true) {
            # 异步读，等数据期间跑消息泵：边下边刷新进度，窗口不卡
            $rt = $in.ReadAsync($buf, 0, $buf.Length)
            $swR = [System.Diagnostics.Stopwatch]::StartNew()
            # 用 IsCompleted 轮询而不是 Wait()：Wait 在 Task 出错时会抛 AggregateException，
            # 报出来是一句「发生一个或多个错误」，看不出是网络断了还是流关了
            while (-not $rt.IsCompleted) {
                [System.Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 20
                if ($swR.ElapsedMilliseconds -gt 120000) { break }
            }
            if (-not $rt.IsCompleted) { throw "读取超时（120 秒），只收到 $got / $total 字节" }
            if ($rt.IsFaulted) {
                $inner = ''
                try { $inner = $rt.Exception.InnerException.Message } catch { $inner = "$($rt.Exception.Message)" }
                throw "网络读取失败（已收 $got / $total 字节）：$inner"
            }
            if ($rt.IsCanceled) { throw "网络读取被取消（已收 $got / $total 字节）" }
            $read = $rt.Result
            if ($read -le 0) { break }
            $out.Write($buf, 0, $read)
            $got += $read
            if ($total -gt 0) {
                $pct = [int]($got * 100 / $total)
                if ($pct -ge $lastPct + 10) {
                    $lastPct = $pct
                    try { Set-Status "下载更新 $pct%" '31,78,156' } catch { }
                }
            }
            [System.Windows.Forms.Application]::DoEvents()
        }
        # 服务器没给 Content-Length（分块传输）时，$total 会是 -1，上面的字节数校验就失效了，
        # 断流会被当成正常结束 —— 这种情况下必须靠调用方拿 GitHub API 的 size 兜底
        if ($total -gt 0 -and $got -ne $total) { throw "下载不完整（$got / $total 字节）" }
        if ($total -le 0 -and $got -le 0) { throw "没有收到任何数据" }
    } finally {
        # 每个句柄单独兜住：任何一个 Dispose 抛异常都不能连累后面的释放，
        # 否则文件会被锁住，下一次推送直接失败
        if ($out)  { try { $out.Dispose() }  catch { } }
        if ($in)   { try { $in.Dispose() }   catch { } }
        if ($resp) { try { $resp.Dispose() } catch { } }
    }
}

function Check-TvUpdate {
    # 遍历 apps.json 里配置的每个应用：查 GitHub 最新 Release → 跟电视已装版本比 → 有新版就下载
    # 下载后解析 APK 里的包名做校验，匹配才进安装队列，最后统一问一次是否依次安装
    param([switch]$Auto)
    if (-not $script:Apps) { Load-UpdateApps }
    if (-not $script:Apps -or $script:Apps.Count -eq 0) {
        Add-Log "没有配置任何应用的更新地址（apps.json），跳过更新检查"
        return
    }
    if (-not (Connect-Device)) { Add-Log "  电视未连接，无法查版本，本次跳过" 'ERR'; return }

    $tvVerMap = Get-TVThirdPartyApps
    $gone = Sync-AppsWithTv $tvVerMap
    if ($gone -gt 0) { Add-Log "  已从配置里清掉 $gone 个电视上已卸载的应用，以后不再检查" 'OK' }
    if (-not $script:Apps -or $script:Apps.Count -eq 0) {
        Add-Log "配置里没有电视上实际存在的应用了，本次跳过"
        return
    }
    Add-Log "检查更新：共 $($script:Apps.Count) 个应用配置 ..." 'STEP'
    Add-Log "  读到电视应用版本 $($tvVerMap.Count) 个"
    Save-TvVerCache $tvVerMap
    $script:TvAbis = Get-TVAbiList
    if ($script:TvAbis.Count -gt 0) { Add-Log "  电视 CPU 架构：$($script:TvAbis -join '/')" }

    $found = @()
    $skipped = 0
    foreach ($app in $script:Apps) {
        $pkg = "$($app.Pkg)".Trim()
        $repo = "$($app.Repo)".Trim()
        if (-not $pkg) { continue }
        if (-not $repo) { $skipped++; continue }
        $tvVer = $tvVerMap[$pkg]
        if (-not $tvVer) { Add-Log "  跳过 $pkg：电视上没这个应用（或版本读不到）"; continue }
        $nm = "$($app.Name)".Trim()
        if (-not $nm) { $nm = Get-AppFriendlyName $pkg }
        $showName = if ($nm) { "$nm（$pkg）" } else { $pkg }
        Add-Log "  检查 $showName（当前 $tvVer）← $repo"
        try {
        $rel = $null
        # 「更新地址」现在支持三种形态，自动分流：
        #   1) owner/repo 或 github.com 链接   → GitHub Releases
        #   2) 普通下载页（HTML）              → 网页源，从 <a href="*.apk"> 抠直链
        #   3) APK 直链（允许 302 跳转）        → 直链源，下载后读包里的真实版本
        $isHttp   = ($repo -match '^https?://')
        $isGhLike = ($repo -match '(?i)github\.com') -or ($repo -match '^[A-Za-z0-9_.\-]+/[A-Za-z0-9_.\-]+/?$')
        $isDirect = $false
        if ($isHttp -and -not $isGhLike) { $isDirect = Test-UrlIsDirectApk $repo 12 }
        if ($isDirect) { Add-Log "    地址是 APK 直链，按直链源处理" }
        # 直链源一次就要下一个整包，失败重试意义不大，只试一次；另外两种便宜，可以重试
        $tries = 2
        if ($isDirect) { $tries = 1 }
        for ($i = 1; $i -le $tries; $i++) {
            try {
                if ($isDirect) { $rel = Get-LatestReleaseFromDirect $repo }
                elseif ($isHttp -and -not $isGhLike) { $rel = Get-LatestReleaseFromPage $repo }
                else { $rel = Get-LatestReleaseFor $repo }
                break
            }
            catch { Add-Log "    查询失败（第 $i 次）：$(Format-GhErr $_.Exception.Message)" 'ERR'; Wait-Ui 2000 }
        }
        if (-not $rel) { Add-Log "    查询没成功，跳过" 'ERR'; continue }
        $tag = "$($rel.tag_name)".Trim()
        if (-not $tag) { Add-Log "    发布信息里没有版本号，跳过" 'ERR'; continue }

        $all = @($rel.assets | Where-Object { $_.name -match '(?i)\.apk$' })
        if ($all.Count -eq 0) { Add-Log "    该发布下没有 APK 资产，跳过" 'ERR'; continue }

        # 按电视 CPU 架构先筛一遍：TCL 85Q10G 只有 armeabi-v7a（32 位），
        # arm64-v8a 的包装上去必失败，必须先把这类资产排掉
        $abis = @($script:TvAbis)
        if ($abis.Count -gt 0) {
            $has64 = @($abis | Where-Object { $_ -match '64' }).Count -gt 0
            $has32 = @($abis | Where-Object { $_ -match 'armeabi|v7a|arm32' }).Count -gt 0
            $picked = @($all | Where-Object {
                $n = $_.name
                $bad = $false
                if (-not $has64 -and ($n -match '(?i)arm64|v8a')) { $bad = $true }
                if (-not $has32 -and ($n -match '(?i)v7a|arm32|armeabi')) { $bad = $true }
                -not $bad
            })
            if ($picked.Count -gt 0) {
                if ($picked.Count -lt $all.Count) {
                    $dropped = @($all | Where-Object { $picked -notcontains $_ } | ForEach-Object { $_.name })
                    Add-Log "    按电视架构（$($abis -join '/')）排除：$($dropped -join ', ')"
                }
                $all = $picked
            }
        }

        $kw = "$($app.Keyword)".Trim()
        $apk = $null
        if ($kw) { $apk = $all | Where-Object { $_.name -match [regex]::Escape($kw) } | Select-Object -First 1 }
        if (-not $apk) {
            $apk = $all | Where-Object {
                $n = $_.name
                ($n -match '(?i)tv') -and ($n -notmatch '(?i)eu') -and ($n -notmatch '(?i)mobile') -and ($n -notmatch '(?i)parent')
            } | Select-Object -First 1
        }
        # 电视版通常叫 leanback，优先于 mobile
        if (-not $apk) { $apk = $all | Where-Object { $_.name -match '(?i)leanback' } | Select-Object -First 1 }
        if (-not $apk) { $apk = $all | Select-Object -First 1 }

        if ((Compare-VersionStr $tag $tvVer) -le 0) {
            Add-Log "    已是最新（$tvVer），无需更新" 'OK'
            continue
        }
        Add-Log "    发现新版：$tvVer → $tag（$($apk.name)）" 'OK'

        # 只登记，不下载：等用户确认后再下，点「否」不留任何文件。
        # 直链源例外 —— 它的版本号只能靠下载后读出来，包此刻已经在临时目录里，这里只记住路径。
        $localTmp = ''
        if ($rel.local_file) { $localTmp = "$($rel.local_file)" }
        $saveName = "$($apk.name)"
        if ($isDirect) {
            # 直链源用「应用名-v版本.apk」命名，比临时目录里的 direct-xxxx.apk 好认
            $base = $pkg
            if ($nm) { $base = $nm }
            $base = "$base" -replace '[\\/:*?"<>|]', '_'
            $saveName = "$base-v$tag.apk"
        }
        $found += [pscustomobject]@{ Pkg = $pkg; From = $tvVer; To = $tag; Url = $apk.browser_download_url; Name = $saveName; Size = $apk.size; Local = $localTmp }
        } catch {
            Add-Log "    检查 $pkg 出错：$($_.Exception.Message)" 'ERR'
        }
    }

    if ($skipped -gt 0) { Add-Log "  （$skipped 个应用没填更新地址，已跳过）" }
    if ($found.Count -eq 0) { Add-Log "全部检查完毕，没有需要更新的应用" 'OK'; return }

    $lines = ($found | ForEach-Object { "• $($_.Pkg)`r`n   $($_.From) → $($_.To)" }) -join "`r`n"
    $msg = "发现 $($found.Count) 个应用有新版本：`r`n`r`n$lines`r`n`r`n是否下载并依次安装到电视？`r`n（每个约 1 分钟，会短暂接管电视画面）"
    $ans = [System.Windows.Forms.MessageBox]::Show($msg, '发现新版本', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { Add-Log "已取消，本次没有下载任何安装包"; return }

    # 确认之后才下载，并逐个校验包名后加入队列
    $dir = $script:InboxDir
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    foreach ($f in $found) {
        $dest = Join-Path $dir $f.Name
        $needDl = $true
        if (Test-Path -LiteralPath $dest) {
            $len = (Get-Item -LiteralPath $dest).Length
            if ($f.Size -and $len -eq [long]$f.Size) {
                # 大小对上还要能正常打开：半截文件或残留句柄会被这里拦下来
                $usable = $false
                try { $chk = [System.IO.File]::Open($dest, 'Open', 'Read', 'ReadWrite'); $chk.Close(); $usable = $true } catch { $usable = $false }
                if ($usable) {
                    $needDl = $false
                    Add-Log "    本地已有完整安装包，跳过下载：$($f.Name)"
                } else {
                    Add-Log "    本地文件存在但被占用，重新下载：$($f.Name)" 'ERR'
                }
            } else {
                Add-Log "    本地文件大小不符（$len / $($f.Size)），重新下载：$($f.Name)" 'ERR'
            }
        }
        if ($needDl) {
            # 直链源上一步已经把包下到临时目录了，直接移过来，别重复下一次
            $srcTmp = "$($f.Local)"
            if ($srcTmp -and (Test-Path -LiteralPath $srcTmp)) {
                try {
                    # Move-Item -Force 覆盖不了已存在的目标文件，得先清掉旧的
                    if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force -ErrorAction Stop }
                    Move-Item -LiteralPath $srcTmp -Destination $dest -Force -ErrorAction Stop
                    Add-Log "    直接用刚下载的包，已移入待安装：$($f.Name)"
                    $needDl = $false
                } catch {
                    Add-Log "    临时包移动失败，改为重新下载：$($_.Exception.Message)" 'ERR'
                }
            }
        }
        if ($needDl) {
            Add-Log "    下载到：$dest"
            $ok = $false
            for ($i = 1; $i -le 3; $i++) {
                try { Download-UpdateFile -Url $f.Url -Dest $dest; $ok = $true; break }
                catch {
                    Add-Log "    下载失败（第 $i 次）：$($_.Exception.Message)" 'ERR'
                    # 半截文件必须删掉，否则下次会被当成「本地已有完整安装包」直接跳过
                    try { if (Test-Path -LiteralPath $dest) { Remove-Item -LiteralPath $dest -Force } } catch { }
                    Wait-Ui 3000
                }
            }
            if (-not $ok) { Add-Log "    下载没成功，跳过 $($f.Pkg)" 'ERR'; continue }
            # 分块传输时下载函数拿不到 Content-Length，断流会被当正常结束；
            # 这里用 GitHub API 报的资产大小再核一次，不符就删掉重来
            if ($f.Size) {
                $realLen = (Get-Item -LiteralPath $dest).Length
                if ($realLen -ne [long]$f.Size) {
                    Add-Log "    下载大小不符（实际 $realLen / 应为 $($f.Size) 字节），重新下载" 'ERR'
                    try { Remove-Item -LiteralPath $dest -Force -ErrorAction Stop } catch {
                        Add-Log "    半截文件删不掉，先跳过：$($_.Exception.Message)" 'ERR'
                        continue
                    }
                    $ok = $false
                    for ($j = 1; $j -le 2; $j++) {
                        try { Download-UpdateFile -Url $f.Url -Dest $dest; $ok = $true; break }
                        catch { Add-Log "    重新下载失败（第 $j 次）：$($_.Exception.Message)" 'ERR'; Wait-Ui 2000 }
                    }
                    if (-not $ok) { Add-Log "    还是没下完整，跳过 $($f.Pkg)" 'ERR'; continue }
                    $realLen = (Get-Item -LiteralPath $dest).Length
                    if ($realLen -ne [long]$f.Size) { Add-Log "    大小仍然不符（$realLen / $($f.Size)），跳过" 'ERR'; continue }
                }
            }
        }
        try { Set-Status '待机' '110,115,125' } catch { }

        # 关键校验：读 APK 里的真实包名，必须和配置的一致才装
        $realPkg = Get-ApkPackageName $dest
        if ($realPkg -and ($realPkg -ne $f.Pkg)) {
            Add-Log "    包名不匹配：APK 实际是 $realPkg，与配置的 $($f.Pkg) 不符，跳过" 'ERR'
            continue
        }
        if (-not $realPkg) { Add-Log "    没能读出 APK 包名，按文件名判断通过" }
        [void]$script:Queue.Add($dest)
        Add-Log "  已加入安装队列：$($f.Pkg) → $($f.To)" 'OK'
    }
}

function Install-One {
    param([string]$LocalPath)

    if (-not (Test-Path -LiteralPath $LocalPath)) {
        # 走到这里通常是队列里的重复项：包已经装完并归档改名了，属于正常收尾
        Add-Log "跳过（文件已归档或移走）：$(Split-Path -Leaf $LocalPath)"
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

    # 上次异常退出若留下无障碍备份，先补恢复
    Restore-PendingAccBackup | Out-Null

    # 1) 推送
    $ascii = [regex]::Replace([IO.Path]::GetFileNameWithoutExtension($LocalPath), '[^A-Za-z0-9\.\-_]', '-')
    if ($ascii.Length -gt 40) { $ascii = $ascii.Substring(0, 40) }
    if (-not $ascii) { $ascii = 'apk-' + (Get-Date -Format 'yyMMddHHmmss') }
    $remoteName = "$ascii.apk"
    $remotePath = "$($script:UsbApkDir)/$remoteName"

    Add-Log "推送安装包到电视 U 盘 ..." 'STEP'
    # 防御：先确认本地文件能正常读。上次下载/解析异常若残留句柄，adb push 会直接报
    # "opening ... locally failed: No such file or directory"，看着像文件没了，其实是被锁。
    try {
        $chk = [System.IO.File]::Open($LocalPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $chk.Close()
    } catch {
        Add-Log "  本地安装包被占用，无法推送：$($_.Exception.Message)" 'ERR'
        Add-Log "  处理办法：关闭本程序再重开，或重新下载这个包" 'ERR'
        return @{ OK = $false; Reason = '本地文件被占用' }
    }
    Invoke-Adb @('-s', $script:Dev, 'shell', "mkdir -p $($script:UsbApkDir)") | Out-Null
    Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
    # 不能用 adb 输出的 "1 file pushed" 判断成败：PS 5.1 把 stderr 按控制台宽度折行后，
    # 这行经常被切成 "1 file pu" + "shed"，正则必然匹配不到，于是明明推成功了也判失败。
    # 直接比对 U 盘上的字节数最可靠。
    $pushOk = $false
    for ($try = 1; $try -le 3; $try++) {
        Invoke-Adb @('-s', $script:Dev, 'push', $LocalPath, $remotePath) | Out-Null
        $rSize = (Invoke-Adb @('-s', $script:Dev, 'shell', "stat -c %s '$remotePath' 2>/dev/null")).Trim()
        if ($rSize -match '^\d+$' -and [long]$rSize -eq [long]$size) { $pushOk = $true; break }
        Add-Log "  U 盘上 $($rSize) 字节 / 本地 $($size) 字节，重试 ..." 'ERR'
        Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
        Wait-Ui 2000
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
    Wait-Ui 900

    # 关键：先把无障碍列表里所有第三方包摘掉，否则 force-stop 后系统立刻重绑拉起，
    # 它的家长锁界面又把电视卫士顶掉（「题了个题」就是这种情况）
    $suspPkgs = @(Suspend-ThirdPartyAccessibility)

    # 再停掉这些包（它们的界面往往正占着前台）以及当前占前台的第三方应用
    $skipPre = @('com.tcl.cyberui', 'com.android.systemui', 'com.android.launcher3', $script:Cfg.GuardPkg)
    $fgPre = Get-ForegroundPkg
    if ($fgPre -and ($skipPre -notcontains $fgPre)) { $suspPkgs += $fgPre }
    foreach ($pk in ($suspPkgs | Select-Object -Unique)) {
        if (-not $pk -or ($skipPre -contains $pk)) { continue }
        Add-Log "停掉「$pk」（本轮结束会自动拉回）"
        Invoke-Adb @('-s', $script:Dev, 'shell', "am force-stop $pk") | Out-Null
        if ($script:KilledPkgs -notcontains $pk) { $script:KilledPkgs += $pk }
        Wait-Ui 700
    }

    Invoke-Adb @('-s', $script:Dev, 'shell', "am force-stop $($script:Cfg.GuardPkg)") | Out-Null
    Wait-Ui 1000
    Invoke-Adb @('-s', $script:Dev, 'shell', "am start -n $($script:Cfg.GuardPkg)/.appmanager.activity.AppManagerActivity") | Out-Null
    Wait-Ui 2000
    [System.Windows.Forms.Application]::DoEvents()

    # 校验电视卫士是否真到前台；被别的应用顶住时：先试 HOME，仍不行才停掉它（记下来，装完负责拉起）
    $skipPkgs = @('com.tcl.cyberui', 'com.android.systemui', 'com.android.launcher3', $script:Cfg.GuardPkg)
    if ((Get-ForegroundPkg) -ne $script:Cfg.GuardPkg) {
        $fg = Get-ForegroundPkg
        if ($fg -and ($skipPkgs -notcontains $fg)) {
            Add-Log "电视卫士被「$fg」顶住前台，先回桌面再进 ..."
            Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 3') | Out-Null
            Wait-Ui 1200
            [System.Windows.Forms.Application]::DoEvents()
            Invoke-Adb @('-s', $script:Dev, 'shell', "am start -n $($script:Cfg.GuardPkg)/.appmanager.activity.AppManagerActivity") | Out-Null
            Wait-Ui 3000
            [System.Windows.Forms.Application]::DoEvents()
        }
        for ($try = 1; $try -le 3; $try++) {
            if ((Get-ForegroundPkg) -eq $script:Cfg.GuardPkg) { break }
            $fg = Get-ForegroundPkg
            if ($fg -and ($skipPkgs -notcontains $fg)) {
                # 先摘无障碍再停，否则会被立刻重绑拉起
                Suspend-AccessibilityForPackage $fg | Out-Null
                Add-Log "停掉顶住前台的「$fg」（本轮结束会自动拉回）"
                Invoke-Adb @('-s', $script:Dev, 'shell', "am force-stop $fg") | Out-Null
                if ($script:KilledPkgs -notcontains $fg) { $script:KilledPkgs += $fg }
                Wait-Ui 1200
            }
            Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 3') | Out-Null
            Wait-Ui 600
            Invoke-Adb @('-s', $script:Dev, 'shell', "am start -n $($script:Cfg.GuardPkg)/.appmanager.activity.AppManagerActivity") | Out-Null
            Wait-Ui 3000
            [System.Windows.Forms.Application]::DoEvents()
        }
        if ((Get-ForegroundPkg) -ne $script:Cfg.GuardPkg) {
            Add-Log "电视卫士仍无法到前台，本轮安装中止" 'ERR'
            foreach ($kp in $script:KilledPkgs) { Restart-KilledApp $kp | Out-Null }
            Restore-Accessibility | Out-Null
            Invoke-Adb @('-s', $script:Dev, 'shell', "rm -f '$remotePath'") | Out-Null
            return @{ OK = $false; Reason = '电视卫士无法启动（被其它应用占用前台）' }
        }
    }
    Wait-Ui 2000
    [System.Windows.Forms.Application]::DoEvents()
    Press 20 -Delay 500      # 让焦点落到左栏

    # 4) 应用安装 -> U 盘（快速路径：一次 adb 调用串完两步，省掉两次界面读取，每次约 2.5 秒）
    Add-Log "进入 应用安装 → U 盘 ..." 'STEP'
    $nodes = Get-Nodes
    $tIns = $nodes | Where-Object { $_.Text -eq '应用安装' } | Select-Object -First 1
    $foc = Get-Focused $nodes
    $fastSent = $false
    if ($tIns -and $foc) {
        $seq = New-Object 'System.Collections.Generic.List[int]'
        $dy = $tIns.CY - $foc.CY; $dx = $tIns.CX - $foc.CX
        if ([math]::Abs($dy) -gt 40) {
            $n = [math]::Min(4, [math]::Max(1, [int][math]::Round([math]::Abs($dy) / [math]::Max($foc.H, 50))))
            $k = if ($dy -gt 0) { 20 } else { 19 }
            for ($i = 0; $i -lt $n; $i++) { $seq.Add($k) }
        }
        if ([math]::Abs($dx) -gt 40) {
            $n2 = [math]::Min(4, [math]::Max(1, [int][math]::Round([math]::Abs($dx) / [math]::Max($foc.W, 50))))
            $k2 = if ($dx -gt 0) { 22 } else { 21 }
            for ($i = 0; $i -lt $n2; $i++) { $seq.Add($k2) }
        }
        $seq.Add(66)
        $seqText = ($seq | ForEach-Object { "$_" }) -join ' '
        # 磁盘列表里只有一个 U 盘：进「应用安装」后 RIGHT 一次 + ENTER 即可；sleep 在电视端执行，不多付 adb 开销
        Invoke-Adb @('-s', $script:Dev, 'shell', "input keyevent $seqText; sleep 1.3; input keyevent 22 66") | Out-Null
        $fastSent = $true
        Add-Log "  已一次发送：$seqText → 右 → 确认"
    }

    # 验证是否进了 U 盘根目录（看得到 APK 之类条目）；没进就回退到通用识别
    $inUsb = $false
    for ($i = 0; $i -lt 3; $i++) {
        Wait-Ui 700
        try { $nodes = Get-Nodes -Retry 2 } catch { $nodes = $null }
        if (-not $nodes) { continue }
        $txt = ($nodes | Where-Object { $_.Text } | ForEach-Object { $_.Text }) -join '|'
        if ($txt -match 'APK') { $inUsb = $true; break }
        if ($txt -notmatch 'GB/') { break }
        # 还停在磁盘列表：再确认一次
        if ($fastSent -and $i -eq 0) { PressMany -Keys @(22, 66) -Delay 900 }
    }
    if (-not $inUsb) {
        Add-Log "  快速路径未进 U 盘，改用通用识别 ..." 'ERR'
        Press 4 -Delay 400
        Press 4 -Delay 400
        NavTo '应用安装' -After 1000
        NavTo 'GB/' -Contains -After 1000      # U 盘容量文字，选中磁盘
        $nodes = $null
    }
    NavTo 'APK' -After 1500 -Grid -Nodes $nodes       # APK 文件夹（网格定位）

    # 5) 选中列表里的唯一 APK
    Add-Log "选中 APK 并安装 ..." 'STEP'
    Press 66 -Delay 1500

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
    Wait-Ui 6000
    for ($i = 0; $i -lt 20; $i++) {
        Wait-Ui 3000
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
        Restore-Accessibility | Out-Null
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
            Wait-Ui 3000
        }
    } catch { Add-Log "点「打开」失败：$($_.Exception.Message)" 'ERR' }

    # 9) 收尾界面（没启动应用时才退回桌面；启动了就把应用留在前台）
    if (-not $launched) {
        Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 4') | Out-Null
        Wait-Ui 800
        Invoke-Adb @('-s', $script:Dev, 'shell', 'input keyevent 3') | Out-Null
        Wait-Ui 1000
    }
    # 9.5) 先恢复无障碍（让系统把被停掉的应用重新拉起来），再核对进程
    Restore-Accessibility | Out-Null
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

# 载入多应用更新配置
Load-UpdateApps

function Get-TvVerCachePath {
    return (Join-Path $script:DataDir 'tv-versions.json')
}

function Load-TvVerCache {
    # 电视各应用的版本号缓存：把最后一次读到的版本存下来，
    # 下次打开「应用更新配置」不用再连电视重读一遍
    $p = Get-TvVerCachePath
    if (-not (Test-Path -LiteralPath $p)) { return @{ Time = ''; Versions = @{} } }
    try {
        $j = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        $m = @{}
        if ($j.Versions) {
            foreach ($prop in $j.Versions.PSObject.Properties) { $m[$prop.Name] = "$($prop.Value)" }
        }
        return @{ Time = "$($j.Time)"; Versions = $m }
    } catch { return @{ Time = ''; Versions = @{} } }
}

function Save-TvVerCache {
    param($Versions)
    if (-not $Versions -or $Versions.Count -eq 0) { return }
    try {
        $p = Get-TvVerCachePath
        $t = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        $obj = [pscustomobject]@{ Time = $t; Versions = $Versions }
        $json = $obj | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($p, $json, [System.Text.UTF8Encoding]::new($false))
        $script:TvVerCache = @{ Time = $t; Versions = $Versions }
    } catch { }
}

function Get-LabelCachePath {
    return (Join-Path $script:DataDir 'app-labels.json')
}

function Load-LabelCache {
    # 应用显示名缓存。读一次名字要把二十多兆 resources.arsc 拉到本地（1 MB/s 要 20 秒），
    # 但应用名基本不怎么会变，存下来下次直接用，只解析新装上或改过名的
    $script:LabelCache = @{}
    $p = Get-LabelCachePath
    if (-not (Test-Path -LiteralPath $p)) { return }
    try {
        $o = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($k in @($o.PSObject.Properties)) {
            $v = "$($k.Value)".Trim()
            if ($k.Name -and $v) { $script:LabelCache[$k.Name] = $v }
        }
    } catch { }
}

function Save-LabelCache {
    try {
        $json = ConvertTo-Json -InputObject $script:LabelCache -Depth 3
        [System.IO.File]::WriteAllText((Get-LabelCachePath), $json, [System.Text.UTF8Encoding]::new($false))
    } catch { Add-Log "保存应用名缓存失败：$($_.Exception.Message)" 'ERR' }
}


$script:TvVerCache = Load-TvVerCache
Load-LabelCache

# ---------- 无人值守入口 ----------
if ($Apk) {
    try { $r = Invoke-InstallJob $Apk; if (-not $r.OK) { exit 1 } }
    catch { Add-Log "失败：$($_.Exception.Message)" 'ERR'; exit 1 }
    exit 0
}

# ---------- GUI ----------
[System.Windows.Forms.Application]::EnableVisualStyles()

# 全局异常兜底：任何没被捕获的异常都写进日志，而不是只弹一个信息极少的系统对话框。
# ps2exe 无控制台模式下，未处理异常会弹「另一个进程正在使用此文件」这类 MessageBox，
# 没有行号也没有上下文，等于没法排查；这里把类型、消息、堆栈都落到日志里。
try {
    [System.Windows.Forms.Application]::add_ThreadException({
        param($s, $e)
        try {
            $ex = $e.Exception
            Add-Log "界面线程异常：$($ex.GetType().Name) - $($ex.Message)" 'ERR'
            if ($ex.StackTrace) { Add-Log ('  堆栈：' + ($ex.StackTrace -replace "`r?`n", ' | ')) 'ERR' }
            if ($ex.InnerException) { Add-Log ('  内层：' + $ex.InnerException.Message) 'ERR' }
        } catch { }
    })
} catch { }
try {
    [System.AppDomain]::CurrentDomain.add_UnhandledException({
        param($s, $e)
        try {
            $ex = $e.ExceptionObject
            Add-Log "未处理异常：$($ex.GetType().Name) - $($ex.Message)" 'ERR'
            if ($ex.StackTrace) { Add-Log ('  堆栈：' + ($ex.StackTrace -replace "`r?`n", ' | ')) 'ERR' }
            if ($ex.InnerException) { Add-Log ('  内层：' + $ex.InnerException.Message) 'ERR' }
        } catch { }
    })
} catch { }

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

# 检查更新
$btnUpd = New-Object System.Windows.Forms.Button
$btnUpd.Text = '检查更新'
$btnUpd.Location = New-Object System.Drawing.Point(632, 16)
$btnUpd.Size = New-Object System.Drawing.Size(124, 30)
$form.Controls.Add($btnUpd)

$btnUpd.Add_Click({
    if ($script:Busy) { [System.Windows.Forms.MessageBox]::Show('正在安装中，等这轮装完再检查。', '提示', 'OK', 'Information'); return }
    try { Check-TvUpdate } catch { Add-Log "检查更新出错：$($_.Exception.Message)" 'ERR' }
})

# 电视画面（scrcpy 镜像）
$btnScreen = New-Object System.Windows.Forms.Button
$btnScreen.Text = '电视画面'
$btnScreen.Location = New-Object System.Drawing.Point(764, 85)
$btnScreen.Size = New-Object System.Drawing.Size(124, 30)
$form.Controls.Add($btnScreen)

$btnScreen.Add_Click({
    try {
        if (-not $script:ScrcpyExe -or -not (Test-Path -LiteralPath $script:ScrcpyExe)) {
            [System.Windows.Forms.MessageBox]::Show(
                "找不到 scrcpy.exe。`r`n`r`n请把 scrcpy 文件夹放到程序目录下：`r`n$($script:Root)\scrcpy\scrcpy.exe",
                '电视画面', 'OK', 'Warning') | Out-Null
            return
        }
        if (@(Get-Process -Name 'scrcpy' -ErrorAction SilentlyContinue).Count -gt 0) {
            Add-Log '电视画面窗口已经在运行，切到那个窗口看就行' 'INFO'
            return
        }
        Invoke-Adb @('connect', $script:Dev) | Out-Null
        $scDir = Split-Path -Parent $script:ScrcpyExe
        # scrcpy 必须用同目录的 adb.exe；打包版没内嵌这三个文件（避免资源重名），这里从助手 adb 目录补齐
        try {
            $adbDir = Split-Path -Parent $script:Adb
            foreach ($n in @('adb.exe', 'AdbWinApi.dll', 'AdbWinUsbApi.dll')) {
                $dst = Join-Path $scDir $n
                if (-not (Test-Path -LiteralPath $dst)) {
                    $srcAdb = Join-Path $adbDir $n
                    if (Test-Path -LiteralPath $srcAdb) { Copy-Item -LiteralPath $srcAdb -Destination $dst -Force }
                }
            }
        } catch {}
        $scArgs = @('-s', $script:Dev, '--max-size', '1280', '--max-fps', '30', '--no-audio', '--window-title', '电视画面')
        # 用 scrcpy 自带的 noconsole.vbs 启动，避免弹出黑色控制台窗口；没有 vbs 时退回隐藏窗口方式
        $scVbs = Join-Path $scDir 'scrcpy-noconsole.vbs'
        if (Test-Path -LiteralPath $scVbs) {
            Start-Process -FilePath 'wscript.exe' -ArgumentList (@($scVbs) + $scArgs) -WorkingDirectory $scDir
        } else {
            Start-Process -FilePath $script:ScrcpyExe -ArgumentList $scArgs -WorkingDirectory $scDir -WindowStyle Hidden
        }
        Add-Log '已打开电视画面窗口，关掉那个窗口即停止镜像' 'OK'
    } catch {
        Add-Log "打开电视画面失败：$($_.Exception.Message)" 'ERR'
    }
})

# 历史安装记录
$btnHist = New-Object System.Windows.Forms.Button
$btnHist.Text = '历史安装记录'
$btnHist.Location = New-Object System.Drawing.Point(764, 16)
$btnHist.Size = New-Object System.Drawing.Size(124, 30)
$form.Controls.Add($btnHist)

# 应用更新配置
$btnApps = New-Object System.Windows.Forms.Button
$btnApps.Text = '应用更新配置'
$btnApps.Location = New-Object System.Drawing.Point(500, 16)
$btnApps.Size = New-Object System.Drawing.Size(124, 30)
$form.Controls.Add($btnApps)

$btnApps.Add_Click({
    $wf = New-Object System.Windows.Forms.Form
    $wf.Text = "电视应用更新配置  ——  v$($script:AppVersion)"
    $wf.Size = New-Object System.Drawing.Size(920, 604)
    $wf.StartPosition = 'CenterParent'
    $wf.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
    $wf.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $lblTip = New-Object System.Windows.Forms.Label
    $lblTip.Text = '更新地址三种填法：GitHub 仓库（owner/repo）、下载页网址、APK 直链；「资产关键字」用于多 APK 时挑一个，可留空'
    $lblTip.Location = New-Object System.Drawing.Point(14, 14)
    $lblTip.AutoSize = $true
    $lblTip.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
    $wf.Controls.Add($lblTip)

    $lblSearch = New-Object System.Windows.Forms.Label
    $lblSearch.Text = '搜索：'
    $lblSearch.Location = New-Object System.Drawing.Point(14, 43)
    $lblSearch.AutoSize = $true
    $wf.Controls.Add($lblSearch)

    $tbFind = New-Object System.Windows.Forms.TextBox
    $tbFind.Location = New-Object System.Drawing.Point(62, 38)
    $tbFind.Size = New-Object System.Drawing.Size(230, 26)
    $tbFind.BorderStyle = 'FixedSingle'
    $wf.Controls.Add($tbFind)
    $lblFind = New-Object System.Windows.Forms.Label
    $lblFind.Text = '← 输入「短剧」「红果」等关键字可快速筛行'
    $lblFind.Location = New-Object System.Drawing.Point(300, 43)
    $lblFind.AutoSize = $true
    $lblFind.ForeColor = [System.Drawing.Color]::FromArgb(150, 155, 165)
    $wf.Controls.Add($lblFind)

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point(12, 68)
    $grid.Size = New-Object System.Drawing.Size(880, 406)
    $grid.AllowUserToAddRows = $true
    $grid.AllowUserToDeleteRows = $true
    $grid.RowHeadersVisible = $false
    $grid.AutoSizeColumnsMode = 'Fill'
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = 'FixedSingle'
    $grid.EditMode = 'EditOnEnter'
    $grid.SelectionMode = 'FullRowSelect'
    $grid.MultiSelect = $true
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 238, 247)
    $grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    $grid.DefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(210, 228, 250)
    $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::Black
    [void]$grid.Columns.Add('Pkg', '包名')
    [void]$grid.Columns.Add('Name', '应用名')
    [void]$grid.Columns.Add('Ver', '当前版本')
    [void]$grid.Columns.Add('Repo', '更新地址（仓库 / 网页 / APK 直链）')
    [void]$grid.Columns.Add('Kw', '资产关键字')
    $grid.Columns[2].ReadOnly = $true
    $grid.Columns[0].FillWeight = 148
    $grid.Columns[1].FillWeight = 84
    $grid.Columns[2].FillWeight = 62
    $grid.Columns[3].FillWeight = 176
    $grid.Columns[4].FillWeight = 96
    $cacheVer = @{}
    if ($script:TvVerCache -and $script:TvVerCache.Versions) { $cacheVer = $script:TvVerCache.Versions }
    foreach ($a in $script:Apps) {
        $nm = if ($a.Name) { $a.Name } else { Get-AppFriendlyName $a.Pkg }
        $ver = ''
        if ($cacheVer.ContainsKey($a.Pkg)) { $ver = "$($cacheVer[$a.Pkg])" }
        [void]$grid.Rows.Add($a.Pkg, $nm, $ver, $a.Repo, $a.Keyword)
    }
    $script:AppGrid = $grid
    $wf.Controls.Add($grid)

    $tbFind.Add_TextChanged({
        $kw = $tbFind.Text.Trim().ToLower()
        foreach ($row in $script:AppGrid.Rows) {
            if ($row.IsNewRow) { continue }
            if (-not $kw) { $row.Visible = $true; continue }
            $pk = "$($row.Cells[0].Value)".ToLower()
            $nm = "$($row.Cells[1].Value)".ToLower()
            $row.Visible = ($pk.Contains($kw) -or $nm.Contains($kw))
        }
    })

    $lblCnt = New-Object System.Windows.Forms.Label
    $lblCnt.Text = '提示：先点「读取电视应用」把电视上的应用列出来，再逐个填更新地址'
    if ($script:TvVerCache -and $script:TvVerCache.Time -and $script:TvVerCache.Versions.Count -gt 0) {
        $lblCnt.Text = "当前版本为上次读取的结果（$($script:TvVerCache.Time)），点「读取电视应用」可刷新"
    }
    $lblCnt.Location = New-Object System.Drawing.Point(12, 482)
    $lblCnt.AutoSize = $false
    $lblCnt.Size = New-Object System.Drawing.Size(880, 24)
    $lblCnt.AutoEllipsis = $true
    $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
    $wf.Controls.Add($lblCnt)

    function Sync-GridToApps {
        $script:Apps = New-Object 'System.Collections.Generic.List[object]'
        foreach ($row in $script:AppGrid.Rows) {
            if ($row.IsNewRow) { continue }
            $p = "$($row.Cells[0].Value)".Trim()
            if (-not $p) { continue }
            $rp = "$($row.Cells[3].Value)".Trim()
            if (-not $rp) { continue }
            $script:Apps.Add([pscustomobject]@{
                Pkg     = $p
                Name    = "$($row.Cells[1].Value)".Trim()
                Repo    = $rp
                Keyword = "$($row.Cells[4].Value)".Trim()
            })
        }
        Save-UpdateApps
    }

    # 只看第三方应用：电视自带的那批 com.tcl.*（应用市场、用户中心、语音助手等 20 多个）
    # 用户不会给它们配更新，读名字纯耗时间，默认勾选直接跳过
    # 用按钮外观的 CheckBox：没有边框的勾选框浮在按钮行里，视觉重心和旁边按钮对不齐
    $chkThird = New-Object System.Windows.Forms.CheckBox
    $chkThird.Appearance = [System.Windows.Forms.Appearance]::Button
    $chkThird.FlatStyle = [System.Windows.Forms.FlatStyle]::System
    $chkThird.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $chkThird.Text = '✓ 只看第三方应用（隐藏电视自带）'
    $chkThird.Location = New-Object System.Drawing.Point(548, 512)
    $chkThird.Size = New-Object System.Drawing.Size(240, 32)
    $chkThird.Checked = $true
    $chkThird.Add_Click({
        if ($chkThird.Checked) { $chkThird.Text = '✓ 只看第三方应用（隐藏电视自带）' }
        else { $chkThird.Text = '只看第三方应用（隐藏电视自带）' }
    })
    $wf.Controls.Add($chkThird)

    $bRead = New-Object System.Windows.Forms.Button
    $bRead.Text = '读取电视应用'
    $bRead.Location = New-Object System.Drawing.Point(12, 512)
    $bRead.Size = New-Object System.Drawing.Size(124, 32)
    $bRead.Add_Click({
        try {
            # 读取期间在本窗口里逐步显示进度：主窗口状态栏在配置窗弹出时看不到
            $bRead.Enabled = $false
            $bRead.Text = '读取中…'
            $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(31,78,156)
            $lblCnt.Text = '正在连接电视 ...'
            try { $lblCnt.Refresh(); $wf.Refresh(); [System.Windows.Forms.Application]::DoEvents() } catch { }
            try { Set-Status '读取电视应用…' '31,78,156' } catch { }
            if (-not (Connect-Device)) {
                $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(192,57,43)
                $lblCnt.Text = '电视没连上：检查 IP 和网络后重试'
                [System.Windows.Forms.MessageBox]::Show('电视没连上，检查 IP 和网络。', '提示', 'OK', 'Warning')
                try { Set-Status '待机' '110,115,125' } catch { }
                return
            }
            $lblCnt.Text = '正在读取电视应用列表和版本号（约 5 秒）...'
            try { $lblCnt.Refresh(); $wf.Refresh(); [System.Windows.Forms.Application]::DoEvents() } catch { }
            $map = Get-TVThirdPartyApps -ThirdOnly:$chkThird.Checked
            if ($map.Count -eq 0) {
                # 读不到就保持原样，绝不能把表格清空导致配置丢失
                Add-Log '没读到电视上的应用，表格保持不变。请确认电视已开机、已开 ADB、和电脑在同一 WiFi' 'ERR'
                $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(192,57,43)
                $lblCnt.Text = '没读到电视上的应用，表格保持不变（检查电视是否开机、ADB 是否开启）'
                [System.Windows.Forms.MessageBox]::Show("没读到电视上的应用，表格没有改动。`r`n`r`n请确认：电视已开机、已开启 ADB 调试、和电脑在同一 WiFi。", '提示', 'OK', 'Warning')
                try { Set-Status '待机' '110,115,125' } catch { }
                return
            }
            try { Set-Status '读取应用名…' '31,78,156' } catch { }
            # 名字优先走缓存：解析一次要把二十多兆 resources.arsc 拉回本地，20 秒起步，
            # 但应用名基本不变，缓存过的直接用，只解析新装的
            if (-not $script:LabelCache) { Load-LabelCache }
            $labels = @{}
            $need = New-Object 'System.Collections.Generic.List[string]'
            foreach ($p in $map.Keys) {
                if ($script:LabelCache.ContainsKey($p) -and $script:LabelCache[$p]) { $labels[$p] = $script:LabelCache[$p] }
                else { $need.Add($p) }
            }
            $lblCnt.Text = "已读到 $($map.Count) 个应用，正在重建列表（$($need.Count) 个需解析名字）..."
            try { $lblCnt.Refresh(); $wf.Refresh(); [System.Windows.Forms.Application]::DoEvents() } catch { }

            $g = $script:AppGrid
            # 先把表格里已有的名字/更新地址/关键字记下来
            $old = @{}
            foreach ($row in $g.Rows) {
                if ($row.IsNewRow) { continue }
                $p = "$($row.Cells[0].Value)".Trim()
                if (-not $p) { continue }
                $old[$p] = @{
                    Name = "$($row.Cells[1].Value)".Trim()
                    Repo = "$($row.Cells[3].Value)".Trim()
                    Kw   = "$($row.Cells[4].Value)".Trim()
                }
            }
            # 表格严格按电视上现有的应用重建：卸载掉的不再显示，新装的补进来
            # 排序：用户自己装的排前面，TCL 系统组件（com.tcl.*）排后面
            try { $g.Rows.Clear() } catch { }
            $ordered = $map.Keys | Sort-Object @{ Expression = { if ("$_" -like 'com.tcl.*') { 1 } else { 0 } } }, @{ Expression = { "$_" } }
            foreach ($k in $ordered) {
                $builtin = Get-AppFriendlyName $k
                $tvnm = if ($labels.ContainsKey($k)) { $labels[$k] } else { '' }
                if (-not $tvnm) { $tvnm = $builtin }
                $nm = $tvnm
                $rp = ''
                $kw = ''
                if ($old.ContainsKey($k)) {
                    $rp = $old[$k].Repo
                    $kw = $old[$k].Kw
                    # 名字以电视上解析出来的为准（用户要的就是电视显示名）；
                    # 只有解析失败、拿到空值时才退回表格里原来的值
                    if (-not $nm) { $nm = $old[$k].Name }
                }
                [void]$g.Rows.Add($k, $nm, $map[$k], $rp, $kw)
            }
            Save-TvVerCache $map
            # 列表已经建好，先让用户看到，再去补那少数几个没名字的
            try { Set-Status '待机' '110,115,125' } catch { }
            $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(27,127,59)
            $lblCnt.Text = "已列出 $($map.Count) 个应用（$($script:TvVerCache.Time)）"
            try { $lblCnt.Refresh(); $wf.Refresh(); [System.Windows.Forms.Application]::DoEvents() } catch { }
            Add-Log "已读取电视应用 $($map.Count) 个" 'OK'

            if ($need.Count -gt 0) {
                $est = [int]([math]::Ceiling(4 + $need.Count * 0.25))
                $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(31,78,156)
                $lblCnt.Text = "正在解析 $($need.Count) 个新应用的名字（约 $est 秒）..."
                try { $lblCnt.Refresh(); $wf.Refresh(); [System.Windows.Forms.Application]::DoEvents() } catch { }
                Add-Log "正在从电视解析 $($need.Count) 个应用的显示名（约 $est 秒）…" 'STEP'
                $fresh = @{}
                try { $fresh = Get-TvAppLabels -Packages $need.ToArray() } catch { }
                if ($fresh.Count -gt 0) {
                    foreach ($k in $fresh.Keys) {
                        if ($fresh[$k]) { $script:LabelCache[$k] = "$($fresh[$k])" }
                    }
                    Save-LabelCache
                    # 只覆盖「空 / 包名 / 内置对照名」这三种占位值，用户手填的中文备注保留
                    foreach ($row in $g.Rows) {
                        if ($row.IsNewRow) { continue }
                        $p = "$($row.Cells[0].Value)".Trim()
                        if (-not $p -or -not $fresh.ContainsKey($p)) { continue }
                        $nmv = "$($fresh[$p])".Trim()
                        if (-not $nmv) { continue }
                        $cur = "$($row.Cells[1].Value)".Trim()
                        $builtin = Get-AppFriendlyName $p
                        if (-not $cur -or $cur -eq $p -or ($builtin -and $cur -eq $builtin)) {
                            $row.Cells[1].Value = $nmv
                        }
                    }
                    Add-Log "已补全 $($fresh.Count) 个应用名（已缓存，下次读取直接用）" 'OK'
                }
                $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(27,127,59)
                $lblCnt.Text = "读取完成（$($script:TvVerCache.Time)），共 $($map.Count) 个应用"
                try { $lblCnt.Refresh(); $wf.Refresh(); [System.Windows.Forms.Application]::DoEvents() } catch { }
            }
        } catch {
            $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(192,57,43)
            $lblCnt.Text = "读取出错：$($_.Exception.Message)"
            Add-Log "读取电视应用出错：$($_.Exception.Message)" 'ERR'
        } finally {
            $bRead.Enabled = $true
            $bRead.Text = '读取电视应用'
            try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        }
    })
    $wf.Controls.Add($bRead)

    $bSave = New-Object System.Windows.Forms.Button
    $bSave.Text = '保存配置'
    $bSave.Location = New-Object System.Drawing.Point(146, 512)
    $bSave.Size = New-Object System.Drawing.Size(96, 32)
    $bSave.Add_Click({
        $script:Apps = New-Object 'System.Collections.Generic.List[object]'
        foreach ($row in $script:AppGrid.Rows) {
            if ($row.IsNewRow) { continue }
            $p = "$($row.Cells[0].Value)".Trim()
            if (-not $p) { continue }
            $rp = "$($row.Cells[3].Value)".Trim()
            if (-not $rp) { continue }
            $script:Apps.Add([pscustomobject]@{
                Pkg     = $p
                Name    = "$($row.Cells[1].Value)".Trim()
                Repo    = $rp
                Keyword = "$($row.Cells[4].Value)".Trim()
            })
        }
        Save-UpdateApps
        [System.Windows.Forms.MessageBox]::Show("已保存 $($script:Apps.Count) 个应用（只保存填了更新地址的行）", '提示', 'OK', 'Information')
    })
    $wf.Controls.Add($bSave)

    $bCheck = New-Object System.Windows.Forms.Button
    $bCheck.Text = '检查并更新全部'
    $bCheck.Location = New-Object System.Drawing.Point(252, 512)
    $bCheck.Size = New-Object System.Drawing.Size(140, 32)
    $bCheck.Add_Click({
        # 先按表格内容落盘，再统一检查
        $script:Apps = New-Object 'System.Collections.Generic.List[object]'
        foreach ($row in $script:AppGrid.Rows) {
            if ($row.IsNewRow) { continue }
            $p = "$($row.Cells[0].Value)".Trim()
            if (-not $p) { continue }
            $rp = "$($row.Cells[3].Value)".Trim()
            if (-not $rp) { continue }
            $script:Apps.Add([pscustomobject]@{
                Pkg     = $p
                Name    = "$($row.Cells[1].Value)".Trim()
                Repo    = $rp
                Keyword = "$($row.Cells[4].Value)".Trim()
            })
        }
        Save-UpdateApps
        try { Check-TvUpdate } catch { Add-Log "检查更新出错：$($_.Exception.Message)" 'ERR' }
    })
    $wf.Controls.Add($bCheck)

    $bCloseA = New-Object System.Windows.Forms.Button
    $bCloseA.Text = '关闭'
    $bCloseA.Location = New-Object System.Drawing.Point(800, 512)
    $bCloseA.Size = New-Object System.Drawing.Size(92, 32)
    $bCloseA.Add_Click({ $this.Parent.Close() })
    $wf.Controls.Add($bCloseA)

    # 打开窗口后自动核对一遍电视实际状态：
    # 1) 电视上已卸载的应用直接从表格和 apps.json 里去掉；
    # 2) 应用名按电视实际解析结果刷新（只解析配置里这几个包，不拖慢）
    $script:syncT = New-Object System.Windows.Forms.Timer
    $script:syncT.Interval = 400
    $script:syncT.Add_Tick({
        $script:syncT.Stop()
        try {
            $st = (Invoke-Adb @('-s', $script:Dev, 'get-state')).Trim()
            if ($st -ne 'device') {
                Invoke-Adb @('connect', $script:Dev) | Out-Null
                Wait-Ui 900
                $st = (Invoke-Adb @('-s', $script:Dev, 'get-state')).Trim()
            }
            if ($st -ne 'device') { return }
            $map = Get-TVThirdPartyApps
            if ($map.Count -eq 0) { return }
            $g = $script:AppGrid
            $dead = New-Object 'System.Collections.Generic.List[object]'
            foreach ($row in $g.Rows) {
                if ($row.IsNewRow) { continue }
                $p = "$($row.Cells[0].Value)".Trim()
                if (-not $p) { continue }
                if (-not $map.Contains($p)) { $dead.Add($row) }
            }
            foreach ($r in $dead) { try { $g.Rows.Remove($r) } catch { } }
            $alive = 0
            foreach ($row in $g.Rows) { if (-not $row.IsNewRow) { $alive++ } }
            if ($dead.Count -gt 0) {
                [void](Sync-AppsWithTv $map)
                Add-Log "已移除电视上已卸载的 $($dead.Count) 个应用，并同步清理了 apps.json" 'OK'
            }

            # 应用名以电视上实际显示为准
            $pkgs = New-Object 'System.Collections.Generic.List[string]'
            foreach ($row in $g.Rows) {
                if ($row.IsNewRow) { continue }
                $p = "$($row.Cells[0].Value)".Trim()
                if ($p) { $pkgs.Add($p) }
            }
            $nameChanged = 0
            if ($pkgs.Count -gt 0) {
                # 先吃缓存，只解析缓存里没有的：窗口一打开就跑这段，全量解析会把界面卡十几秒
                if (-not $script:LabelCache) { Load-LabelCache }
                $labels = @{}
                $miss = New-Object 'System.Collections.Generic.List[string]'
                foreach ($p in $pkgs) {
                    if ($script:LabelCache.ContainsKey($p) -and $script:LabelCache[$p]) { $labels[$p] = $script:LabelCache[$p] }
                    else { $miss.Add($p) }
                }
                if ($miss.Count -gt 0) {
                    $fresh = @{}
                    try { $fresh = Get-TvAppLabels -Packages $miss.ToArray() } catch { }
                    if ($fresh.Count -gt 0) {
                        foreach ($k in $fresh.Keys) {
                            if ($fresh[$k]) { $labels[$k] = $fresh[$k]; $script:LabelCache[$k] = "$($fresh[$k])" }
                        }
                        Save-LabelCache
                    }
                }
                if ($labels -and $labels.Count -gt 0) {
                    foreach ($row in $g.Rows) {
                        if ($row.IsNewRow) { continue }
                        $p = "$($row.Cells[0].Value)".Trim()
                        if (-not $p) { continue }
                        if (-not $labels.ContainsKey($p)) { continue }
                        $tvnm = "$($labels[$p])".Trim()
                        $cur = "$($row.Cells[1].Value)".Trim()
                        # 手工写的中文备注（如「红果短剧 · Android 5 兼容版」）保留，只纠正英文名和空名
                        if ($tvnm -and $cur -ne $tvnm -and ($cur -eq '' -or $cur -notmatch '[\u4e00-\u9fa5]')) {
                            $row.Cells[1].Value = $tvnm
                            $nameChanged++
                        }
                    }
                    if ($nameChanged -gt 0) {
                        foreach ($a in $script:Apps) {
                            $p = "$($a.Pkg)".Trim()
                            if ($p -and $labels.ContainsKey($p)) {
                                $nmv = "$($labels[$p])".Trim()
                                $cur = "$($a.Name)".Trim()
                                if ($nmv -and $cur -ne $nmv -and ($cur -eq '' -or $cur -notmatch '[\u4e00-\u9fa5]')) { $a.Name = $nmv }
                            }
                        }
                        Save-UpdateApps
                        Add-Log "已按电视显示名刷新 $nameChanged 个应用的名称" 'OK'
                    }
                }
            }

            $tip = "已核对电视实际状态，列表里现有 $alive 个应用"
            if ($nameChanged -gt 0) { $tip = $tip + "，应用名已按电视刷新" }
            try { $lblCnt.Text = $tip + "；点「读取电视应用」可补上新装的并刷新版本" } catch { }
        } catch { }
    })
    $wf.Add_Shown({ $script:syncT.Start() })
    $wf.Add_FormClosed({ try { $script:syncT.Stop(); $script:syncT.Dispose() } catch { } try { if ($script:LogWriter) { $script:LogWriter.Flush(); $script:LogWriter.Close() } } catch { } })

    [void]$wf.ShowDialog($form)
})

$btnHist.Add_Click({
    $hf = New-Object System.Windows.Forms.Form
    $hf.Text = "历史安装记录  ——  v$($script:AppVersion)"
    $hf.Size = New-Object System.Drawing.Size(840, 500)
    $hf.StartPosition = 'CenterParent'
    $hf.BackColor = [System.Drawing.Color]::FromArgb(246, 247, 249)
    $hf.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Location = New-Object System.Drawing.Point(12, 12)
    $grid.Size = New-Object System.Drawing.Size(800, 396)
    $grid.ReadOnly = $true
    $grid.AllowUserToAddRows = $false
    $grid.AllowUserToDeleteRows = $false
    $grid.AllowUserToResizeRows = $false
    $grid.RowHeadersVisible = $false
    $grid.AutoSizeColumnsMode = 'Fill'
    $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.BorderStyle = 'FixedSingle'
    $grid.SelectionMode = 'FullRowSelect'
    $grid.MultiSelect = $false
    $grid.EnableHeadersVisualStyles = $false
    $grid.ColumnHeadersDefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(232, 238, 247)
    $grid.ColumnHeadersDefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    $grid.DefaultCellStyle.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(210, 228, 250)
    $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::Black
    foreach ($h in @('时间', 'APK 文件', '包名', '版本', '结果', '耗时(秒)', '备注')) {
        [void]$grid.Columns.Add($h, $h)
    }
    $grid.Columns[0].FillWeight = 148
    $grid.Columns[1].FillWeight = 175
    $grid.Columns[2].FillWeight = 132
    $grid.Columns[3].FillWeight = 52
    $grid.Columns[4].FillWeight = 50
    $grid.Columns[5].FillWeight = 56
    $grid.Columns[6].FillWeight = 100

    $rows = Read-HistoryRows
    foreach ($r in $rows) {
        $idx = $grid.Rows.Add()
        for ($c = 0; $c -lt [math]::Min($r.Count, 7); $c++) { $grid.Rows[$idx].Cells[$c].Value = "$($r[$c])" }
        if ($r.Count -ge 5 -and $r[4] -eq '成功') { $grid.Rows[$idx].DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(20, 120, 60) }
        elseif ($r.Count -ge 5 -and $r[4] -eq '失败') { $grid.Rows[$idx].DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(190, 40, 40) }
    }
    if ($grid.Rows.Count -gt 0) { $grid.FirstDisplayedScrollingRowIndex = $grid.Rows.Count - 1 }
    $hf.Controls.Add($grid)

    $lblCnt = New-Object System.Windows.Forms.Label
    $lblCnt.Text = "共 $($grid.Rows.Count) 条"
    $lblCnt.Location = New-Object System.Drawing.Point(12, 420)
    $lblCnt.AutoSize = $true
    $lblCnt.ForeColor = [System.Drawing.Color]::FromArgb(110, 115, 125)
    $hf.Controls.Add($lblCnt)

    $bOpen = New-Object System.Windows.Forms.Button
    $bOpen.Text = '用 Excel 打开'
    $bOpen.Location = New-Object System.Drawing.Point(486, 414)
    $bOpen.Size = New-Object System.Drawing.Size(116, 30)
    $bOpen.Add_Click({ try { Start-Process (Get-HistoryPath) } catch { } })
    $hf.Controls.Add($bOpen)

    $bClear = New-Object System.Windows.Forms.Button
    $bClear.Text = '清空记录'
    $bClear.Location = New-Object System.Drawing.Point(610, 414)
    $bClear.Size = New-Object System.Drawing.Size(94, 30)
    $bClear.Add_Click({
        if ([System.Windows.Forms.MessageBox]::Show('确定清空全部历史安装记录？', '确认', 'YesNo', 'Question') -ne 'Yes') { return }
        try { Remove-Item -LiteralPath (Get-HistoryPath) -Force -ErrorAction SilentlyContinue } catch { }
        $this.Parent.Close()
    })
    $hf.Controls.Add($bClear)

    $bClose = New-Object System.Windows.Forms.Button
    $bClose.Text = '关闭'
    $bClose.Location = New-Object System.Drawing.Point(712, 414)
    $bClose.Size = New-Object System.Drawing.Size(100, 30)
    $bClose.Add_Click({ $this.Parent.Close() })
    $hf.Controls.Add($bClose)

    [void]$hf.ShowDialog($form)
})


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
$script:CurrentFile = ''   # 当前正在处理的文件，用来挡住重复拖入

function Test-AlreadyQueued {
    # 同一个包正在装、或已经在队列里时，不再重复排一次。
    # 重复项本身不会多装，但第一次装完会把包归档改名，剩下那条就指向不存在的路径，
    # 日志尾巴就会冒出一句「跳过：文件不存在」，看着像出错。
    param([string]$Path)
    $full = "$Path"
    if (-not $full) { return $false }
    if ($script:CurrentFile -and $full.ToLower() -eq "$($script:CurrentFile)".ToLower()) { return $true }
    foreach ($q in $script:Queue) {
        if ("$q".ToLower() -eq $full.ToLower()) { return $true }
    }
    return $false
}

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
    # -ErrorAction Stop：Move-Item 默认把「文件被占用」当非终止错误，try/catch 接不住
    # 失败包刚跑完一轮安装，句柄可能还没放干净，给它几次机会
    $moved = $false
    for ($k = 1; $k -le 3; $k++) {
        try {
            Move-Item -LiteralPath $file -Destination $dest -Force -ErrorAction Stop
            $moved = $true
            break
        } catch {
            if ($k -lt 3) { Wait-Ui 1200 } else { Add-Log "失败包移动不了（可能被占用）：$($_.Exception.Message)" 'ERR' }
        }
    }
    if ($moved) { Add-Log "已把失败包移到：$dest" 'ERR' }
}

function Archive-Done {
    param([string]$file)
    if (-not (Test-Path -LiteralPath $file)) { return }
    $inbox = $script:InboxDir.TrimEnd('\')
    if (-not ($file.ToLower().StartsWith($inbox.ToLower()))) { return }   # 拖拽进来的就留在原处
    $dir = Join-Path $script:InboxDir '_已安装'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $dest = Join-Path $dir ((Get-Date -Format 'MMdd-HHmm-') + (Split-Path -Leaf $file))
    $moved = $false
    for ($k = 1; $k -le 3; $k++) {
        try {
            Move-Item -LiteralPath $file -Destination $dest -Force -ErrorAction Stop
            $moved = $true
            break
        } catch {
            if ($k -lt 3) { Wait-Ui 1200 } else { Add-Log "安装包归档失败（可能被占用）：$($_.Exception.Message)" 'ERR' }
        }
    }
    if ($moved) { Add-Log "安装包已归档到：$dest" }
}

function Pump-Queue {
    if ($script:Busy -or $script:Queue.Count -eq 0) { return }
    $script:Busy = $true
    while ($script:Queue.Count -gt 0) {
        $file = $script:Queue[0]
        [void]$script:Queue.RemoveAt(0)
        # 文件已被归档/移走时直接收尾，不当作失败报错
        if (-not (Test-Path -LiteralPath $file)) {
            Add-Log "跳过（文件已归档或移走）：$(Split-Path -Leaf $file)"
            continue
        }
        $script:CurrentFile = "$file"
        try {
            Set-Status '处理中…' '31,78,156'
            $r = Invoke-InstallJob $file
            if ($r.OK) { Archive-Done $file; Set-Status "完成：$($r.Pkg) $($r.Version)" '27,127,59' }
            else       { Move-FailedFile $file; Set-Status "失败：$($r.Reason)" '192,57,43' }
        } catch {
            Add-Log "失败：$($_.Exception.Message)" 'ERR'
            Move-FailedFile $file
            Set-Status '失败，请看日志' '192,57,43'
        }
        $script:CurrentFile = ''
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
            $full = "$p"
            try { $full = (Get-Item -LiteralPath "$p").FullName } catch { }
            $leaf = Split-Path -Leaf $full
            if (Test-AlreadyQueued $full) {
                Add-Log "已在安装或已在队列里，忽略重复拖入：$leaf"
                continue
            }
            [void]$script:Queue.Add($full)
            Add-Log "已加入队列：$leaf"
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
            $script:InboxSeen.Remove($key)
            $script:Done[$key] = $true
            if (Test-AlreadyQueued $key) { continue }   # 拖入时已经排过，别再排一遍
            [void]$script:Queue.Add($key)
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

    # 打开后不再自动检查更新，改为用户点「检查更新」手动触发
    # （自动检查会占用 adb 和网络，电视没开机时还会刷一堆失败日志）
})

[void]$form.ShowDialog()


