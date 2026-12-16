#define MyAppName "FlTraeRelay"
#define MyAppVersion "1.5.1"

[Setup]
AppId={{8F6D4E2A-7C3B-4A5D-9E1F-2B3C4D5E6F70}
AppName={#MyAppName}
AppVersion={#MyAppVersion}
AppPublisher=imalti0r
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
UninstallDisplayIcon={app}\fltrae_relay.exe
OutputDir=..\dist_stage
OutputBaseFilename=FlTraeRelay-v{#MyAppVersion}-setup-win-x64
Compression=lzma2
SolidCompression=yes
ArchitecturesInstallIn64BitMode=x64compatible
PrivilegesRequired=lowest
WizardStyle=modern

[Languages]
Name: "chinesesimplified"; MessagesFile: "compiler:Languages\ChineseSimplified.isl"

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加任务："

[Files]
Source: "..\dist_stage\FlTraeRelay\*"; DestDir: "{app}"; Flags: recursesubdirs createallsubdirs

[Icons]
Name: "{group}\{#MyAppName}"; Filename: "{app}\fltrae_relay.exe"
Name: "{group}\卸载 {#MyAppName}"; Filename: "{uninstallexe}"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\fltrae_relay.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\fltrae_relay.exe"; Description: "启动 {#MyAppName}"; Flags: nowait postinstall skipifsilent
