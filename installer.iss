; Inno Setup script: builds dist\Ecosystem-Setup.exe from dist\Ecosystem-Windows
; (build.py runs this automatically when Inno Setup 6 is installed, and passes
; /DAppVersion=<version from pubspec.yaml>).
;
; A per-user install (no administrator rights needed): the app, Start-menu and
; desktop shortcuts, start with Windows (in the tray), and Explorer's
; right-click "Send with Ecosystem" plus "Send to > Ecosystem" for files and folders.

#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif

[Setup]
AppId={{12F7469A-E46B-4831-AB0B-C208B5B83F60}
AppName=Ecosystem
AppVersion={#AppVersion}
AppVerName=Ecosystem {#AppVersion}
VersionInfoVersion={#AppVersion}
AppPublisher=Ecosystem
AppComments=Use your Android phone and Windows PC as one setup: screens, control, sound and files.
DefaultDirName={localappdata}\Programs\Ecosystem
DefaultGroupName=Ecosystem
DisableProgramGroupPage=yes
DisableDirPage=auto
PrivilegesRequired=lowest
OutputDir=dist
OutputBaseFilename=Ecosystem-Setup
SetupIconFile=my_ecosystem\windows\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\Ecosystem.exe
UninstallDisplayName=Ecosystem
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
; The app is closed by [Code] below (it hides in the tray, so asking it to close isn't enough).
CloseApplications=no
RestartApplications=no

[Files]
Source: "dist\Ecosystem-Windows\*"; DestDir: "{app}"; Flags: recursesubdirs ignoreversion createallsubdirs

[InstallDelete]
; files of an older version that this one no longer ships
Type: filesandordirs; Name: "{app}\engine"

[UninstallDelete]
; "Ecosystem Camera" (a phone as webcam) runs from a copy here (engine\webcam.py)
Type: filesandordirs; Name: "{localappdata}\Ecosystem\camera"

[Icons]
Name: "{group}\Ecosystem"; Filename: "{app}\Ecosystem.exe"
Name: "{group}\Uninstall Ecosystem"; Filename: "{uninstallexe}"
Name: "{userdesktop}\Ecosystem"; Filename: "{app}\Ecosystem.exe"; Tasks: desktopicon
Name: "{usersendto}\Ecosystem"; Filename: "{app}\Ecosystem.exe"; Tasks: explorer

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"
Name: "autostart"; Description: "Start Ecosystem with Windows (hidden in the tray, so your devices can always reach this PC)"
Name: "explorer"; Description: "Add ""Send with Ecosystem"" to the right-click menu of files and folders"

[Registry]
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "Ecosystem"; ValueData: """{app}\Ecosystem.exe"" --minimized"; Tasks: autostart; Flags: uninsdeletevalue
; turned off in Task Manager before: installing with the task ticked turns it back on
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"; ValueName: "Ecosystem"; ValueType: none; Flags: deletevalue; Tasks: autostart
; right-click > Send with Ecosystem (Windows 11: under "Show more options")
Root: HKCU; Subkey: "Software\Classes\*\shell\EcosystemSend"; ValueType: string; ValueName: ""; ValueData: "Send with Ecosystem"; Tasks: explorer; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\EcosystemSend"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\Ecosystem.exe"",0"; Tasks: explorer
Root: HKCU; Subkey: "Software\Classes\*\shell\EcosystemSend"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Player"; Tasks: explorer
Root: HKCU; Subkey: "Software\Classes\*\shell\EcosystemSend\command"; ValueType: string; ValueName: ""; ValueData: """{app}\Ecosystem.exe"" ""%1"""; Tasks: explorer
Root: HKCU; Subkey: "Software\Classes\Directory\shell\EcosystemSend"; ValueType: string; ValueName: ""; ValueData: "Send with Ecosystem"; Tasks: explorer; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Directory\shell\EcosystemSend"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\Ecosystem.exe"",0"; Tasks: explorer
Root: HKCU; Subkey: "Software\Classes\Directory\shell\EcosystemSend"; ValueType: string; ValueName: "MultiSelectModel"; ValueData: "Player"; Tasks: explorer
Root: HKCU; Subkey: "Software\Classes\Directory\shell\EcosystemSend\command"; ValueType: string; ValueName: ""; ValueData: """{app}\Ecosystem.exe"" ""%1"""; Tasks: explorer

; "Ecosystem Camera": the app registers it for this user when a phone is used as the webcam;
; uninstalling takes it out of apps' camera lists
Root: HKCU; Subkey: "Software\Classes\CLSID\{{79D2820C-3DF9-4CCB-8D41-2807AA219C54}"; Flags: uninsdeletekey dontcreatekey
Root: HKCU; Subkey: "Software\Classes\CLSID\{{860BB310-5D01-11D0-BD3B-00A0C911CE86}\Instance\{{79D2820C-3DF9-4CCB-8D41-2807AA219C54}"; Flags: uninsdeletekey dontcreatekey

[Run]
Filename: "{app}\Ecosystem.exe"; Description: "Start Ecosystem"; Flags: nowait postinstall skipifsilent

[Code]
{ Ecosystem keeps running in the tray, with its screen engine and adb server next to it:
  files in use can't be replaced. Stop everything that runs from the app folder, and
  any other running copy of the app (only one can run at a time). }
procedure StopEcosystem();
var
  Code: Integer;
  Dir: String;
begin
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM Ecosystem.exe', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Exec(ExpandConstant('{sys}\taskkill.exe'), '/F /IM ecosystem-engine.exe', '', SW_HIDE, ewWaitUntilTerminated, Code);
  Dir := ExpandConstant('{app}') + '\';
  StringChangeEx(Dir, '''', '''''', True);
  Exec('powershell.exe',
    '-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "Get-Process | Where-Object { $_.Path -and ' +
    '$_.Path.StartsWith(''' + Dir + ''', [StringComparison]::OrdinalIgnoreCase) } | Stop-Process -Force"',
    '', SW_HIDE, ewWaitUntilTerminated, Code);
  Sleep(500);
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  StopEcosystem();
  Result := '';
end;

function InitializeUninstall(): Boolean;
begin
  StopEcosystem();
  Result := True;
end;
