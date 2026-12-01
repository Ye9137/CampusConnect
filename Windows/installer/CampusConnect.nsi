Unicode true
!include "MUI2.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "WinVer.nsh"
!include "x64.nsh"
!include "nsDialogs.nsh"
!include "Sections.nsh"
!addplugindir /x86-unicode "theme"

!ifndef PAYLOAD
  !error "PAYLOAD must be the published app directory"
!endif
!ifndef OUTPUT
  !error "OUTPUT must be the setup executable path"
!endif
!ifndef DELETE_MANIFEST
  !error "DELETE_MANIFEST is required for safe uninstall"
!endif
!ifndef BOOTSTRAPPER
  !error "BOOTSTRAPPER must be the Microsoft WebView2 bootstrapper path"
!endif
!ifndef DESKTOP_RUNTIME
  !error "DESKTOP_RUNTIME must be the verified Microsoft offline Desktop Runtime installer"
!endif
!ifndef RUNTIME
  !define RUNTIME "win-x64"
!endif
!ifndef VERSION
  !define VERSION "2.3.0"
!endif
!ifndef SIZE_KB
  !define SIZE_KB 0
!endif

!define APP_KEY "Software\CampusConnect.Windows"
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\CampusConnect.Windows"
!define WEBVIEW_KEY "Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}"

Name "校园Wi-Fi小助手"
OutFile "${OUTPUT}"
; Trailing slash disables NSIS adding the default folder name after Browse.
InstallDir "$LOCALAPPDATA\Programs\CampusConnect\"
; Let NSIS apply the previous directory only when /D did not select a new one.
InstallDirRegKey HKCU "${APP_KEY}" "InstallDir"
RequestExecutionLevel user
ManifestDPIAware true
SetFont "Microsoft YaHei UI" 9
; Non-solid zlib prioritizes extraction speed over the smallest download.
SetCompressor /FINAL zlib
ShowInstDetails show
ShowUninstDetails show
BrandingText "By Ye · 禁止商用，商用须经作者授权"
VIProductVersion "${VERSION}.0"
!define MUI_ICON "../source/AppIcon.ico"
!define MUI_UNICON "../source/AppIcon.ico"
VIAddVersionKey /LANG=2052 "ProductName" "校园Wi-Fi小助手安装程序"
VIAddVersionKey /LANG=2052 "FileDescription" "校园Wi-Fi小助手 Windows 安装程序"
VIAddVersionKey /LANG=2052 "FileVersion" "${VERSION}"
VIAddVersionKey /LANG=2052 "ProductVersion" "${VERSION}"
VIAddVersionKey /LANG=2052 "LegalCopyright" "CampusConnect contributors"

Var OldDir
Var ChosenDir
Var RemoveData
Var RemoveDataCheckbox
Var SkipWebView
Var StartupCommand
Var DesktopShortcut
Var DirectoryField
Var FinishChoice
Var SetupParameters
Var ProgressFile
Var StartupSetting
Var NoStartMenu

!macro ReportInstall Percent Description
  !define SetupProgressID ${__LINE__}
  IfErrors progress_preserve_${SetupProgressID}
  ${If} $ProgressFile != ""
    ClearErrors
    FileOpen $R9 "$ProgressFile" a
    ${IfNot} ${Errors}
      FileSeek $R9 0 END
      FileWriteUTF16LE $R9 "${Percent}$\t${Description}$\r$\n"
      FileClose $R9
    ${EndIf}
  ${EndIf}
  ClearErrors
  Goto progress_done_${SetupProgressID}
  progress_preserve_${SetupProgressID}:
  SetErrors
  progress_done_${SetupProgressID}:
  !undef SetupProgressID
!macroend

!define MUI_ABORTWARNING
!define MUI_BGCOLOR "F3F8FD"
!define MUI_TEXTCOLOR "152B46"
!define MUI_HEADERIMAGE
!define MUI_HEADERIMAGE_RIGHT
!define MUI_HEADERIMAGE_BITMAP "theme/header.bmp"
!define MUI_CUSTOMFUNCTION_GUIINIT ApplySetupPalette
!define MUI_CUSTOMFUNCTION_UNGUIINIT un.ApplySetupPalette
!if "${RUNTIME}" == "win-arm64"
  !define SETUP_ARCH "ARM64"
!else
  !define SETUP_ARCH "x64"
!endif
!define SETUP_ID "Windows ${SETUP_ARCH} · ${VERSION}"

Page custom ShowWelcome
Page custom ShowOptions SaveOptions
!define MUI_PAGE_HEADER_TEXT "校园 Wi-Fi 小助手"
!define MUI_PAGE_HEADER_SUBTEXT "${SETUP_ID}"
!define MUI_INSTFILESPAGE_FINISHHEADER_TEXT "校园 Wi-Fi 小助手"
!define MUI_INSTFILESPAGE_FINISHHEADER_SUBTEXT "${SETUP_ID}"
!define MUI_INSTFILESPAGE_COLORS "152B46 F3F8FD"
!define MUI_PAGE_CUSTOMFUNCTION_SHOW ApplyWizardButtons
!insertmacro MUI_PAGE_INSTFILES
Page custom ShowFinish FinishSetup
!define MUI_PAGE_CUSTOMFUNCTION_SHOW un.ApplyWizardButtons
!insertmacro MUI_UNPAGE_CONFIRM
UninstPage custom un.DataPage un.DataPageLeave
!define MUI_PAGE_CUSTOMFUNCTION_SHOW un.ApplyWizardButtons
!insertmacro MUI_UNPAGE_INSTFILES
!define MUI_UNWELCOMEFINISHPAGE_BITMAP "theme/welcome.bmp"
!define MUI_FINISHPAGE_TITLE "卸载完成"
!define MUI_PAGE_CUSTOMFUNCTION_SHOW un.ApplyWizardButtons
!insertmacro MUI_UNPAGE_FINISH
!insertmacro MUI_LANGUAGE "SimpChinese"

!macro SetupPaletteFunction PREFIX
Function ${PREFIX}ApplyWizardButtons
  ShowWindow $mui.Line.Standard ${SW_HIDE}
  ShowWindow $mui.Line.FullWindow ${SW_HIDE}
  SetCtlColors $mui.Branding.Text "536783" "${MUI_BGCOLOR}"
  GlassButtons::Apply /NOUNLOAD
FunctionEnd

Function ${PREFIX}ApplySetupPalette
  ; Use the wizard's surface color for the Windows 11 caption.
  System::Call 'dwmapi::DwmSetWindowAttribute(p $HWNDPARENT, i 35, *i 0xFDF8F3, i 4)'
  System::Call 'dwmapi::DwmSetWindowAttribute(p $HWNDPARENT, i 36, *i 0x462B15, i 4)'
FunctionEnd
!macroend
!insertmacro SetupPaletteFunction ""
!insertmacro SetupPaletteFunction "un."

!macro CheckRunningFunction PREFIX
Function ${PREFIX}CheckRunning
  retry:
  System::Call 'kernel32::OpenMutexW(i 0x00100000, i 0, w "Local\CampusConnect.Windows") p.r0'
  ${If} $0 != 0
    System::Call 'kernel32::CloseHandle(p r0)'
    IfSilent silent_abort
    MessageBox MB_RETRYCANCEL|MB_ICONEXCLAMATION "校园Wi-Fi小助手正在运行。请右键系统托盘图标选择退出，然后点击重试。" IDRETRY retry
    Quit
    silent_abort:
    SetErrorLevel 2
    Quit
  ${EndIf}
FunctionEnd
!macroend
!insertmacro CheckRunningFunction ""
!insertmacro CheckRunningFunction "un."

Function .onInit
  SetShellVarContext current
  ${IfNot} ${AtLeastWin10}
    MessageBox MB_OK|MB_ICONSTOP "此版本需要 Windows 10 或 Windows 11。"
    Quit
  ${EndIf}
  ${IfNot} ${RunningX64}
    MessageBox MB_OK|MB_ICONSTOP "此版本需要 64 位 Windows。"
    Quit
  ${EndIf}
  !if "${RUNTIME}" == "win-arm64"
    ${IfNot} ${IsNativeARM64}
      MessageBox MB_OK|MB_ICONSTOP "请在 ARM64 Windows 电脑使用此安装包；普通电脑请选择 x64 安装包。"
      Quit
    ${EndIf}
  !endif
  SetRegView 64
  ReadRegStr $StartupCommand HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "CampusConnect.Windows"
  ReadRegStr $OldDir HKCU "${APP_KEY}" "InstallDir"
  ; /D is already applied by NSIS. The directory page edits its own variable.
  StrCpy $ChosenDir $INSTDIR
  StrCpy $RemoveData 0
  ${GetParameters} $SetupParameters
  ClearErrors
  ${GetOptions} $SetupParameters "/SKIPWEBVIEW2" $1
  ${IfNot} ${Errors}
    StrCpy $SkipWebView 1
  ${EndIf}
  Call ConfigureGlassOptions
  IfSilent check_silent
  !ifdef SETUP_UI
    InitPluginsDir
    SetOutPath "$PLUGINSDIR"
    File /oname=CampusConnect.Setup.exe "${SETUP_UI}"
    ClearErrors
    ExecWait '$\"$PLUGINSDIR\CampusConnect.Setup.exe$\" $\"$EXEPATH$\" \
      ${VERSION} ${RUNTIME} ${SIZE_KB}' $0
    IfErrors native_wizard
    ${If} $0 == 0
    ${OrIf} $0 == 3010
      SetErrorLevel $0
      Quit
    ${EndIf}
    native_wizard:
    SetOutPath "$INSTDIR"
  !endif
  Return
  check_silent:
  Call CheckRunning
FunctionEnd

Function ValidateDirectory
  ClearErrors
  ; Normalize without requiring parent directories to exist yet.
  ; NSIS GetFullPathName can empty a valid path when its parents are new.
  StrCpy $0 $ChosenDir
  System::Call 'kernel32::GetFullPathNameW(w r0, i ${NSIS_MAX_STRLEN}, w .r1, p 0) i .r2'
  StrCpy $INSTDIR $1
  ${If} $2 <= 0
  ${OrIf} $2 >= ${NSIS_MAX_STRLEN}
  ${OrIf} $INSTDIR == ""
    MessageBox MB_OK|MB_ICONEXCLAMATION "无法识别这个安装路径，请重新选择目录。" /SD IDOK
    SetErrorLevel 3
    Abort
  ${EndIf}
  ${GetRoot} "$INSTDIR" $0
  GetFullPathName $0 "$0\"
  ${If} $INSTDIR == $0
  ${OrIf} $INSTDIR == $WINDIR
  ${OrIf} $INSTDIR == $SYSDIR
  ${OrIf} $INSTDIR == $PROFILE
  ${OrIf} $INSTDIR == $LOCALAPPDATA
  ${OrIf} $INSTDIR == $APPDATA
  ${OrIf} $INSTDIR == $DESKTOP
  ${OrIf} $INSTDIR == $DOCUMENTS
  ${OrIf} $INSTDIR == $SMPROGRAMS
  ${OrIf} $INSTDIR == $PROGRAMFILES
  ${OrIf} $INSTDIR == $PROGRAMFILES64
  ${OrIf} $INSTDIR == "$LOCALAPPDATA\CampusConnect"
    MessageBox MB_OK|MB_ICONEXCLAMATION "请为程序选择独立文件夹，例如 D:\Apps\CampusConnect。" /SD IDOK
    SetErrorLevel 3
    Abort
  ${EndIf}
  ClearErrors
  CreateDirectory "$INSTDIR"
  GetTempFileName $0 "$INSTDIR"
  ${If} ${Errors}
    MessageBox MB_OK|MB_ICONEXCLAMATION "无法写入这个目录。请选当前用户有写入权限的文件夹，例如 D:\Apps\CampusConnect。" /SD IDOK
    SetErrorLevel 3
    Abort
  ${EndIf}
  Delete "$0"
  StrCpy $ChosenDir $INSTDIR
FunctionEnd

Function DetectWebView
  SetRegView 32
  ReadRegStr $0 HKLM "${WEBVIEW_KEY}" "pv"
  ReadRegStr $1 HKCU "${WEBVIEW_KEY}" "pv"
  SetRegView 64
  StrCpy $2 0
  ${If} $0 != ""
  ${AndIf} $0 != "0.0.0.0"
    StrCpy $2 1
  ${EndIf}
  ${If} $1 != ""
  ${AndIf} $1 != "0.0.0.0"
    StrCpy $2 1
  ${EndIf}
FunctionEnd

Function EnsureDesktopRuntime
  InitPluginsDir
  SetOutPath "$PLUGINSDIR"
  File /oname=windowsdesktop-runtime.exe "${DESKTOP_RUNTIME}"
  File /oname=desktop-runtime.json "desktop-runtime.json"
  File /oname=install-desktop-runtime.ps1 "install-desktop-runtime.ps1"
  StrCpy $1 "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe"
  IfFileExists "$WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe" 0 +2
    StrCpy $1 "$WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe"
  !if "${RUNTIME}" == "win-arm64"
    StrCpy $2 "arm64"
  !else
    StrCpy $2 "x64"
  !endif
  StrCpy $3 ""
  IfSilent 0 +2
    StrCpy $3 "-Quiet"
  DetailPrint "检查 .NET 10 桌面运行时：兼容版本自动跳过，缺少时使用内置离线安装包。"
  nsExec::ExecToLog '$\"$1$\" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $\"$PLUGINSDIR\install-desktop-runtime.ps1$\" -RuntimeArch $2 $3'
  Pop $0
  ${If} $0 == 3010
    SetRebootFlag true
    DetailPrint ".NET 桌面运行时已安装，Windows 建议稍后重新启动。"
  ${ElseIf} $0 != 0
    MessageBox MB_OK|MB_ICONSTOP ".NET 桌面运行时安装未完成，安装已停止。请允许 Microsoft 安装程序的管理员授权后重试。旧版本程序及账号配置予以保留。" /SD IDOK
    SetErrorLevel 3
    Abort
  ${EndIf}
  SetOutPath "$INSTDIR"
FunctionEnd

Section "程序文件与开始菜单快捷方式（必需）" SEC_APP
  SectionIn RO
  SetDetailsView show
  SetDetailsPrint both
  !insertmacro ReportInstall 3 "检查安装目录与正在运行的程序"
  DetailPrint "[1/5] 检查安装目录与正在运行的程序"
  Call ValidateDirectory
  Call CheckRunning
  ; Resolve this prerequisite before removing an existing working installation.
  !insertmacro ReportInstall 9 "检查 .NET 桌面运行时"
  Call EnsureDesktopRuntime
  ${If} $OldDir != ""
    IfFileExists "$OldDir\Uninstall.exe" 0 old_missing
    !insertmacro ReportInstall 18 "移除旧版程序文件，保留校园网账号配置"
    DetailPrint "移除旧版本的程序文件（保留账号配置）…"
    ClearErrors
    ExecWait '"$OldDir\Uninstall.exe" /S _?=$OldDir' $0
    IfErrors old_launch_failed
    ${If} $0 != 0
      MessageBox MB_OK|MB_ICONSTOP "旧版本卸载失败。请先从 Windows 设置卸载旧版本，再安装到新目录。" /SD IDOK
      SetErrorLevel 3
      Abort
    ${EndIf}
    Delete "$OldDir\Uninstall.exe"
    RMDir "$OldDir"
    Goto old_complete
    old_missing:
    ; A missing uninstaller must not prevent restoring it in the original directory.
    ${If} $OldDir == $INSTDIR
      DetailPrint "旧卸载程序缺失，正在修复原目录的程序和卸载入口…"
      Goto old_complete
    ${EndIf}
    MessageBox MB_OK|MB_ICONSTOP "旧卸载程序缺失。请先重新运行本安装包，选择原安装目录 $OldDir 修复，再更换目录。" /SD IDOK
    SetErrorLevel 3
    Abort
    old_launch_failed:
    MessageBox MB_OK|MB_ICONSTOP "无法启动旧卸载程序。请确认安装目录可访问，且卸载程序未被安全软件隔离，然后重新运行安装包。" /SD IDOK
    SetErrorLevel 3
    Abort
    old_complete:
  ${EndIf}
  ; The user selection is the single source for files, shortcuts and uninstall registration.
  StrCpy $INSTDIR $ChosenDir
  !insertmacro ReportInstall 24 "释放程序文件"
  DetailPrint "[2/5] 释放程序文件 · ${RUNTIME}"
  DetailPrint "目标目录：$INSTDIR"
  DetailPrint "CampusConnect.exe 包含主程序、.NET 运行环境与 WebView2 接口。"
  SetOutPath "$INSTDIR"
  ClearErrors
  !include "${INSTALL_MANIFEST}"
  IfErrors install_files_failed
  ClearErrors
  !insertmacro ReportInstall 70 "写入卸载程序"
  DetailPrint "[3/5] 生成卸载文件：$INSTDIR\Uninstall.exe"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  IfErrors install_uninstaller_failed
  IfFileExists "$INSTDIR\Uninstall.exe" 0 install_uninstaller_failed
  ; Register the Windows Settings entry only after its target exists.
  ClearErrors
  !insertmacro ReportInstall 74 "注册应用与卸载入口"
  DetailPrint "[4/5] 注册应用与卸载入口（当前用户）"
  WriteRegStr HKCU "${APP_KEY}" "InstallDir" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayName" "校园Wi-Fi小助手"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "Publisher" "CampusConnect 项目"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "DisplayIcon" "$INSTDIR\CampusConnect.exe,0"
  WriteRegStr HKCU "${UNINSTALL_KEY}" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "${UNINSTALL_KEY}" "QuietUninstallString" '"$INSTDIR\Uninstall.exe" /S'
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "EstimatedSize" ${SIZE_KB}
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoModify" 1
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "NoRepair" 1
  IfErrors install_registration_failed
  Call RegisterDesktopOption
  ${If} $NoStartMenu == 1
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "StartMenuShortcut" 0
  ${Else}
    WriteRegDWORD HKCU "${UNINSTALL_KEY}" "StartMenuShortcut" 1
  ${EndIf}
  ${If} $StartupSetting == 0
    DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "CampusConnect.Windows"
  ${ElseIf} $StartupSetting == 1
  ${OrIf} $StartupCommand != ""
    DetailPrint "更新已有开机启动项：$INSTDIR\CampusConnect.exe --startup"
    ClearErrors
    WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "CampusConnect.Windows" '$\"$INSTDIR\CampusConnect.exe$\" --startup'
    IfErrors install_registration_failed
  ${EndIf}
  DetailPrint "[5/5] 创建开始菜单快捷方式"
  ; Remove only known old shortcuts when upgrading to the new display name.
  Delete "$DESKTOP\校园 Wi-Fi 助手.lnk"
  Delete "$SMPROGRAMS\校园 Wi-Fi 助手\校园 Wi-Fi 助手.lnk"
  Delete "$SMPROGRAMS\校园 Wi-Fi 助手\卸载校园 Wi-Fi 助手.lnk"
  RMDir "$SMPROGRAMS\校园 Wi-Fi 助手"
  DetailPrint "$SMPROGRAMS\校园Wi-Fi小助手\校园Wi-Fi小助手.lnk"
  ; Apply the selected desktop option on upgrades too.
  Delete "$DESKTOP\校园Wi-Fi小助手.lnk"
  ${If} $NoStartMenu != 1
    !insertmacro ReportInstall 79 "添加开始菜单快捷方式"
    CreateDirectory "$SMPROGRAMS\校园Wi-Fi小助手"
    CreateShortcut "$SMPROGRAMS\校园Wi-Fi小助手\校园Wi-Fi小助手.lnk" "$INSTDIR\CampusConnect.exe" "" "$INSTDIR\CampusConnect.exe" 0
    CreateShortcut "$SMPROGRAMS\校园Wi-Fi小助手\卸载校园Wi-Fi小助手.lnk" "$INSTDIR\Uninstall.exe"
  ${EndIf}
  Goto install_complete
  install_files_failed:
    MessageBox MB_OK|MB_ICONSTOP "程序文件写入失败。请检查安装目录权限和安全软件提示，再重新运行安装包。" /SD IDOK
    SetErrorLevel 3
    Abort
  install_uninstaller_failed:
    MessageBox MB_OK|MB_ICONSTOP "无法生成卸载程序。请检查安装目录权限和安全软件提示，再重新运行安装包修复。" /SD IDOK
    SetErrorLevel 3
    Abort
  install_registration_failed:
    MessageBox MB_OK|MB_ICONSTOP "无法写入 Windows 卸载入口。请重新运行安装包修复。" /SD IDOK
    SetErrorLevel 3
    Abort
  install_complete:
SectionEnd

Section "创建桌面快捷方式" SEC_DESKTOP
  !insertmacro ReportInstall 82 "创建桌面快捷方式"
  DetailPrint "创建桌面快捷方式：$DESKTOP\校园Wi-Fi小助手.lnk"
  CreateShortcut "$DESKTOP\校园Wi-Fi小助手.lnk" "$INSTDIR\CampusConnect.exe" "" "$INSTDIR\CampusConnect.exe" 0
SectionEnd

Section "缺少时安装 Microsoft WebView2（需要联网）" SEC_WEBVIEW
  SectionIn RO
  ${If} $SkipWebView == 1
    Goto webview_done
  ${EndIf}
  !insertmacro ReportInstall 86 "检查 Microsoft WebView2"
  DetailPrint "检查 Microsoft WebView2：已安装则跳过下载与安装。"
  Call DetectWebView
  ${If} $2 == 1
    DetailPrint "已安装 WebView2，跳过组件安装。"
    Goto webview_done
  ${EndIf}
  InitPluginsDir
  SetOutPath "$PLUGINSDIR"
  File /oname=MicrosoftEdgeWebview2Setup.exe "${BOOTSTRAPPER}"
  DetailPrint "正在安装 Microsoft WebView2，请保持联网…"
  ExecWait '$\"$PLUGINSDIR\MicrosoftEdgeWebview2Setup.exe$\" /silent /install' $0
  Call DetectWebView
  ${If} $2 != 1
    DetailPrint "WebView2 尚未安装，返回码：$0。"
    IfSilent webview_done
    MessageBox MB_OK|MB_ICONEXCLAMATION "主程序已安装，但 WebView2 安装未完成。程序界面需要此组件，请联网后重新运行安装程序，或按使用说明手动安装。"
  ${EndIf}
  webview_done:
  SetOutPath "$INSTDIR"
SectionEnd

Section "缺少时安装模型运行库（可能需联网与管理员授权）" SEC_MODEL_RUNTIME
  SectionIn RO
  InitPluginsDir
  SetOutPath "$PLUGINSDIR"
  File /oname=install-model-runtime.ps1 "install-model-runtime.ps1"
  StrCpy $1 "$SYSDIR\WindowsPowerShell\v1.0\powershell.exe"
  IfFileExists "$WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe" 0 +2
    StrCpy $1 "$WINDIR\SysNative\WindowsPowerShell\v1.0\powershell.exe"
  !if "${RUNTIME}" == "win-arm64"
    StrCpy $2 "arm64"
  !else
    StrCpy $2 "x64"
  !endif
  !insertmacro ReportInstall 93 "检查验证码模型运行库"
  DetailPrint "检查验证码模型所需 Microsoft Visual C++ 运行库，已安装则跳过。"
  ; Run the prerequisite check without a console and keep its output in setup details.
  nsExec::ExecToLog '$\"$1$\" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $\"$PLUGINSDIR\install-model-runtime.ps1$\" -RuntimeArch $2'
  Pop $0
  ${If} $0 != 0
    DetailPrint "模型运行库尚未安装完成（返回结果：$0），仍可手动输入验证码。"
    IfSilent model_runtime_done
    MessageBox MB_OK|MB_ICONINFORMATION "主程序已安装。模型运行库尚未安装完成，仍可手动输入验证码；可联网后重新运行安装程序补全组件。"
  ${EndIf}
  model_runtime_done:
  SetOutPath "$INSTDIR"
SectionEnd

Function ConfigureGlassOptions
  ClearErrors
  ${GetOptions} $SetupParameters "/GLASS" $1
  ${If} ${Errors}
    Return
  ${EndIf}
  ${GetOptions} $SetupParameters "/PROGRESS=" $ProgressFile
  ${GetOptions} $SetupParameters "/STARTUP=" $StartupSetting
  ${If} $StartupSetting != 0
  ${AndIf} $StartupSetting != 1
    StrCpy $StartupSetting ""
  ${EndIf}
  ClearErrors
  ${GetOptions} $SetupParameters "/NODESKTOP" $1
  ${IfNot} ${Errors}
    !insertmacro UnselectSection ${SEC_DESKTOP}
  ${EndIf}
  ClearErrors
  ${GetOptions} $SetupParameters "/NOMENU" $1
  ${IfNot} ${Errors}
    StrCpy $NoStartMenu 1
  ${EndIf}
  ClearErrors
FunctionEnd

Function RegisterDesktopOption
  SectionGetFlags ${SEC_DESKTOP} $1
  IntOp $1 $1 & ${SF_SELECTED}
  WriteRegDWORD HKCU "${UNINSTALL_KEY}" "DesktopShortcut" $1
FunctionEnd

Function .onInstSuccess
  ClearErrors
  !insertmacro ReportInstall 100 "安装流程完成"
  ${If} $ProgressFile != ""
  ${AndIf} ${RebootFlag}
    SetErrorLevel 3010
  ${EndIf}
FunctionEnd

!macro SetWizardActions next
  GetDlgItem $0 $HWNDPARENT 1
  SendMessage $0 ${WM_SETTEXT} 0 "STR:${next}"
  GetDlgItem $0 $HWNDPARENT 3
  SendMessage $0 ${WM_SETTEXT} 0 "STR:返回"
  GetDlgItem $0 $HWNDPARENT 2
  SendMessage $0 ${WM_SETTEXT} 0 "STR:取消"
!macroend

!macro SetupDialog title
  !insertmacro MUI_HEADER_TEXT "校园 Wi-Fi 小助手" "${SETUP_ID}"
  nsDialogs::Create 1018
  Pop $0
  ${If} $0 == error
    Abort
  ${EndIf}
  SetCtlColors $0 "" "${MUI_BGCOLOR}"
  ${NSD_CreateLabel} 11u 8u 94% 26u "${title}"
  Pop $0
  SetCtlColors $0 "${MUI_TEXTCOLOR}" "${MUI_BGCOLOR}"
  CreateFont $1 "Microsoft YaHei UI" 17 700
  SendMessage $0 ${WM_SETFONT} $1 1
!macroend

!macro SetupText Y Height Body
  ${NSD_CreateLabel} 12u ${Y}u 91% ${Height}u "${Body}"
  Pop $0
  SetCtlColors $0 "4F637C" "${MUI_BGCOLOR}"
!macroend

Function ShowWelcome
  !insertmacro SetupDialog "安装校园网小助手"
  !insertmacro SetupText 42 22 "自动连接校园网络，并完成上网认证。"
  !insertmacro SetWizardActions "继续"
  Call ApplyWizardButtons
  nsDialogs::Show
FunctionEnd

Function ShowOptions
  !insertmacro SetupDialog "安装设置"
  !insertmacro SetupText 43 15 "安装位置"
  ${NSD_CreateText} 12u 60u 71% 19u "$ChosenDir"
  Pop $DirectoryField
  ${NSD_CreateButton} 78% 60u 17% 19u "浏览…"
  Pop $0
  ${NSD_OnClick} $0 BrowseSetupDirectory
  ${NSD_CreateCheckbox} 12u 99u 91% 18u "在桌面创建快捷方式"
  Pop $DesktopShortcut
  SetCtlColors $DesktopShortcut "${MUI_TEXTCOLOR}" "${MUI_BGCOLOR}"
  SectionGetFlags ${SEC_DESKTOP} $0
  IntOp $0 $0 & ${SF_SELECTED}
  ${If} $0 != 0
    ${NSD_Check} $DesktopShortcut
  ${EndIf}
  !insertmacro SetWizardActions "安装"
  Call ApplyWizardButtons
  nsDialogs::Show
FunctionEnd

Function BrowseSetupDirectory
  Pop $0
  ${NSD_GetText} $DirectoryField $1
  nsDialogs::SelectFolderDialog "选择安装位置" "$1"
  Pop $1
  ${If} $1 != error
    ${NSD_SetText} $DirectoryField "$1"
  ${EndIf}
FunctionEnd

Function SaveOptions
  ${NSD_GetText} $DirectoryField $ChosenDir
  Call ValidateDirectory
  ${NSD_GetState} $DesktopShortcut $0
  ${If} $0 == ${BST_CHECKED}
    !insertmacro SelectSection ${SEC_DESKTOP}
  ${Else}
    !insertmacro UnselectSection ${SEC_DESKTOP}
  ${EndIf}
FunctionEnd

Function ShowFinish
  !insertmacro SetupDialog "安装完成"
  ${If} ${RebootFlag}
    !insertmacro SetupText 42 28 "Windows 需要重新启动，以完成系统组件安装。"
    ${NSD_CreateCheckbox} 12u 82u 91% 18u "完成后重新启动 Windows"
  ${Else}
    !insertmacro SetupText 42 22 "从校园网设置开始，添加网络和上网账号。"
    ${NSD_CreateCheckbox} 12u 82u 91% 18u "立即运行校园Wi-Fi小助手"
  ${EndIf}
  Pop $FinishChoice
  ${NSD_Check} $FinishChoice
  !insertmacro SetWizardActions "完成"
  GetDlgItem $0 $HWNDPARENT 3
  EnableWindow $0 0
  GetDlgItem $0 $HWNDPARENT 2
  EnableWindow $0 0
  Call ApplyWizardButtons
  nsDialogs::Show
FunctionEnd

Function FinishSetup
  ${NSD_GetState} $FinishChoice $0
  ${If} $0 == ${BST_CHECKED}
    ${If} ${RebootFlag}
      Reboot
    ${Else}
      ExecShell open "$INSTDIR\CampusConnect.exe"
    ${EndIf}
  ${EndIf}
FunctionEnd

Function un.onInit
  SetShellVarContext current
  SetRegView 64
  StrCpy $RemoveData 0
  Call un.CheckRunning
FunctionEnd
Function un.DataPage
  !insertmacro MUI_HEADER_TEXT "账号配置" "选择是否一并删除当前用户的数据"
  nsDialogs::Create 1018
  Pop $0
  ${If} $0 == error
    Abort
  ${EndIf}
  ${NSD_CreateLabel} 0 0 100% 40u "默认保留校园网设置和加密密码，重新安装后可继续使用。$\r$\n如不再使用本软件，可勾选下面的选项。"
  Pop $0
  ${NSD_CreateCheckbox} 0 55u 100% 25u "同时删除校园账号配置和浏览器缓存"
  Pop $RemoveDataCheckbox
  Call un.ApplyWizardButtons
  nsDialogs::Show
FunctionEnd
Function un.DataPageLeave
  ${NSD_GetState} $RemoveDataCheckbox $RemoveData
FunctionEnd
Section "Uninstall"
  Call un.CheckRunning
  ; Delete exact payload files, then remove empty directories. Never recursively remove a custom install directory.
  !include "${DELETE_MANIFEST}"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
  Delete "$DESKTOP\校园Wi-Fi小助手.lnk"
  Delete "$SMPROGRAMS\校园Wi-Fi小助手\校园Wi-Fi小助手.lnk"
  Delete "$SMPROGRAMS\校园Wi-Fi小助手\卸载校园Wi-Fi小助手.lnk"
  RMDir "$SMPROGRAMS\校园Wi-Fi小助手"
  DeleteRegKey HKCU "${UNINSTALL_KEY}"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "CampusConnect.Windows"
  DeleteRegKey HKCU "${APP_KEY}"
  ${If} $RemoveData == ${BST_CHECKED}
    Delete "$LOCALAPPDATA\CampusConnect\configuration.json"
    Delete "$LOCALAPPDATA\CampusConnect\captcha-model.enabled"
    RMDir /r "$LOCALAPPDATA\CampusConnect\WebView2"
    RMDir "$LOCALAPPDATA\CampusConnect"
  ${EndIf}
  SetErrorLevel 0
SectionEnd
