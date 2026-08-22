[Setup]
AppId={{APP_ID}}
AppVersion={{APP_VERSION}}
AppName={{DISPLAY_NAME}}
AppPublisher={{PUBLISHER_NAME}}
AppPublisherURL={{PUBLISHER_URL}}
AppSupportURL={{PUBLISHER_URL}}
AppUpdatesURL={{PUBLISHER_URL}}
DefaultDirName={{INSTALL_DIR_NAME}}
DisableProgramGroupPage=yes
OutputDir=.
OutputBaseFilename={{OUTPUT_BASE_FILENAME}}
Compression=lzma
SolidCompression=yes
SetupIconFile={{SETUP_ICON_FILE}}
WizardStyle=modern
PrivilegesRequired={{PRIVILEGES_REQUIRED}}
ArchitecturesAllowed={{ARCH}}
ArchitecturesInstallIn64BitMode={{ARCH}}

[Code]
var
  HelperServiceExistedBeforeSetup: Boolean;

function RunPowerShell(const Script: String): Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(
    ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'),
    '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -Command "' + Script + '"',
    '', SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

function HelperServiceExists(): Boolean;
var
  ResultCode: Integer;
begin
  Result := Exec(ExpandConstant('{sys}\sc.exe'), 'query FlClashHelperService', '',
    SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

function IcsJournalExists(): Boolean;
var
  JournalDir: String;
begin
  JournalDir := ExpandConstant('{commonappdata}\FlClashHelperService');
  Result := FileExists(JournalDir + '\ics-transaction-a.json') or
    FileExists(JournalDir + '\ics-transaction-b.json');
end;

function RestoreIcsBeforeServiceStop(): Boolean;
var
  Attempt: Integer;
  ResultCode: Integer;
  RestoreScript: String;
begin
  if HelperServiceExists() then
  begin
    Exec(ExpandConstant('{sys}\sc.exe'), 'start FlClashHelperService', '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode);

    RestoreScript :=
      '$response = Invoke-RestMethod -UseBasicParsing -Method Post ' +
      '-Uri http://127.0.0.1:47890/hotspot-ics/restore -TimeoutSec 5; ' +
      'if (($response.success -ne $true) -or ($response.state -ne ''inactive'')) { exit 2 }';
    for Attempt := 1 to 20 do
    begin
      if RunPowerShell(RestoreScript) then
      begin
        Result := True;
        exit;
      end;
      Sleep(500);
    end;
  end;

  { Pre-ICS installations have neither a recoverable journal nor this endpoint. }
  Result := not IcsJournalExists();
end;

function StopHelperService(): Boolean;
var
  Attempt: Integer;
  ResultCode: Integer;
begin
  if not HelperServiceExists() then
  begin
    Result := True;
    exit;
  end;

  Exec(ExpandConstant('{sys}\sc.exe'), 'stop FlClashHelperService', '',
    SW_HIDE, ewWaitUntilTerminated, ResultCode);
  for Attempt := 1 to 120 do
  begin
    if RunPowerShell(
      '$service = Get-Service -Name FlClashHelperService -ErrorAction SilentlyContinue; ' +
      'if (($null -ne $service) -and ($service.Status -ne ''Stopped'')) { exit 2 }') then
    begin
      Result := True;
      exit;
    end;
    Sleep(500);
  end;
  Result := False;
end;

procedure KillApplicationProcesses;
var
  Processes: TArrayOfString;
  i: Integer;
  ResultCode: Integer;
begin
  Processes := ['FlClash.exe', 'FlClashCore.exe'];

  for i := 0 to GetArrayLength(Processes)-1 do
  begin
    Exec(ExpandConstant('{sys}\taskkill.exe'), '/f /im ' + Processes[i], '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

function PrepareForReplacement(const RemoveService: Boolean): Boolean;
var
  ResultCode: Integer;
begin
  if not RestoreIcsBeforeServiceStop() then
  begin
    MsgBox('FlClash 无法确认 Windows 共享网络已恢复。为防止留下错误的 ICS 配置，本次操作已取消；Helper 会继续自动重试恢复。',
      mbCriticalError, MB_OK);
    Result := False;
    exit;
  end;

  if not StopHelperService() then
  begin
    MsgBox('FlClash Helper 尚未安全停止。为防止覆盖正在执行恢复的 Helper，本次操作已取消。',
      mbCriticalError, MB_OK);
    Result := False;
    exit;
  end;

  KillApplicationProcesses;
  if RemoveService and HelperServiceExists() then
  begin
    if not (Exec(ExpandConstant('{sys}\sc.exe'), 'delete FlClashHelperService', '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0)) then
    begin
      MsgBox('FlClash Helper 服务无法删除，本次卸载已取消。', mbCriticalError, MB_OK);
      Result := False;
      exit;
    end;
  end;
  Result := True;
end;

function InitializeSetup(): Boolean;
begin
  HelperServiceExistedBeforeSetup := HelperServiceExists();
  Result := PrepareForReplacement(False);
end;

function InitializeUninstall(): Boolean;
begin
  Result := PrepareForReplacement(True);
end;

procedure CurStepChanged(CurStep: TSetupStep);
var
  ResultCode: Integer;
begin
  if (CurStep = ssPostInstall) and HelperServiceExistedBeforeSetup and
    HelperServiceExists() then
  begin
    Exec(ExpandConstant('{sys}\sc.exe'),
      'failure FlClashHelperService reset= 86400 actions= restart/5000/restart/15000/restart/60000',
      '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Exec(ExpandConstant('{sys}\sc.exe'), 'failureflag FlClashHelperService 1', '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Exec(ExpandConstant('{sys}\sc.exe'), 'start FlClashHelperService', '',
      SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

[Languages]
{% for locale in LOCALES %}
{% if locale.lang == 'en' %}Name: "english"; MessagesFile: "compiler:Default.isl"{% endif %}
{% if locale.lang == 'hy' %}Name: "armenian"; MessagesFile: "compiler:Languages\\Armenian.isl"{% endif %}
{% if locale.lang == 'bg' %}Name: "bulgarian"; MessagesFile: "compiler:Languages\\Bulgarian.isl"{% endif %}
{% if locale.lang == 'ca' %}Name: "catalan"; MessagesFile: "compiler:Languages\\Catalan.isl"{% endif %}
{% if locale.lang == 'zh' %}
Name: "chineseSimplified"; MessagesFile: {% if locale.file %}{{ locale.file }}{% else %}"compiler:Languages\\ChineseSimplified.isl"{% endif %}
{% endif %}
{% if locale.lang == 'co' %}Name: "corsican"; MessagesFile: "compiler:Languages\\Corsican.isl"{% endif %}
{% if locale.lang == 'cs' %}Name: "czech"; MessagesFile: "compiler:Languages\\Czech.isl"{% endif %}
{% if locale.lang == 'da' %}Name: "danish"; MessagesFile: "compiler:Languages\\Danish.isl"{% endif %}
{% if locale.lang == 'nl' %}Name: "dutch"; MessagesFile: "compiler:Languages\\Dutch.isl"{% endif %}
{% if locale.lang == 'fi' %}Name: "finnish"; MessagesFile: "compiler:Languages\\Finnish.isl"{% endif %}
{% if locale.lang == 'fr' %}Name: "french"; MessagesFile: "compiler:Languages\\French.isl"{% endif %}
{% if locale.lang == 'de' %}Name: "german"; MessagesFile: "compiler:Languages\\German.isl"{% endif %}
{% if locale.lang == 'he' %}Name: "hebrew"; MessagesFile: "compiler:Languages\\Hebrew.isl"{% endif %}
{% if locale.lang == 'is' %}Name: "icelandic"; MessagesFile: "compiler:Languages\\Icelandic.isl"{% endif %}
{% if locale.lang == 'it' %}Name: "italian"; MessagesFile: "compiler:Languages\\Italian.isl"{% endif %}
{% if locale.lang == 'ja' %}Name: "japanese"; MessagesFile: "compiler:Languages\\Japanese.isl"{% endif %}
{% if locale.lang == 'no' %}Name: "norwegian"; MessagesFile: "compiler:Languages\\Norwegian.isl"{% endif %}
{% if locale.lang == 'pl' %}Name: "polish"; MessagesFile: "compiler:Languages\\Polish.isl"{% endif %}
{% if locale.lang == 'pt' %}Name: "portuguese"; MessagesFile: "compiler:Languages\\Portuguese.isl"{% endif %}
{% if locale.lang == 'ru' %}Name: "russian"; MessagesFile: "compiler:Languages\\Russian.isl"{% endif %}
{% if locale.lang == 'sk' %}Name: "slovak"; MessagesFile: "compiler:Languages\\Slovak.isl"{% endif %}
{% if locale.lang == 'sl' %}Name: "slovenian"; MessagesFile: "compiler:Languages\\Slovenian.isl"{% endif %}
{% if locale.lang == 'es' %}Name: "spanish"; MessagesFile: "compiler:Languages\\Spanish.isl"{% endif %}
{% if locale.lang == 'tr' %}Name: "turkish"; MessagesFile: "compiler:Languages\\Turkish.isl"{% endif %}
{% if locale.lang == 'uk' %}Name: "ukrainian"; MessagesFile: "compiler:Languages\\Ukrainian.isl"{% endif %}
{% endfor %}

[Tasks]
Name: "desktopicon"; Description: "{cm:CreateDesktopIcon}"; GroupDescription: "{cm:AdditionalIcons}"; Flags: {% if CREATE_DESKTOP_ICON != true %}unchecked{% else %}checkedonce{% endif %}
[Files]
Source: "{{SOURCE_DIR}}\\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
; NOTE: Don't use "Flags: ignoreversion" on any shared system files

[Icons]
Name: "{autoprograms}\\{{DISPLAY_NAME}}"; Filename: "{app}\\{{EXECUTABLE_NAME}}"
Name: "{autodesktop}\\{{DISPLAY_NAME}}"; Filename: "{app}\\{{EXECUTABLE_NAME}}"; Tasks: desktopicon
[Run]
Filename: "{app}\\{{EXECUTABLE_NAME}}"; Description: "{cm:LaunchProgram,{{DISPLAY_NAME}}}"; Flags: {% if PRIVILEGES_REQUIRED == 'admin' %}runascurrentuser{% endif %} nowait postinstall skipifsilent

[UninstallDelete]
Type: filesandordirs; Name: "{commonappdata}\FlClashHelperService"
