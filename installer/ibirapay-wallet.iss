; Inno Setup 6 script for the IBIRAPAY Carteira (Windows x64). Compiled by tool\package-windows.ps1, which passes:
;   /DAppVersion=<0.2.2-main.abc1234>   shown in "Apps & features" (the long release name)
;   /DNumericVersion=<0.2.2.187>        file version of setup.exe, X.Y.Z.build
;   /DBundleDir=<path>                  the folder made by tool\build-windows.ps1
;   /DOutputDir=<path> /DOutputName=<file name without .exe>
; Compiling by hand: ISCC.exe /DAppVersion=... (all five are required, the #error lines below say which is missing).
; The installer is UNSIGNED by owner decision: SmartScreen warns on first run (see LEIA-ME.txt and the README).
;
; Per user, no admin: installs under %LOCALAPPDATA%\Programs\IBIRAPAY Carteira, writes only to HKCU and the user's Start Menu.
; Uninstall removes the program ONLY. The user's data is never touched by the installer or the uninstaller:
;   %APPDATA%\IBIRAPAY          (Spark wallet storage, DPAPI-protected PIN and words, logs)
;   ; so there is deliberately no [UninstallDelete] and no code that deletes anything outside {app}.
;
; VC++ runtime: the bundle already carries vcruntime140.dll, vcruntime140_1.dll and msvcp140.dll next to the exe
; (tool\build-windows.ps1 copies them from the Build Tools redist folder), so no vc_redist.x64.exe is run here.
;
; ASCII only on purpose (the script is compiled on a machine where the file encoding is not under our control).

#ifndef AppVersion
  #error Pass /DAppVersion=<version>
#endif
#ifndef NumericVersion
  #error Pass /DNumericVersion=<X.Y.Z.build>
#endif
#ifndef BundleDir
  #error Pass /DBundleDir=<folder made by tool\build-windows.ps1>
#endif
#ifndef OutputDir
  #error Pass /DOutputDir=<folder for the setup exe>
#endif
#ifndef OutputName
  #error Pass /DOutputName=<setup file name without .exe>
#endif

#define AppName "IBIRAPAY Carteira"
#define AppExe "ibirapay_wallet.exe"

[Setup]
; Fixed forever: it is how a new setup finds the old install to upgrade over it.
AppId={{24726E70-AC9D-455A-AE5C-8E131669DD33}
AppName={#AppName}
AppVersion={#AppVersion}
AppPublisher=IBIRAPAY
AppPublisherURL=https://ibirapay.com
VersionInfoVersion={#NumericVersion}
VersionInfoProductName={#AppName}
VersionInfoDescription={#AppName} setup
DefaultDirName={localappdata}\Programs\{#AppName}
DefaultGroupName={#AppName}
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
; Same name as the mutex created in windows\runner\main.cpp: Setup (and the uninstaller) ask to close a running wallet first.
; Both run in the user's own session, so Local\ is the same namespace as the app's.
AppMutex=Local\com.ibirapay.wallet.single-instance
CloseApplications=yes
RestartApplications=no
UninstallDisplayIcon={app}\{#AppExe}
UninstallDisplayName={#AppName}
OutputDir={#OutputDir}
OutputBaseFilename={#OutputName}
SetupIconFile=..\windows\runner\resources\app_icon.ico
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"
; The Portuguese (Brazil) translation that ships with Inno Setup; left out, not fatal, if this install does not have it.
#if FileExists(CompilerPath + "Languages\BrazilianPortuguese.isl")
Name: "brazilianportuguese"; MessagesFile: "compiler:Languages\BrazilianPortuguese.isl"
#endif

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: unchecked

[Files]
Source: "{#BundleDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\{#AppName}"; Filename: "{app}\{#AppExe}"
Name: "{autodesktop}\{#AppName}"; Filename: "{app}\{#AppExe}"; Tasks: desktopicon

[Run]
Filename: "{app}\{#AppExe}"; Description: "{cm:LaunchProgram,{#AppName}}"; Flags: nowait postinstall skipifsilent
