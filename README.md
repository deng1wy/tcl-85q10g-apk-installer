# TCL 85Q10G APK 安装助手

把 APK 拖进窗口，自动完成「拷到电视 U 盘 → 电视卫士应用安装 → 确认安装 → 清理 U 盘包」的 Windows 小工具。

## 背景

TCL 电视（电视卫士 `com.tcl.guard`）的系统把 `pm install` / `adb install` 禁死了：
`pm install-create` 直接返回 `install_switch_flag: 0` 和 `install apk has be disabled from pm by system default!`。
所以装第三方 APK 只能走「U 盘 + 电视卫士 → 应用安装」的界面流程，人工点十几个遥控键。

本工具用 adb + uiautomator 把这套流程自动化。

## 功能

- 拖拽 / 选择 APK，自动排队逐个安装
- 自动推送 U 盘 + MD5 校验（中文文件名自动转 ASCII 短名，避开 adbd 中断）
- 自动清理 U 盘 APK 目录旧残留，保证列表里只有一个包
- 电视卫士界面自动导航：应用管理 → 应用安装 → U 盘 → APK 目录 → 选中包
  - 用遥控键 `input keyevent` 做焦点位移（该机型 `input tap` 在首页无效）
  - `uiautomator dump` + 网格坐标兜底
- 「该应用未被认证」提示自动点「安装」
- 安装前后用 `dumpsys package` 对比，确认到底哪个包被更新，读出 `versionName` 和 `lastUpdateTime`
- 装完删除 U 盘安装包，本机源文件保留（如需连本机一起删，命令行加 `-DeleteLocal`）
- 一键清理「待安装」：安装包、`_已安装` 归档、`_失败` 记录，带确认框

单轮耗时约 75~115 秒。

## 环境要求

- Windows 10 / 11，PowerShell 5.1 或 PowerShell 7
- 电视和电脑在同一局域网，电视已开启「ADB 调试」
- U 盘插在电视上，挂载路径默认 `/storage/0000-0000`
- adb（platform-tools）；或直接用打包好的 exe（内置 adb）

## 从源码运行

```powershell
# 直接跑 GUI
powershell -ExecutionPolicy Bypass -File .\装机助手.ps1

# 无人值守装一个包
powershell -ExecutionPolicy Bypass -File .\装机助手.ps1 -Apk "D:\downloads\app.apk"
```

首次运行会在脚本同级目录生成 `config.json`、`待安装`、`日志`。

## 配置项（config.json）

| 字段 | 说明 |
| --- | --- |
| DeviceIp | 电视局域网 IP，例如 192.168.1.100 |
| AdbPath | adb 路径；找不到会自动尝试内置 adb 或 PATH 里的 adb |
| UsbApkDir | 电视上 U 盘的 APK 目录 |
| GuardPkg | 电视卫士包名，TCL 一般是 com.tcl.guard |

## 打包成单文件 exe

用 [ps2exe](https://github.com/MScholtes/PS2EXE)：

```powershell
Import-Module .\ps2exe.psd1
$emb = @{
    '%TEMP%\TCL85Q10G装机助手\adb.exe'          = 'C:\platform-tools\adb.exe'
    '%TEMP%\TCL85Q10G装机助手\AdbWinApi.dll'    = 'C:\platform-tools\AdbWinApi.dll'
    '%TEMP%\TCL85Q10G装机助手\AdbWinUsbApi.dll' = 'C:\platform-tools\AdbWinUsbApi.dll'
}
Invoke-ps2exe -inputFile .\装机助手.ps1 -outputFile .\TCL 85Q10G APK安装助手.exe `
    -noConsole -x64 -embedFiles $emb -iconFile .\icon.ico
```

注意：`-embedFiles` 要传哈希表（目标路径 = 源路径），`-noConsole` 模式下没有控制台，adb 的中文输出需要靠 `pull` 回本地再按 UTF-8 读，脚本里已经这么处理。

## 已知限制

- 电视卫士界面改版会导致导航失败，日志会写明卡在哪个文字上
- 只在 TCL 85Q10G（Android 9，`tcl_m7642`）上实测过；其它 TCL 机型路径类似，坐标靠 uiautomator 动态算，一般也能用
- 安装包版本不能低于电视上已装版本，系统拒绝降级
- 别在安装过程中用遥控器操作电视

## 许可

个人自用工具，随意取用。
