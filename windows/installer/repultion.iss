; Compiled by tool/build_windows_installer.ps1 using Inno Setup 7.1.1

#ifndef AppVersion
  #error AppVersion is not defined
#endif
#ifndef BuildDir
  #error BuildDir is not defined
#endif
#ifndef OutputDir
  #define OutputDir "."
#endif

#if Pos("+", AppVersion) > 0
  #define _VersionNoBuild Copy(AppVersion, 1, Pos("+", AppVersion) - 1)
#else
  #define _VersionNoBuild AppVersion
#endif
#if Pos("-", _VersionNoBuild) > 0
  #define VersionInfoVer Copy(_VersionNoBuild, 1, Pos("-", _VersionNoBuild) - 1)
#else
  #define VersionInfoVer _VersionNoBuild
#endif

[Setup]
; Fixed GUID — never change: matches kRepultionInnoAppId in lib/core/updates/releases.dart
; so the Windows Registry Uninstall key stays {8F3B4D92-6C1E-4A7B-9E25-3D7A1C4E8B6F}_is1.
AppId={{8F3B4D92-6C1E-4A7B-9E25-3D7A1C4E8B6F}
AppName=Repultion
AppVersion={#AppVersion}
AppVerName=Repultion {#AppVersion}
AppPublisher=Gazyava Technologies LTD
AppPublisherURL=https://github.com/Gazyava-Technologies-LTD/Repultion
AppSupportURL=https://github.com/Gazyava-Technologies-LTD/Repultion/issues
AppUpdatesURL=https://github.com/Gazyava-Technologies-LTD/Repultion/releases
VersionInfoVersion={#VersionInfoVer}
DefaultDirName={autopf}\Repultion
DefaultGroupName=Repultion
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
CloseApplications=force
CloseApplicationsFilter=*.exe,*.dll
RestartApplications=no
ShowLanguageDialog=no
WizardStyle=modern
SetupIconFile=..\runner\resources\app_icon.ico
UninstallDisplayIcon={app}\repultion.exe
UninstallDisplayName=Repultion
OutputDir={#OutputDir}
OutputBaseFilename=Repultion-windows-x64-setup
Compression=lzma2/max
SolidCompression=yes

[Languages]
Name: "en"; MessagesFile: "compiler:Default.isl"
Name: "ru"; MessagesFile: "compiler:Languages\Russian.isl"

[CustomMessages]
en.RemoveUserData=Also delete Repultion settings, account profiles, and managed backend data?%n%nA portable copy of Repultion on this computer uses the same data. Choose No if you plan to reinstall Repultion.
ru.RemoveUserData=Удалить также настройки, профили аккаунтов и загруженные бэкенды Repultion?%n%nПортабельная копия Repultion на этом компьютере использует те же данные. Выберите «Нет», если планируете установить Repultion снова.

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\Repultion"; Filename: "{app}\repultion.exe"
Name: "{autodesktop}\Repultion"; Filename: "{app}\repultion.exe"; Tasks: desktopicon

[Run]
Filename: "{app}\repultion.exe"; Description: "{cm:LaunchProgram,Repultion}"; Flags: nowait postinstall skipifsilent runasoriginaluser

[UninstallDelete]
Type: dirifempty; Name: "{app}"

[Code]
function HasUserData: Boolean;
begin
  Result :=
    DirExists(ExpandConstant('{userappdata}\gitveu\AgyClient')) or
    DirExists(ExpandConstant('{localappdata}\gitveu\AgyClient')) or
    DirExists(ExpandConstant('{localappdata}\AgyClient\backends')) or
    DirExists(ExpandConstant('{localappdata}\AgyClient\voice'));
end;

procedure RemoveUserData;
begin
  // Matches ProjectDirs::from("dev", "gitveu", "AgyClient") in rust/src/config.rs
  // (directories 6.0.0 maps Windows ProjectDirs to %APPDATA%\gitveu\AgyClient and
  // %LOCALAPPDATA%\gitveu\AgyClient), managed_backends_root_dir()
  // (%LOCALAPPDATA%\AgyClient\backends), and %LOCALAPPDATA%\AgyClient\voice.
  DelTree(ExpandConstant('{userappdata}\gitveu\AgyClient'), True, True, True);
  RemoveDir(ExpandConstant('{userappdata}\gitveu'));
  DelTree(ExpandConstant('{localappdata}\gitveu\AgyClient'), True, True, True);
  RemoveDir(ExpandConstant('{localappdata}\gitveu'));
  DelTree(ExpandConstant('{localappdata}\AgyClient\backends'), True, True, True);
  DelTree(ExpandConstant('{localappdata}\AgyClient\voice'), True, True, True);
  RemoveDir(ExpandConstant('{localappdata}\AgyClient'));
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usPostUninstall then
  begin
    if (not UninstallSilent) and HasUserData and
       (MsgBox(CustomMessage('RemoveUserData'), mbConfirmation, MB_YESNO or MB_DEFBUTTON2) = IDYES) then
      RemoveUserData;
  end;
end;
