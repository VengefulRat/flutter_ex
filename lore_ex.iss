#ifndef MyAppVersion
  #define MyAppVersion "9.1.2"
#endif

[Setup]
SetupIconFile=assets\installer\lore_icon.ico
WizardImageFile=assets\installer\WizardImage.bmp
WizardSmallImageFile=assets\installer\WizardSmallImage.bmp
WizardImageStretch=no
PrivilegesRequired=admin
PrivilegesRequiredOverridesAllowed=dialog
AppName=Lore Ex
AppVersion={#MyAppVersion}
DefaultDirName={autopf}\Lore Ex
DefaultGroupName=Lore Ex
OutputDir=installer-output
OutputBaseFilename=LoreEx-Setup
Compression=lzma2
SolidCompression=yes
DisableProgramGroupPage=yes
UninstallDisplayName=Lore Ex

[Files]
Source: "build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{group}\Lore Ex"; Filename: "{app}\lore_ex.exe"
Name: "{commondesktop}\Lore Ex"; Filename: "{app}\lore_ex.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a desktop shortcut"; GroupDescription: "Additional icons:"

[Run]
Filename: "{app}\lore_ex.exe"; Description: "Launch Lore Ex"; Flags: nowait postinstall skipifsilent
