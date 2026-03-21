Unicode true
RequestExecutionLevel user
SilentInstall silent
AutoCloseWindow true
ShowInstDetails nevershow
CRCCheck on

!ifndef PROJECT_DIR
  !error "PROJECT_DIR is required"
!endif

!ifndef OUTPUT_EXE
  !error "OUTPUT_EXE is required"
!endif

!ifndef LAUNCH_COMMAND_FILE
  !error "LAUNCH_COMMAND_FILE is required"
!endif

!include "${LAUNCH_COMMAND_FILE}"

!ifndef LAUNCH_EXEC_COMMAND
  !error "LAUNCH_EXEC_COMMAND is required"
!endif

!ifndef LAUNCH_WORKDIR
  !error "LAUNCH_WORKDIR is required"
!endif

Name "NSIS_TransLauncher"
OutFile "${OUTPUT_EXE}"
!ifdef APP_ICON
Icon "${APP_ICON}"
!endif

Section
  InitPluginsDir
  SetOutPath "$PLUGINSDIR\app"
  File /r "${PROJECT_DIR}\*"
  SetOutPath "${LAUNCH_WORKDIR}"
  ClearErrors
  ExecWait '${LAUNCH_EXEC_COMMAND}' $0
  IfErrors 0 +2
    StrCpy $0 9009
  RMDir /r "$PLUGINSDIR\app"
  SetErrorLevel $0
SectionEnd
