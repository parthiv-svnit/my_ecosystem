; Inno Setup script: builds dist\Ecosystem-Setup.exe from dist\Ecosystem-Windows
; (build.py runs this automatically when Inno Setup 6 is installed)

[Setup]
AppName=Ecosystem
AppVersion=3.0.0
AppPublisher=Ecosystem
DefaultDirName={localappdata}\Programs\Ecosystem
DefaultGroupName=Ecosystem
PrivilegesRequired=lowest
OutputDir=dist
OutputBaseFilename=Ecosystem-Setup
SetupIconFile=my_ecosystem\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\Ecosystem.exe
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes

[Files]
Source: "dist\Ecosystem-Windows\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion

[Icons]
Name: "{group}\Ecosystem"; Filename: "{app}\Ecosystem.exe"
Name: "{userdesktop}\Ecosystem"; Filename: "{app}\Ecosystem.exe"; Tasks: desktopicon
Name: "{userappdata}\Microsoft\Windows\SendTo\Ecosystem (send to my devices)"; Filename: "{app}\Ecosystem.exe"

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"
Name: "autostart"; Description: "Start Ecosystem with Windows (in the tray)"

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "Ecosystem"; ValueData: """{app}\Ecosystem.exe"" --minimized"; Tasks: autostart; Flags: uninsdeletevalue

[Run]
Filename: "{app}\Ecosystem.exe"; Description: "Start Ecosystem"; Flags: nowait postinstall skipifsilent
