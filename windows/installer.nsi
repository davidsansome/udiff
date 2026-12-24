; Builds the setup program. scripts\build-windows.ps1 runs this with VERSION, NUMERIC_VERSION, SOURCE and OUTPUT defined.
; install.ps1 does the actual installing, because it can replace files while udiff is running.
;
; Options: /S installs silently, /ALLUSERS installs for everyone, /D=<folder> (last) picks the folder.
;
; Setup itself never runs as administrator unless started that way. To install for everyone, it runs a
; second, silent copy of itself (/ELEVATED) as administrator for the shared parts, then does the user's
; own parts. That may be a different account from the administrator's.
Unicode true
SetCompressor /SOLID lzma
!include MUI2.nsh
!include LogicLib.nsh
!include WinVer.nsh
!include x64.nsh
!include FileFunc.nsh
!include nsDialogs.nsh

!define NAME "${U+03BC}diff"
Name "${NAME}"
OutFile "${OUTPUT}"
RequestExecutionLevel user
ManifestDPIAware true
BrandingText "${NAME} ${VERSION}"
VIProductVersion "${NUMERIC_VERSION}"
VIAddVersionKey ProductName "${NAME}"
VIAddVersionKey FileDescription "${NAME} Setup"
VIAddVersionKey FileVersion "${VERSION}"
VIAddVersionKey ProductVersion "${VERSION}"
VIAddVersionKey LegalCopyright ""

; Setup is a 32-bit program, so plain "System32" would give it the 32-bit PowerShell.
!define POWERSHELL '"$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -NonInteractive -ExecutionPolicy Bypass'
!define UNINSTALL_KEY "Software\Microsoft\Windows\CurrentVersion\Uninstall\udiff"
!define ERROR_CANCELLED 1223

Var AllUsers       ; 1 to install for everyone
Var Elevated       ; 1 in the copy started as administrator
Var IsAdmin
Var MachineFolder  ; where udiff is already installed for everyone, or empty
Var UserFolder     ; where udiff is already installed for this user, or empty
Var CustomFolder   ; from /D=
Var TestRegistry   ; registry key under HKCU that stands in for the real ones when testing
Var JustMeButton
Var EveryoneButton

!define MUI_ICON "AppIcon.ico"
!define MUI_UNICON "AppIcon.ico"
!define MUI_WELCOMEFINISHPAGE_BITMAP "installer.bmp"
!define MUI_WELCOMEPAGE_TEXT "This installs ${NAME} ${VERSION}, including the udiff command for terminals and the review skill for Claude Code and Antigravity.$\r$\n$\r$\nYou can keep using ${NAME} while it updates."
!define MUI_FINISHPAGE_TEXT "To use it in a terminal, open a new one and run: udiff"
!define MUI_FINISHPAGE_RUN "$INSTDIR\udiff-gui.exe"
!define MUI_FINISHPAGE_NOAUTOCLOSE
!define MUI_PAGE_CUSTOMFUNCTION_SHOW HideShield ; for coming back from the next page
!insertmacro MUI_PAGE_WELCOME
Page custom ChooseUsers LeaveChooseUsers
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

!macro Fail MESSAGE
    SetDetailsView show
    MessageBox MB_OK|MB_ICONSTOP "${MESSAGE}" /SD IDOK
    Abort
!macroend

!macro RunScript ARGS FAILURE
    nsExec::ExecToLog '${POWERSHELL} -File "$PLUGINSDIR\udiff\install.ps1" ${ARGS}'
    Pop $0
    ${If} $0 != 0
        !insertmacro Fail "${FAILURE} See the details in the setup window."
    ${EndIf}
!macroend

!macro SharedFunctions UN
Function ${UN}ReadState
    UserInfo::GetAccountType
    Pop $0
    ${If} $0 == "Admin"
        StrCpy $IsAdmin 1
    ${EndIf}
    SetRegView 64
    ReadEnvStr $TestRegistry UDIFF_SETUP_REGISTRY
    StrCpy $0 $TestRegistry 15
    ${If} $0 != "HKCU:\Software\"
    ${OrIf} $IsAdmin = 1 ; never let the environment redirect an administrator
        StrCpy $TestRegistry ""
    ${EndIf}
    ${If} $TestRegistry == ""
        ReadRegStr $MachineFolder HKLM "${UNINSTALL_KEY}" InstallLocation
        ReadRegStr $UserFolder HKCU "${UNINSTALL_KEY}" InstallLocation
    ${Else}
        StrCpy $TestRegistry $TestRegistry "" 6 ; without "HKCU:\"
        ReadRegStr $MachineFolder HKCU "$TestRegistry\Machine\${UNINSTALL_KEY}" InstallLocation
        ReadRegStr $UserFolder HKCU "$TestRegistry\${UNINSTALL_KEY}" InstallLocation
    ${EndIf}
    ClearErrors
    ${GetParameters} $0
    ${GetOptions} $0 "/ELEVATED" $1
    ${IfNot} ${Errors}
        StrCpy $Elevated 1
    ${EndIf}
FunctionEnd

; Runs program $1 with parameters $2 as administrator and waits. Sets $0 to its exit code.
Function ${UN}RunElevated
    StrCpy $3 "runas"
    ${If} $TestRegistry != ""
        StrCpy $3 "open"
    ${EndIf}
    System::Call '*(&i60) p.r4'
    ; SHELLEXECUTEINFO, with SEE_MASK_NOCLOSEPROCESS
    System::Call '*$4(i 60, i 0x40, p $HWNDPARENT, t r3, t r1, t r2, t "$WINDIR", i 1)'
    System::Call 'shell32::ShellExecuteExW(p r4) i.r5 ?e'
    Pop $0 ; the error code
    ${If} $5 = 0
        ${If} $0 = 0
            StrCpy $0 1
        ${EndIf}
    ${Else}
        System::Call '*$4(i, i, p, p, p, p, p, i, p, p, p, p, i, p, p.r5)'
        System::Call 'kernel32::WaitForSingleObject(p r5, i -1)'
        System::Call 'kernel32::GetExitCodeProcess(p r5, *i.r0) i.r6'
        ${If} $5 = 0
        ${OrIf} $6 = 0
            StrCpy $0 1 ; no way to tell whether it worked
        ${EndIf}
        System::Call 'kernel32::CloseHandle(p r5)'
    ${EndIf}
    System::Free $4
FunctionEnd
!macroend
!insertmacro SharedFunctions ""
!insertmacro SharedFunctions "un."

Function SetFolder
    ${If} $CustomFolder != ""
        StrCpy $INSTDIR $CustomFolder
    ${ElseIf} $AllUsers = 1
        StrCpy $INSTDIR "$PROGRAMFILES64\udiff"
        ${If} $MachineFolder != ""
            StrCpy $INSTDIR $MachineFolder
        ${EndIf}
    ${Else}
        StrCpy $INSTDIR "$LOCALAPPDATA\Programs\udiff"
        ${If} $UserFolder != ""
            StrCpy $INSTDIR $UserFolder
        ${EndIf}
    ${EndIf}
FunctionEnd

Function .onInit
    ${IfNot} ${RunningX64}
    ${OrIfNot} ${AtLeastWin10}
        MessageBox MB_OK|MB_ICONSTOP "${NAME} needs 64-bit Windows 10 or later." /SD IDOK
        Abort
    ${EndIf}
    StrCpy $CustomFolder $INSTDIR ; only set by /D=, as there is no InstallDir
    Call ReadState
    ClearErrors
    ${GetParameters} $0
    ${GetOptions} $0 "/ALLUSERS" $1
    ${IfNot} ${Errors}
    ${OrIf} $MachineFolder != "" ; update that copy, so there are never two
        StrCpy $AllUsers 1
    ${EndIf}
    Call SetFolder
FunctionEnd

Function ChooseUsers
    !insertmacro MUI_HEADER_TEXT "Who should ${NAME} be installed for?" ""
    nsDialogs::Create 1018
    Pop $0
    ${NSD_CreateRadioButton} 0 8u 100% 12u "&Just me (recommended)"
    Pop $JustMeButton
    ${NSD_CreateLabel} 12u 22u 95% 20u "Installs in your user folder. Doesn't need an administrator."
    Pop $0
    ${NSD_CreateRadioButton} 0 50u 100% 12u "&Everyone who uses this PC"
    Pop $EveryoneButton
    ${NSD_CreateLabel} 12u 64u 95% 28u "Installs in Program Files. Needs an administrator to install, update and remove. The review skill for Claude Code and Antigravity is only added to your account."
    Pop $0
    ${If} $AllUsers = 1
        ${NSD_Check} $EveryoneButton
    ${Else}
        ${NSD_Check} $JustMeButton
    ${EndIf}
    ${If} $MachineFolder != ""
        EnableWindow $JustMeButton 0
        ${NSD_CreateLabel} 0 102u 100% 20u "${NAME} is already installed for everyone, so this updates it. To switch to just you, uninstall it first."
        Pop $0
    ${ElseIf} $UserFolder != ""
        ${NSD_CreateLabel} 0 102u 100% 20u "${NAME} is already installed for just you. Choosing everyone replaces that copy."
        Pop $0
    ${EndIf}
    ${NSD_OnClick} $JustMeButton UpdateShield
    ${NSD_OnClick} $EveryoneButton UpdateShield
    Push $0
    Call UpdateShield
    nsDialogs::Show
FunctionEnd

; Shows the administrator shield on the Install button when Windows will ask for approval.
Function UpdateShield
    Pop $0
    GetDlgItem $1 $HWNDPARENT 1
    ${NSD_GetState} $EveryoneButton $2
    ${If} $2 = ${BST_CHECKED}
    ${AndIf} $IsAdmin != 1
        SendMessage $1 ${BCM_SETSHIELD} 0 1
    ${Else}
        SendMessage $1 ${BCM_SETSHIELD} 0 0
    ${EndIf}
FunctionEnd

Function LeaveChooseUsers
    ${NSD_GetState} $EveryoneButton $0
    StrCpy $AllUsers 0
    ${If} $0 = ${BST_CHECKED}
        StrCpy $AllUsers 1
    ${EndIf}
    Call HideShield
    Call SetFolder
FunctionEnd

Function HideShield
    GetDlgItem $1 $HWNDPARENT 1
    SendMessage $1 ${BCM_SETSHIELD} 0 0
FunctionEnd

Section
    ${If} $AllUsers = 1
    ${AndIf} $UserFolder == $INSTDIR
        !insertmacro Fail "${NAME} is already installed for just you in that folder. Choose another one to install it for everyone."
    ${EndIf}
    InitPluginsDir
    SetOutPath "$PLUGINSDIR\udiff"
    ${If} $AllUsers = 1
    ${AndIf} $IsAdmin != 1
    ${AndIf} $Elevated != 1
        File "install.ps1"
        File "${SOURCE}\SKILL.md"
        SetOutPath "$PROFILE" ; the folder to start in, and lets the temporary files be deleted
        DetailPrint "Waiting for administrator approval..."
        StrCpy $1 $EXEPATH
        StrCpy $2 "/ELEVATED /ALLUSERS /S /D=$INSTDIR"
        Call RunElevated
        ${If} $0 = ${ERROR_CANCELLED}
            !insertmacro Fail "${NAME} was not installed, because an administrator didn't approve it."
        ${ElseIf} $0 <> 0
            !insertmacro Fail "${NAME} could not be installed for everyone (error $0)."
        ${EndIf}
    ${Else}
        File /r "${SOURCE}\*"
        SetOutPath "$PROFILE"
        StrCpy $1 ""
        ${If} $AllUsers = 1
            StrCpy $1 "-AllUsers"
        ${EndIf}
        !insertmacro RunScript '-Part App $1 -Destination "$INSTDIR"' "${NAME} could not be installed."
        ClearErrors
        WriteUninstaller "$INSTDIR\uninstall.exe"
        ${If} ${Errors}
            !insertmacro Fail "${NAME}'s uninstaller could not be written to $INSTDIR."
        ${EndIf}
    ${EndIf}
    ${If} $Elevated != 1
        ${If} $AllUsers = 1
        ${AndIf} $UserFolder != ""
            DetailPrint "Removing the copy that was installed for just you..."
            !insertmacro RunScript '-Uninstall -Part App -Destination "$UserFolder"' "${NAME} is installed for everyone, but the copy for just you could not be removed."
            Delete "$UserFolder\uninstall.exe"
            RMDir "$UserFolder" ; only if empty
        ${EndIf}
        !insertmacro RunScript '-Part Skills' "${NAME} is installed, but its review skill could not be added."
    ${EndIf}
SectionEnd

Function un.onInit
    Call un.ReadState
    ${If} $MachineFolder == $INSTDIR
        StrCpy $AllUsers 1
    ${EndIf}
FunctionEnd

Section Uninstall
    InitPluginsDir
    SetOutPath "$PLUGINSDIR\udiff"
    File "install.ps1"
    SetOutPath "$TEMP"
    ${If} $AllUsers = 1
    ${AndIf} $IsAdmin != 1
    ${AndIf} $Elevated != 1
        DetailPrint "Waiting for administrator approval..."
        ; Not $EXEPATH: that's a copy in the user's temporary folder, where other programs could replace it.
        StrCpy $1 "$INSTDIR\uninstall.exe"
        StrCpy $2 "/ELEVATED /S _?=$INSTDIR" ; _?= makes it run from there and finish before returning
        Call un.RunElevated
        ${If} $0 = ${ERROR_CANCELLED}
            !insertmacro Fail "${NAME} was not removed, because an administrator didn't approve it."
        ${ElseIf} $0 <> 0
            !insertmacro Fail "${NAME} could not be removed (error $0)."
        ${EndIf}
        ${For} $1 1 50 ; its last file goes just after it exits
            ${IfThen} ${FileExists} "$INSTDIR\uninstall.exe" ${|} Sleep 200 ${|}
        ${Next}
    ${Else}
        StrCpy $1 ""
        ${If} $AllUsers = 1
            StrCpy $1 "-AllUsers"
        ${EndIf}
        ${If} $EXEPATH == "$INSTDIR\uninstall.exe" ; it can't delete itself while it's running
            System::Call 'kernel32::GetCurrentProcessId() i.r2'
            StrCpy $1 "$1 -FinishAfter $2"
        ${EndIf}
        !insertmacro RunScript '-Uninstall $1 -Destination "$INSTDIR"' "${NAME} could not be removed."
        Delete "$INSTDIR\uninstall.exe"
        RMDir "$INSTDIR" ; only if empty
    ${EndIf}
    ${If} $Elevated != 1
        !insertmacro RunScript '-Uninstall -Part Skills' "${NAME} was removed, but its review skill could not be."
    ${EndIf}
SectionEnd
