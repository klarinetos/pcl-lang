; Windows setup wizard (Inno Setup). CI builds it with
;   ISCC /DVersion=x.y.z /DSource=<unpacked package folder> pclc.iss
; It installs for the current user only, so it needs no administrator.

[Setup]
AppId={{6D1C3E2A-5B7F-4E0B-9C41-7A2F8D93B5E6}
AppName=pclc
AppVersion={#Version}
AppPublisher=pcl-lang
AppPublisherURL=https://github.com/klarinetos/pcl-lang
DefaultDirName={autopf}\pclc
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
LicenseFile={#Source}\LICENSE
ChangesEnvironment=yes
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: addtopath; Description: "Add pclc to PATH, so it works from any folder"

[Files]
Source: "{#Source}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs

[Code]
function ReadPath: string;
begin
  if not RegQueryStringValue(HKCU, 'Environment', 'Path', Result) then
    Result := '';
end;

{ Position of the install folder among the PATH entries, or 0. }
function PathPosition(Paths: string): Integer;
begin
  Result := Pos(';' + Uppercase(ExpandConstant('{app}')) + ';', ';' + Uppercase(Paths) + ';');
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  Paths: string;
begin
  if (CurStep <> ssPostInstall) or not WizardIsTaskSelected('addtopath') then
    exit;
  Paths := ReadPath;
  if PathPosition(Paths) > 0 then
    exit;
  if (Paths <> '') and (Paths[Length(Paths)] <> ';') then
    Paths := Paths + ';';
  RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Paths + ExpandConstant('{app}'));
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  Paths: string;
  Position: Integer;
begin
  if CurUninstallStep <> usPostUninstall then
    exit;
  Paths := ReadPath;
  Position := PathPosition(Paths);
  if Position = 0 then
    exit;
  Delete(Paths, Position, Length(ExpandConstant('{app}')) + 1);
  RegWriteExpandStringValue(HKCU, 'Environment', 'Path', Paths);
end;
