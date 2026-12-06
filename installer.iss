#define AppName "TCL 85Q10G APK安装助手"
#define AppVersion "1.0.0"
#define AppExeName "TCL 85Q10G APK安装助手.exe"

[Setup]
AppId={{8F3C2A10-6B4D-4E21-9A7C-5D1E8B2F4A63}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=deng1wy
DefaultDirName={autopf}\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
OutputDir=E:\豆包项目\TV装机助手\发布
OutputBaseFilename=TCL-85Q10G-APK-Installer-v{#AppVersion}-setup
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=lowest
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayIcon={app}\{#AppExeName}
SetupLogging=yes

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加任务："
Name: "installadb"; Description: "安装 ADB 工具（约 8.5 MB）——连接和控制电视必需"; GroupDescription: "组件选择："; Flags: checkedonce
Name: "installscrcpy"; Description: "安装电视画面组件 scrcpy（约 26 MB）——镜像电视画面用"; GroupDescription: "组件选择："; Flags: checkedonce

[Files]
Source: "E:\豆包项目\TV装机助手\TCL 85Q10G APK安装助手-无ADB版.exe"; DestDir: "{app}"; DestName: "{#AppExeName}"; Flags: ignoreversion
Source: "E:\豆包项目\TV装机助手\adb\adb.exe"; DestDir: "{app}\adb"; Flags: ignoreversion; Tasks: installadb
Source: "E:\豆包项目\TV装机助手\adb\AdbWinApi.dll"; DestDir: "{app}\adb"; Flags: ignoreversion; Tasks: installadb
Source: "E:\豆包项目\TV装机助手\adb\AdbWinUsbApi.dll"; DestDir: "{app}\adb"; Flags: ignoreversion; Tasks: installadb
Source: "E:\豆包项目\TV装机助手\scrcpy\*"; DestDir: "{app}\scrcpy"; Flags: ignoreversion recursesubdirs; Excludes: "adb.exe,AdbWinApi.dll,AdbWinUsbApi.dll,scrcpy.exe.orig"; Tasks: installscrcpy

[Icons]
Name: "{group}\{#AppName}"; Filename: "{app}\{#AppExeName}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExeName}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExeName}"; Description: "启动 {#AppName}"; Flags: nowait postinstall skipifsilent
