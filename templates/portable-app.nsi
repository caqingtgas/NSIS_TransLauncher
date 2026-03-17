Unicode true
RequestExecutionLevel user
SilentInstall silent
AutoCloseWindow true
ShowInstDetails nevershow
CRCCheck on

!ifndef PAYLOAD_DIR
  !error "PAYLOAD_DIR is required"
!endif

!ifndef OUTPUT_EXE
  !error "OUTPUT_EXE is required"
!endif

Name "NSIS_TransLauncher"
OutFile "${OUTPUT_EXE}"

Section
  InitPluginsDir
  SetOutPath "$PLUGINSDIR\app"
  File /r "${PAYLOAD_DIR}\*"
  ExecWait '"$SYSDIR\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "$PLUGINSDIR\app\__nsis_launch__.ps1"'
  RMDir /r "$PLUGINSDIR\app"
SectionEnd
