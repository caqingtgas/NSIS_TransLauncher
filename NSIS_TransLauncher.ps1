[CmdletBinding()]
param(
  [string]$ProjectDir,
  [string]$EntryFile,
  [string]$OutputDir,
  [string]$OutputName,
  [switch]$NoGui
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:LauncherScript = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Path }
$script:AppRoot = Split-Path -Parent $script:LauncherScript
$script:NsisTemplate = Join-Path $script:AppRoot 'templates\portable-app.nsi'
$script:DefaultMakensis = 'C:\Program Files (x86)\NSIS\makensis.exe'

function Resolve-NormalPath {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PathValue
  )

  $resolved = Resolve-Path -LiteralPath $PathValue -ErrorAction Stop
  return $resolved.ProviderPath
}

function Get-MakensisPath {
  if (Test-Path $script:DefaultMakensis) {
    return $script:DefaultMakensis
  }

  $command = Get-Command makensis.exe -ErrorAction SilentlyContinue
  if ($command) {
    return $command.Source
  }

  throw '未找到 makensis.exe，请先安装 NSIS。'
}

function Get-LauncherScriptPath {
  $candidates = @(
    $script:LauncherScript,
    (Join-Path $script:AppRoot 'NSIS_TransLauncher.ps1'),
    $PSCommandPath
  ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

  foreach ($candidate in $candidates) {
    try {
      if (Test-Path -LiteralPath $candidate) {
        return (Resolve-Path -LiteralPath $candidate).ProviderPath
      }
    }
    catch {
    }
  }

  throw '未能确定主脚本路径，无法启动后台打包任务。'
}

function Test-NSISInstalled {
  try {
    $null = Get-MakensisPath
    return $true
  }
  catch {
    return $false
  }
}

function Install-NSIS {
  param(
    [scriptblock]$Log = { param($Message) }
  )

  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  if (-not $winget) {
    throw '未检测到 winget，无法自动安装 NSIS。请先安装 winget 或手动安装 NSIS。'
  }

  & $Log '未检测到 NSIS，开始自动安装...'
  & $Log '将调用 winget 安装 NSIS，安装过程中可能出现系统权限确认。'

  $arguments = @(
    'install',
    '--id', 'NSIS.NSIS',
    '-e',
    '--accept-package-agreements',
    '--accept-source-agreements',
    '--disable-interactivity'
  )

  $process = Start-Process -FilePath $winget.Source -ArgumentList $arguments -Wait -PassThru
  if ($process.ExitCode -ne 0) {
    throw "winget 安装 NSIS 失败，退出码: $($process.ExitCode)"
  }

  Start-Sleep -Seconds 2
  & $Log 'NSIS 自动安装完成，重新检查环境...'
}

function Ensure-NSISAvailable {
  param(
    [scriptblock]$Log = { param($Message) }
  )

  if (Test-NSISInstalled) {
    return Get-MakensisPath
  }

  Install-NSIS -Log $Log

  if (-not (Test-NSISInstalled)) {
    throw 'NSIS 安装流程已执行，但仍未找到 makensis.exe。请检查安装是否成功。'
  }

  $makensis = Get-MakensisPath
  & $Log "已找到 NSIS: $makensis"
  return $makensis
}

function Test-DirectoryWritable {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PathValue
  )

  try {
    $targetDir = if (Test-Path -LiteralPath $PathValue) {
      Resolve-NormalPath $PathValue
    }
    else {
      Split-Path -Parent ([System.IO.Path]::GetFullPath($PathValue))
    }

    if (-not $targetDir) {
      return $false
    }

    if (-not (Test-Path -LiteralPath $targetDir)) {
      return $false
    }

    $probeFile = Join-Path $targetDir ("nsis_translauncher_probe_{0}.tmp" -f ([guid]::NewGuid().ToString('N')))
    Set-Content -LiteralPath $probeFile -Value 'ok' -Encoding ASCII
    Remove-Item -LiteralPath $probeFile -Force
    return $true
  }
  catch {
    return $false
  }
}

function Get-EnvironmentStatus {
  $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
  $nsisFound = Test-NSISInstalled
  $tempDir = [System.IO.Path]::GetFullPath($env:TEMP)

  return @(
    [pscustomobject]@{
      Name = 'PowerShell'
      Status = '正常'
      Detail = $PSHOME
    }
    [pscustomobject]@{
      Name = 'winget'
      Status = if ($winget) { '可用' } else { '缺失' }
      Detail = if ($winget) { $winget.Source } else { '自动安装 NSIS 将不可用' }
    }
    [pscustomobject]@{
      Name = 'NSIS'
      Status = if ($nsisFound) { '已安装' } else { '未安装' }
      Detail = if ($nsisFound) { Get-MakensisPath } else { '打包时将尝试自动安装' }
    }
    [pscustomobject]@{
      Name = '临时目录'
      Status = if (Test-DirectoryWritable $tempDir) { '可写' } else { '不可写' }
      Detail = $tempDir
    }
  )
}

function Get-PrecheckFindings {
  param(
    [string]$ProjectPath,
    [string]$EntryPath,
    [string]$OutputPath
  )

  $findings = New-Object System.Collections.Generic.List[object]

  if (-not $ProjectPath) {
    $findings.Add([pscustomobject]@{ Level = '提示'; Message = '请选择项目目录。' })
    return $findings
  }

  if (-not (Test-Path -LiteralPath $ProjectPath)) {
    $findings.Add([pscustomobject]@{ Level = '错误'; Message = '项目目录不存在。' })
    return $findings
  }

  $projectPath = Resolve-NormalPath $ProjectPath
  $projectItem = Get-Item -LiteralPath $projectPath
  if (-not $projectItem.PSIsContainer) {
    $findings.Add([pscustomobject]@{ Level = '错误'; Message = '项目目录不是文件夹。' })
    return $findings
  }

  $findings.Add([pscustomobject]@{ Level = '通过'; Message = '项目目录存在。' })

  if (-not $EntryPath) {
    $findings.Add([pscustomobject]@{ Level = '提示'; Message = '请选择项目目录内部的启动文件。' })
  }
  elseif (-not (Test-Path -LiteralPath $EntryPath)) {
    $findings.Add([pscustomobject]@{ Level = '错误'; Message = '启动文件不存在。' })
  }
  else {
    $entryPath = Resolve-NormalPath $EntryPath
    if (Test-PathWithinRoot -RootPath $projectPath -ChildPath $entryPath) {
      $findings.Add([pscustomobject]@{ Level = '通过'; Message = '启动文件位于项目目录内部。' })
    }
    else {
      $findings.Add([pscustomobject]@{ Level = '错误'; Message = '启动文件必须位于项目目录内部。' })
    }

    $entryExtension = [System.IO.Path]::GetExtension($entryPath).ToLowerInvariant()
    if ($entryExtension -in @('.vbs', '.js')) {
      $findings.Add([pscustomobject]@{ Level = '警告'; Message = "当前入口类型 $entryExtension 属于实验支持，稳定性不如 .exe/.bat/.cmd/.ps1。" })
    }
  }

  $exeCount = (Get-ChildItem -LiteralPath $projectPath -Filter '*.exe' -File -ErrorAction SilentlyContinue | Measure-Object).Count
  if ($exeCount -gt 1) {
    $findings.Add([pscustomobject]@{ Level = '提示'; Message = "项目根目录下检测到 $exeCount 个 .exe 文件，请确认启动文件选择正确。" })
  }

  $driverCount = (Get-ChildItem -LiteralPath $projectPath -Recurse -Filter '*.sys' -File -ErrorAction SilentlyContinue | Measure-Object).Count
  if ($driverCount -gt 0) {
    $findings.Add([pscustomobject]@{ Level = '警告'; Message = '检测到 .sys 驱动文件，这类程序通常不适合 NSIS 解包式主线。' })
  }

  $updaterFiles = Get-ChildItem -LiteralPath $projectPath -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '(?i)(update|updater|auto.?update|unins)' } |
    Select-Object -First 5
  if ($updaterFiles) {
    $findings.Add([pscustomobject]@{ Level = '警告'; Message = '检测到疑似更新器/卸载器文件，打包后可能与自更新逻辑冲突。' })
  }

  $projectSize = (Get-ChildItem -LiteralPath $projectPath -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
  if ($projectSize -gt 500MB) {
    $findings.Add([pscustomobject]@{ Level = '提示'; Message = ('项目体积约 {0:N1} MB，首次启动时解压会比较慢。' -f ($projectSize / 1MB)) })
  }

  if ($OutputPath) {
    $outputWritable = Test-DirectoryWritable $OutputPath
    if ($outputWritable) {
      $findings.Add([pscustomobject]@{ Level = '通过'; Message = '输出目录可写。' })
    }
    else {
      $findings.Add([pscustomobject]@{ Level = '错误'; Message = '输出目录不可写，或其父目录不可写。' })
    }
  }
  else {
    $defaultOutputDir = Get-DefaultOutputDir -ProjectPath $projectPath
    if (Test-DirectoryWritable $defaultOutputDir) {
      $findings.Add([pscustomobject]@{ Level = '通过'; Message = "默认输出目录可写：$defaultOutputDir" })
    }
    else {
      $findings.Add([pscustomobject]@{ Level = '错误'; Message = "默认输出目录不可写：$defaultOutputDir" })
    }
  }

  return $findings
}

function Format-StatusLines {
  param(
    [Parameter(Mandatory = $true)]
    [object[]]$Items
  )

  return (($Items | ForEach-Object { '[{0}] {1} - {2}' -f $_.Status, $_.Name, $_.Detail }) -join [Environment]::NewLine)
}

function Format-PrecheckLines {
  param(
    [Parameter(Mandatory = $true)]
    [object[]]$Items
  )

  return (($Items | ForEach-Object { '[{0}] {1}' -f $_.Level, $_.Message }) -join [Environment]::NewLine)
}

function Test-PathWithinRoot {
  param(
    [Parameter(Mandatory = $true)]
    [string]$RootPath,
    [Parameter(Mandatory = $true)]
    [string]$ChildPath
  )

  $rootUri = [System.Uri]((Resolve-NormalPath $RootPath).TrimEnd('\') + '\')
  $childUri = [System.Uri](Resolve-NormalPath $ChildPath)
  return $rootUri.IsBaseOf($childUri)
}

function Get-RelativeWindowsPath {
  param(
    [Parameter(Mandatory = $true)]
    [string]$BasePath,
    [Parameter(Mandatory = $true)]
    [string]$TargetPath
  )

  $baseUri = [System.Uri]((Resolve-NormalPath $BasePath).TrimEnd('\') + '\')
  $targetUri = [System.Uri](Resolve-NormalPath $TargetPath)
  $relativeUri = $baseUri.MakeRelativeUri($targetUri)
  return [System.Uri]::UnescapeDataString($relativeUri.ToString()).Replace('/', '\')
}

function Get-DefaultOutputDir {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath
  )

  return Split-Path -Parent (Resolve-NormalPath $ProjectPath)
}

function Get-DefaultOutputName {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath
  )

  $leaf = Split-Path -Leaf (Resolve-NormalPath $ProjectPath)
  return "$leaf-单文件.exe"
}

function Write-LaunchScript {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PayloadDir,
    [Parameter(Mandatory = $true)]
    [string]$EntryRelativePath
  )

  $extension = [System.IO.Path]::GetExtension($EntryRelativePath).ToLowerInvariant()
  $entryDirectory = Split-Path -Parent $EntryRelativePath
  $escapedRelativePath = $EntryRelativePath.Replace("'", "''")
  $escapedEntryDirectory = $entryDirectory.Replace("'", "''")

  $scriptContent = @"
`$ErrorActionPreference = 'Stop'
`$scriptDir = Split-Path -Parent `$MyInvocation.MyCommand.Path
`$entryRelativePath = '$escapedRelativePath'
`$entryPath = Join-Path `$scriptDir `$entryRelativePath
`$logFile = Join-Path `$env:TEMP 'NSIS_TransLauncher-launch.log'

function Write-LaunchLog {
  param([string]`$Message)
  `$line = "[{0}] {1}" -f ([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')), `$Message
  Add-Content -LiteralPath `$logFile -Value `$line -Encoding UTF8
}

Write-LaunchLog "wrapper start entry=`$entryPath"

if (-not (Test-Path -LiteralPath `$entryPath)) {
  Write-LaunchLog "entry missing"
  throw "Entry file not found: `$entryPath"
}

`$entryDir = if ('$escapedEntryDirectory') { Join-Path `$scriptDir '$escapedEntryDirectory' } else { `$scriptDir }
Set-Location -LiteralPath `$entryDir
Write-LaunchLog "working directory=`$entryDir"

switch ('$extension') {
  '.bat' {
    Write-LaunchLog 'launch .bat'
    & `$env:ComSpec /c "`"`$entryPath`""
    exit `$LASTEXITCODE
  }
  '.cmd' {
    Write-LaunchLog 'launch .cmd'
    & `$env:ComSpec /c "`"`$entryPath`""
    exit `$LASTEXITCODE
  }
  '.ps1' {
    Write-LaunchLog 'launch .ps1'
    & powershell -ExecutionPolicy Bypass -File `$entryPath
    exit `$LASTEXITCODE
  }
  '.exe' {
    Write-LaunchLog 'launch .exe'
    `$process = Start-Process -FilePath `$entryPath -WorkingDirectory `$entryDir -Wait -PassThru
    Write-LaunchLog "exit code=`$(`$process.ExitCode)"
    exit `$process.ExitCode
  }
  '.com' {
    Write-LaunchLog 'launch .com'
    `$process = Start-Process -FilePath `$entryPath -WorkingDirectory `$entryDir -Wait -PassThru
    Write-LaunchLog "exit code=`$(`$process.ExitCode)"
    exit `$process.ExitCode
  }
  default {
    Write-LaunchLog 'launch default via Start-Process'
    `$process = Start-Process -FilePath `$entryPath -WorkingDirectory `$entryDir -Wait -PassThru
    Write-LaunchLog "exit code=`$(`$process.ExitCode)"
    exit `$process.ExitCode
  }
}
"@

  $launchScriptPath = Join-Path $PayloadDir '__nsis_launch__.ps1'
  Set-Content -LiteralPath $launchScriptPath -Value $scriptContent -Encoding UTF8
}

function Invoke-PackageBuild {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,
    [Parameter(Mandatory = $true)]
    [string]$EntryPath,
    [string]$OutputPath,
    [string]$OutputFileName,
  [scriptblock]$Log = { param($Message) }
  )

  if (-not $ProjectPath) {
    throw '请先选择项目目录。'
  }

  if (-not $EntryPath) {
    throw '请先选择启动文件。'
  }

  $projectPath = Resolve-NormalPath $ProjectPath
  $entryPath = Resolve-NormalPath $EntryPath

  if (-not (Test-PathWithinRoot -RootPath $projectPath -ChildPath $entryPath)) {
    throw '启动文件必须位于项目目录内部。'
  }

  if (-not $OutputPath) {
    $OutputPath = Get-DefaultOutputDir -ProjectPath $projectPath
  }

  if (-not $OutputFileName) {
    $OutputFileName = Get-DefaultOutputName -ProjectPath $projectPath
  }

  $invalidNameChars = [System.IO.Path]::GetInvalidFileNameChars()
  foreach ($char in $invalidNameChars) {
    if ($OutputFileName.Contains($char)) {
      throw "输出文件名包含非法字符: $char"
    }
  }

  if (-not $OutputFileName.ToLowerInvariant().EndsWith('.exe')) {
    $OutputFileName += '.exe'
  }

  $outputPath = [System.IO.Path]::GetFullPath($OutputPath)
  $outputExe = Join-Path $outputPath $OutputFileName
  $makensis = Ensure-NSISAvailable -Log $Log
  $entryRelativePath = Get-RelativeWindowsPath -BasePath $projectPath -TargetPath $entryPath
  $buildId = [Guid]::NewGuid().ToString('N')
  $stageRoot = Join-Path $env:TEMP "NSIS_TransLauncher\$buildId"
  $payloadDir = Join-Path $stageRoot 'payload'

  & $Log "项目目录: $projectPath"
  & $Log "启动文件: $entryRelativePath"
  & $Log "输出目录: $outputPath"
  & $Log "输出文件: $OutputFileName"
  & $Log "NSIS: $makensis"
  & $Log "临时构建目录: $stageRoot"

  if (-not (Test-Path $script:NsisTemplate)) {
    throw "NSIS 模板不存在: $script:NsisTemplate"
  }

  if (Test-Path $stageRoot) {
    Remove-Item -Recurse -Force $stageRoot
  }

  New-Item -ItemType Directory -Force -Path $payloadDir | Out-Null
  New-Item -ItemType Directory -Force -Path $outputPath | Out-Null

  try {
    & $Log '复制项目目录...'
    Copy-Item -Recurse -Force (Join-Path $projectPath '*') $payloadDir

    & $Log '生成启动包装脚本...'
    Write-LaunchScript -PayloadDir $payloadDir -EntryRelativePath $entryRelativePath

    if (Test-Path $outputExe) {
      & $Log '发现同名输出文件，先删除旧文件...'
      Remove-Item -Force $outputExe
    }

    & $Log '调用 NSIS 编译...'
    & $makensis /INPUTCHARSET UTF8 "/DPAYLOAD_DIR=$payloadDir" "/DOUTPUT_EXE=$outputExe" $script:NsisTemplate | Out-Host

    if (-not (Test-Path $outputExe)) {
      throw "NSIS 未生成输出文件: $outputExe"
    }

    $hash = (Get-FileHash -Algorithm SHA256 $outputExe).Hash
    & $Log "打包完成: $outputExe"
    & $Log "SHA256: $hash"
    return $outputExe
  }
  finally {
    if (Test-Path $stageRoot) {
      Remove-Item -Recurse -Force $stageRoot -ErrorAction SilentlyContinue
    }
  }
}

function Get-PlannedOutputInfo {
  param(
    [string]$ProjectPath,
    [string]$OutputPath,
    [string]$OutputFileName
  )

  if (-not $ProjectPath -or -not (Test-Path -LiteralPath $ProjectPath)) {
    return $null
  }

  $resolvedProjectPath = Resolve-NormalPath $ProjectPath
  $resolvedOutputPath = if ($OutputPath) {
    [System.IO.Path]::GetFullPath($OutputPath)
  }
  else {
    Get-DefaultOutputDir -ProjectPath $resolvedProjectPath
  }

  $resolvedOutputName = if ($OutputFileName) {
    $OutputFileName
  }
  else {
    Get-DefaultOutputName -ProjectPath $resolvedProjectPath
  }

  if (-not $resolvedOutputName.ToLowerInvariant().EndsWith('.exe')) {
    $resolvedOutputName += '.exe'
  }

  return [pscustomobject]@{
    OutputDir = $resolvedOutputPath
    OutputName = $resolvedOutputName
    OutputExe = Join-Path $resolvedOutputPath $resolvedOutputName
  }
}

function New-MainForm {
  $form = New-Object System.Windows.Forms.Form
  $form.Text = 'NSIS_TransLauncher'
  $form.StartPosition = 'CenterScreen'
  $form.Size = New-Object System.Drawing.Size(840, 860)
  $form.MinimumSize = New-Object System.Drawing.Size(840, 860)

  $font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
  $form.Font = $font

  $groupEnv = New-Object System.Windows.Forms.GroupBox
  $groupEnv.Text = '环境状态'
  $groupEnv.Location = New-Object System.Drawing.Point(20, 15)
  $groupEnv.Size = New-Object System.Drawing.Size(780, 125)
  $form.Controls.Add($groupEnv)

  $textEnv = New-Object System.Windows.Forms.TextBox
  $textEnv.Location = New-Object System.Drawing.Point(15, 25)
  $textEnv.Size = New-Object System.Drawing.Size(630, 82)
  $textEnv.Multiline = $true
  $textEnv.ReadOnly = $true
  $textEnv.ScrollBars = 'Vertical'
  $groupEnv.Controls.Add($textEnv)

  $buttonRefreshEnv = New-Object System.Windows.Forms.Button
  $buttonRefreshEnv.Text = '刷新环境'
  $buttonRefreshEnv.Location = New-Object System.Drawing.Point(660, 28)
  $buttonRefreshEnv.Size = New-Object System.Drawing.Size(100, 32)
  $groupEnv.Controls.Add($buttonRefreshEnv)

  $labelEnvHint = New-Object System.Windows.Forms.Label
  $labelEnvHint.Text = '缺少 NSIS 时，打包阶段会自动尝试安装。'
  $labelEnvHint.Location = New-Object System.Drawing.Point(658, 70)
  $labelEnvHint.Size = New-Object System.Drawing.Size(105, 38)
  $groupEnv.Controls.Add($labelEnvHint)

  $groupPrecheck = New-Object System.Windows.Forms.GroupBox
  $groupPrecheck.Text = '基础预检'
  $groupPrecheck.Location = New-Object System.Drawing.Point(20, 150)
  $groupPrecheck.Size = New-Object System.Drawing.Size(780, 150)
  $form.Controls.Add($groupPrecheck)

  $textPrecheck = New-Object System.Windows.Forms.TextBox
  $textPrecheck.Location = New-Object System.Drawing.Point(15, 25)
  $textPrecheck.Size = New-Object System.Drawing.Size(630, 108)
  $textPrecheck.Multiline = $true
  $textPrecheck.ReadOnly = $true
  $textPrecheck.ScrollBars = 'Vertical'
  $groupPrecheck.Controls.Add($textPrecheck)

  $buttonRefreshPrecheck = New-Object System.Windows.Forms.Button
  $buttonRefreshPrecheck.Text = '重新预检'
  $buttonRefreshPrecheck.Location = New-Object System.Drawing.Point(660, 28)
  $buttonRefreshPrecheck.Size = New-Object System.Drawing.Size(100, 32)
  $groupPrecheck.Controls.Add($buttonRefreshPrecheck)

  $labelPrecheckHint = New-Object System.Windows.Forms.Label
  $labelPrecheckHint.Text = '这是快速规则预检，不等于 100% 兼容性结论。'
  $labelPrecheckHint.Location = New-Object System.Drawing.Point(658, 70)
  $labelPrecheckHint.Size = New-Object System.Drawing.Size(105, 48)
  $groupPrecheck.Controls.Add($labelPrecheckHint)

  $labelProject = New-Object System.Windows.Forms.Label
  $labelProject.Text = '项目目录'
  $labelProject.Location = New-Object System.Drawing.Point(20, 320)
  $labelProject.AutoSize = $true
  $form.Controls.Add($labelProject)

  $textProject = New-Object System.Windows.Forms.TextBox
  $textProject.Location = New-Object System.Drawing.Point(20, 345)
  $textProject.Size = New-Object System.Drawing.Size(600, 28)
  $form.Controls.Add($textProject)

  $buttonProject = New-Object System.Windows.Forms.Button
  $buttonProject.Text = '浏览...'
  $buttonProject.Location = New-Object System.Drawing.Point(640, 343)
  $buttonProject.Size = New-Object System.Drawing.Size(110, 30)
  $form.Controls.Add($buttonProject)

  $labelEntry = New-Object System.Windows.Forms.Label
  $labelEntry.Text = '启动文件'
  $labelEntry.Location = New-Object System.Drawing.Point(20, 390)
  $labelEntry.AutoSize = $true
  $form.Controls.Add($labelEntry)

  $textEntry = New-Object System.Windows.Forms.TextBox
  $textEntry.Location = New-Object System.Drawing.Point(20, 415)
  $textEntry.Size = New-Object System.Drawing.Size(600, 28)
  $form.Controls.Add($textEntry)

  $buttonEntry = New-Object System.Windows.Forms.Button
  $buttonEntry.Text = '浏览...'
  $buttonEntry.Location = New-Object System.Drawing.Point(640, 413)
  $buttonEntry.Size = New-Object System.Drawing.Size(110, 30)
  $form.Controls.Add($buttonEntry)

  $labelOutput = New-Object System.Windows.Forms.Label
  $labelOutput.Text = '输出目录（留空则默认直接输出到项目目录同级）'
  $labelOutput.Location = New-Object System.Drawing.Point(20, 460)
  $labelOutput.AutoSize = $true
  $form.Controls.Add($labelOutput)

  $textOutput = New-Object System.Windows.Forms.TextBox
  $textOutput.Location = New-Object System.Drawing.Point(20, 485)
  $textOutput.Size = New-Object System.Drawing.Size(600, 28)
  $form.Controls.Add($textOutput)

  $buttonOutput = New-Object System.Windows.Forms.Button
  $buttonOutput.Text = '浏览...'
  $buttonOutput.Location = New-Object System.Drawing.Point(640, 483)
  $buttonOutput.Size = New-Object System.Drawing.Size(110, 30)
  $form.Controls.Add($buttonOutput)

  $labelName = New-Object System.Windows.Forms.Label
  $labelName.Text = '输出文件名（可选）'
  $labelName.Location = New-Object System.Drawing.Point(20, 530)
  $labelName.AutoSize = $true
  $form.Controls.Add($labelName)

  $textName = New-Object System.Windows.Forms.TextBox
  $textName.Location = New-Object System.Drawing.Point(20, 555)
  $textName.Size = New-Object System.Drawing.Size(600, 28)
  $form.Controls.Add($textName)

  $buttonBuild = New-Object System.Windows.Forms.Button
  $buttonBuild.Text = '开始打包'
  $buttonBuild.Location = New-Object System.Drawing.Point(640, 553)
  $buttonBuild.Size = New-Object System.Drawing.Size(110, 32)
  $form.Controls.Add($buttonBuild)

  $buttonCancel = New-Object System.Windows.Forms.Button
  $buttonCancel.Text = '取消任务'
  $buttonCancel.Location = New-Object System.Drawing.Point(640, 593)
  $buttonCancel.Size = New-Object System.Drawing.Size(110, 32)
  $buttonCancel.Enabled = $false
  $form.Controls.Add($buttonCancel)

  $buttonOpenOutput = New-Object System.Windows.Forms.Button
  $buttonOpenOutput.Text = '打开输出'
  $buttonOpenOutput.Location = New-Object System.Drawing.Point(640, 633)
  $buttonOpenOutput.Size = New-Object System.Drawing.Size(110, 32)
  $buttonOpenOutput.Enabled = $false
  $form.Controls.Add($buttonOpenOutput)

  $labelStage = New-Object System.Windows.Forms.Label
  $labelStage.Text = '当前状态：空闲'
  $labelStage.Location = New-Object System.Drawing.Point(20, 595)
  $labelStage.Size = New-Object System.Drawing.Size(600, 24)
  $form.Controls.Add($labelStage)

  $labelLog = New-Object System.Windows.Forms.Label
  $labelLog.Text = '日志'
  $labelLog.Location = New-Object System.Drawing.Point(20, 635)
  $labelLog.AutoSize = $true
  $form.Controls.Add($labelLog)

  $textLog = New-Object System.Windows.Forms.TextBox
  $textLog.Location = New-Object System.Drawing.Point(20, 660)
  $textLog.Size = New-Object System.Drawing.Size(780, 145)
  $textLog.Multiline = $true
  $textLog.ScrollBars = 'Vertical'
  $textLog.ReadOnly = $true
  $form.Controls.Add($textLog)

  $folderDialog = New-Object System.Windows.Forms.FolderBrowserDialog
  $openDialog = New-Object System.Windows.Forms.OpenFileDialog
  $openDialog.Filter = '启动文件|*.exe;*.com;*.bat;*.cmd;*.ps1;*.vbs;*.js|所有文件|*.*'

  $appendLog = {
    param($Message)
    $time = Get-Date -Format 'HH:mm:ss'
    $textLog.AppendText("[$time] $Message`r`n")
  }.GetNewClosure()

  $buildState = [pscustomobject]@{
    Process = $null
    OutputLogPath = $null
    ErrorLogPath = $null
    PlannedOutputExe = $null
    LastRenderedLog = ''
  }

  $timerBuild = New-Object System.Windows.Forms.Timer
  $timerBuild.Interval = 600

  $setIdleState = {
    $buttonBuild.Enabled = $true
    $buttonCancel.Enabled = $false
    $buttonProject.Enabled = $true
    $buttonEntry.Enabled = $true
    $buttonOutput.Enabled = $true
    $buttonRefreshEnv.Enabled = $true
    $buttonRefreshPrecheck.Enabled = $true
  }.GetNewClosure()

  $setBusyState = {
    $buttonBuild.Enabled = $false
    $buttonCancel.Enabled = $true
    $buttonProject.Enabled = $false
    $buttonEntry.Enabled = $false
    $buttonOutput.Enabled = $false
    $buttonRefreshEnv.Enabled = $false
    $buttonRefreshPrecheck.Enabled = $false
  }.GetNewClosure()

  $renderEnvironmentStatus = {
    $textEnv.Text = Format-StatusLines -Items (Get-EnvironmentStatus)
  }.GetNewClosure()

  $renderPrecheck = {
    $items = Get-PrecheckFindings -ProjectPath $textProject.Text -EntryPath $textEntry.Text -OutputPath $textOutput.Text
    $textPrecheck.Text = Format-PrecheckLines -Items $items
  }.GetNewClosure()

  $refreshDefaults = {
    if ($textProject.Text -and (Test-Path $textProject.Text)) {
      $textName.Text = Get-DefaultOutputName -ProjectPath $textProject.Text
    }
  }.GetNewClosure()

  $renderBuildLogs = {
    $combined = ''
    if ($buildState.OutputLogPath -and (Test-Path -LiteralPath $buildState.OutputLogPath)) {
      $combined += (Get-Content -LiteralPath $buildState.OutputLogPath -Raw)
    }
    if ($buildState.ErrorLogPath -and (Test-Path -LiteralPath $buildState.ErrorLogPath)) {
      $errText = Get-Content -LiteralPath $buildState.ErrorLogPath -Raw
      if ($errText) {
        if ($combined) { $combined += [Environment]::NewLine }
        $combined += $errText
      }
    }

    if ($combined -ne $buildState.LastRenderedLog) {
      $buildState.LastRenderedLog = $combined
      $textLog.Text = $combined
      $textLog.SelectionStart = $textLog.TextLength
      $textLog.ScrollToCaret()
    }
  }.GetNewClosure()

  $timerBuild.Add_Tick({
    & $renderBuildLogs

    if ($null -eq $buildState.Process) {
      return
    }

    if (-not $buildState.Process.HasExited) {
      return
    }

    $timerBuild.Stop()
    & $setIdleState
    & $renderEnvironmentStatus
    & $renderPrecheck

    try {
      $buildState.Process.Refresh()
    }
    catch {
    }

    $exitCode = $null
    try {
      $exitCode = [int]$buildState.Process.ExitCode
    }
    catch {
    }

    $builtOutput = $buildState.PlannedOutputExe
    $builtOutputExists = $builtOutput -and (Test-Path -LiteralPath $builtOutput)
    $logText = [string]$buildState.LastRenderedLog
    $hasSuccessMarker = ($logText -match '打包完成:') -and ($logText -match 'SHA256:')
    $hasFailureMarker = $logText -match '(?m)(未生成输出文件|安装 NSIS 失败|打包失败|Exception|错误:)'
    $buildState.Process = $null

    if ($builtOutputExists -and $hasSuccessMarker -and (-not $hasFailureMarker)) {
      $labelStage.Text = "当前状态：打包完成 -> $builtOutput"
      $buttonOpenOutput.Enabled = $true
      if ($null -eq $exitCode) {
        & $appendLog '后台进程未返回可读退出码，已按产物与日志判定为成功。'
      }
      [System.Windows.Forms.MessageBox]::Show("打包完成：`r`n$builtOutput", '完成')
    }
    elseif ($exitCode -eq 0) {
      $labelStage.Text = '当前状态：打包完成，但未找到预期产物'
      $buttonOpenOutput.Enabled = $false
      [System.Windows.Forms.MessageBox]::Show('打包流程结束，但未找到预期产物，请查看日志。', '完成但需检查')
    }
    else {
      $exitCodeText = if ($null -eq $exitCode) { '未返回' } else { [string]$exitCode }
      $labelStage.Text = "当前状态：打包失败（退出码 $exitCodeText）"
      $buttonOpenOutput.Enabled = $false
      [System.Windows.Forms.MessageBox]::Show("打包失败，退出码：$exitCodeText`r`n请查看日志。", '打包失败')
    }
  }.GetNewClosure())

  $buttonProject.Add_Click({
    if ($folderDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      $textProject.Text = $folderDialog.SelectedPath
      if (-not $textOutput.Text) {
        $textOutput.Text = Get-DefaultOutputDir -ProjectPath $folderDialog.SelectedPath
      }
      & $refreshDefaults
      & $renderPrecheck
    }
  }.GetNewClosure())

  $buttonEntry.Add_Click({
    if (-not $textProject.Text -or -not (Test-Path $textProject.Text)) {
      [System.Windows.Forms.MessageBox]::Show('请先选择项目目录。', '提示')
      return
    }

    $openDialog.InitialDirectory = $textProject.Text
    if ($openDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      if (-not (Test-PathWithinRoot -RootPath $textProject.Text -ChildPath $openDialog.FileName)) {
        [System.Windows.Forms.MessageBox]::Show('启动文件必须位于项目目录内部。', '提示')
        return
      }

      $textEntry.Text = $openDialog.FileName
      & $renderPrecheck
    }
  }.GetNewClosure())

  $buttonOutput.Add_Click({
    if ($folderDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      $textOutput.Text = $folderDialog.SelectedPath
      & $renderPrecheck
    }
  }.GetNewClosure())

  $buttonRefreshEnv.Add_Click({
    & $renderEnvironmentStatus
  }.GetNewClosure())

  $buttonRefreshPrecheck.Add_Click({
    & $renderPrecheck
  }.GetNewClosure())

  $buttonOpenOutput.Add_Click({
    if ($buildState.PlannedOutputExe -and (Test-Path -LiteralPath $buildState.PlannedOutputExe)) {
      Start-Process explorer.exe "/select,`"$($buildState.PlannedOutputExe)`""
    }
  }.GetNewClosure())

  $buttonCancel.Add_Click({
    if ($buildState.Process -and -not $buildState.Process.HasExited) {
      try {
        Stop-Process -Id $buildState.Process.Id -Force
        $labelStage.Text = '当前状态：已取消打包任务'
        & $appendLog '用户取消了当前打包任务。'
      }
      catch {
        & $appendLog "取消任务失败：$($_.Exception.Message)"
      }
    }
  }.GetNewClosure())

  $buttonBuild.Add_Click({
    try {
      $buttonOpenOutput.Enabled = $false
      $textLog.Clear()
      $buildState.LastRenderedLog = ''

      if (-not (Test-NSISInstalled)) {
        [System.Windows.Forms.MessageBox]::Show('未检测到 NSIS，工具将先自动安装。安装过程中可能出现系统权限确认，请允许完成。', '自动安装依赖')
      }

      $plan = Get-PlannedOutputInfo -ProjectPath $textProject.Text -OutputPath $textOutput.Text -OutputFileName $textName.Text
      if (-not $plan) {
        throw '请先填写有效的项目目录。'
      }

      $taskId = [guid]::NewGuid().ToString('N')
      $taskRoot = Join-Path $env:TEMP "NSIS_TransLauncher\gui-runs\$taskId"
      New-Item -ItemType Directory -Force -Path $taskRoot | Out-Null

      $buildState.OutputLogPath = Join-Path $taskRoot 'stdout.log'
      $buildState.ErrorLogPath = Join-Path $taskRoot 'stderr.log'
      $buildState.PlannedOutputExe = $plan.OutputExe

      $launcherScriptPath = Get-LauncherScriptPath

      $argumentList = New-Object 'System.Collections.Generic.List[string]'
      $argumentList.Add('-NoProfile')
      $argumentList.Add('-ExecutionPolicy')
      $argumentList.Add('Bypass')
      $argumentList.Add('-File')
      $argumentList.Add($launcherScriptPath)
      $argumentList.Add('-NoGui')
      $argumentList.Add('-ProjectDir')
      $argumentList.Add($textProject.Text)
      $argumentList.Add('-EntryFile')
      $argumentList.Add($textEntry.Text)

      if ($textOutput.Text) {
        $argumentList.Add('-OutputDir')
        $argumentList.Add($textOutput.Text)
      }

      if ($textName.Text) {
        $argumentList.Add('-OutputName')
        $argumentList.Add($textName.Text)
      }

      $safeArgumentList = @($argumentList | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      if ($safeArgumentList.Count -ne $argumentList.Count) {
        throw '后台任务参数生成失败：存在空参数。'
      }

      $buildState.Process = Start-Process `
        -FilePath 'powershell.exe' `
        -ArgumentList $safeArgumentList `
        -WindowStyle Hidden `
        -RedirectStandardOutput $buildState.OutputLogPath `
        -RedirectStandardError $buildState.ErrorLogPath `
        -PassThru

      $labelStage.Text = "当前状态：后台打包中 -> $($plan.OutputExe)"
      & $appendLog "已启动后台打包任务（PID=$($buildState.Process.Id)）"
      & $appendLog "后台脚本：$launcherScriptPath"
      & $appendLog "预期产物：$($plan.OutputExe)"
      & $setBusyState
      $timerBuild.Start()
    }
    catch {
      & $appendLog $_.Exception.Message
      $labelStage.Text = '当前状态：启动打包失败'
      [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '打包失败')
      & $setIdleState
    }
  }.GetNewClosure())

  if ($ProjectDir) {
    $textProject.Text = $ProjectDir
  }

  if ($EntryFile) {
    $textEntry.Text = $EntryFile
  }

  if ($OutputDir) {
    $textOutput.Text = $OutputDir
  }

  if ($OutputName) {
    $textName.Text = $OutputName
  }
  elseif ($ProjectDir -and (Test-Path $ProjectDir)) {
    $textName.Text = Get-DefaultOutputName -ProjectPath $ProjectDir
  }

  & $setIdleState
  & $renderEnvironmentStatus
  & $renderPrecheck

  return $form
}

if ($NoGui) {
  $null = Invoke-PackageBuild -ProjectPath $ProjectDir -EntryPath $EntryFile -OutputPath $OutputDir -OutputFileName $OutputName -Log { param($Message) Write-Host $Message }
  exit 0
}

[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
$mainForm = New-MainForm
[void]$mainForm.ShowDialog()
