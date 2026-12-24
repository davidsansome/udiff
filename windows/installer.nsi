; Builds the setup program. scripts\build-windows.ps1 runs this with VERSION, NUMERIC_VERSION, SOURCE and OUTPUT defined.
; install.ps1 does the actual installing, because it can replace files while udiff is running.
Unicode true
SetCompressor /SOLID lzma
!include MUI2.nsh
!include LogicLib.nsh
!include WinVer.nsh
!include x64.nsh

!define NAME "${U+03BC}diff"
Name "${NAME}"
OutFile "${OUTPUT}"
InstallDir "$LOCALAPPDATA\Programs\udiff"
RequestExecutionLevel user ; installs for the current user only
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

!define MUI_ICON "AppIcon.ico"
!define MUI_UNICON "AppIcon.ico"
!define MUI_WELCOMEFINISHPAGE_BITMAP "installer.bmp"
!define MUI_WELCOMEPAGE_TEXT "This installs ${NAME} ${VERSION} for your user account, including the udiff command for terminals and the review skill for Claude Code and Antigravity.$\r$\n$\r$\nYou can keep using ${NAME} while it updates."
!define MUI_FINISHPAGE_TEXT "To use it in a terminal, open a new one and run: udiff"
!define MUI_FINISHPAGE_RUN "$INSTDIR\udiff-gui.exe"
!define MUI_FINISHPAGE_NOAUTOCLOSE
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"

!macro RunScript ARGS FAILURE
    nsExec::ExecToLog '${ARGS}'
    Pop $0
    ${If} $0 != 0
        SetDetailsView show
        MessageBox MB_OK|MB_ICONSTOP "${FAILURE} See the details in the setup window." /SD IDOK
        Abort
    ${EndIf}
!macroend

Function .onInit
    ${IfNot} ${RunningX64}
    ${OrIfNot} ${AtLeastWin10}
        MessageBox MB_OK|MB_ICONSTOP "${NAME} needs 64-bit Windows 10 or later." /SD IDOK
        Abort
    ${EndIf}
FunctionEnd

Section
    InitPluginsDir
    SetOutPath "$PLUGINSDIR\udiff"
    File /r "${SOURCE}\*"
    SetOutPath "$PROFILE" ; the folder to start in, and lets the temporary files be deleted
    !insertmacro RunScript '${POWERSHELL} -File "$PLUGINSDIR\udiff\install.ps1" -Destination "$INSTDIR"' "${NAME} could not be installed."
    WriteUninstaller "$INSTDIR\uninstall.exe"
SectionEnd

Section Uninstall
    SetOutPath "$TEMP"
    !insertmacro RunScript '${POWERSHELL} -File "$INSTDIR\install.ps1" -Uninstall -Destination "$INSTDIR"' "${NAME} could not be removed."
    Delete "$INSTDIR\uninstall.exe"
    RMDir "$INSTDIR" ; only if empty
SectionEnd
