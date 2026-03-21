[CmdletBinding()]
param(
  [string]$ProjectDir,
  [string]$EntryFile,
  [string]$OutputDir,
  [string]$OutputName,
  [string]$IconFile,
  [string]$ResultFile,
  [switch]$SkipDeepPrecheck,
  [switch]$NoGui
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$script:LauncherScript = if ($PSCommandPath) {
  $PSCommandPath
}
elseif ($MyInvocation.MyCommand.Path) {
  $MyInvocation.MyCommand.Path
}
else {
  $MyInvocation.MyCommand.Definition
}
$script:AppRoot = if ($PSScriptRoot) {
  $PSScriptRoot
}
elseif ($script:LauncherScript) {
  Split-Path -Parent $script:LauncherScript
}
else {
  Split-Path -Parent $MyInvocation.MyCommand.Definition
}
$script:NsisTemplate = Join-Path $script:AppRoot 'templates\portable-app.nsi'
$script:DefaultMakensis = 'C:\Program Files (x86)\NSIS\makensis.exe'

# 1. path/core

function Resolve-NormalPath {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PathValue
  )

  $resolved = Resolve-Path -LiteralPath $PathValue -ErrorAction Stop
  return $resolved.ProviderPath
}

function Resolve-ExistingLiteralPath {
  param(
    [Parameter(Mandatory = $true)]
    [string[]]$CandidatePaths
  )

  foreach ($candidate in $CandidatePaths) {
    if ([string]::IsNullOrWhiteSpace($candidate)) {
      continue
    }

    try {
      if (Test-Path -LiteralPath $candidate) {
        return (Resolve-Path -LiteralPath $candidate).ProviderPath
      }
    }
    catch {
    }
  }

  return $null
}

function Get-LauncherScriptPath {
  # GUI 后台任务必须拿到当前这份主脚本的真实路径。
  $launcherScriptPath = Resolve-ExistingLiteralPath -CandidatePaths @(
    $PSCommandPath
    $script:LauncherScript
    (Join-Path $script:AppRoot 'NSIS_TransLauncher.ps1')
  )

  if ($launcherScriptPath) {
    return $launcherScriptPath
  }

  throw '未能确定主脚本路径，无法启动后台打包任务。'
}

function Ensure-SystemDrawingLoaded {
  $loaded = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'System.Drawing' } | Select-Object -First 1
  if (-not $loaded) {
    Add-Type -AssemblyName System.Drawing
  }
}

function Ensure-WinFormsLoaded {
  $loaded = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'System.Windows.Forms' } | Select-Object -First 1
  if (-not $loaded) {
    Add-Type -AssemblyName System.Windows.Forms
  }
}

function Ensure-GuiDependenciesLoaded {
  # GUI 相关依赖只在真正进入图形模式时加载。
  Ensure-SystemDrawingLoaded
  Ensure-WinFormsLoaded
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

function Get-SupportedEntryExtensions {
  return @('.exe', '.com', '.bat', '.cmd', '.ps1')
}

function Get-SupportedEntryExtensionsText {
  return ((Get-SupportedEntryExtensions) -join '、')
}

function Get-SupportedEntryFileDialogFilter {
  $patterns = (Get-SupportedEntryExtensions | ForEach-Object { "*$_" }) -join ';'
  return "启动文件|$patterns|所有文件|*.*"
}

function Get-EntryExtension {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PathValue
  )

  return [System.IO.Path]::GetExtension($PathValue).ToLowerInvariant()
}

function Test-SupportedEntryExtension {
  param(
    [Parameter(Mandatory = $true)]
    [string]$EntryExtension
  )

  return $EntryExtension -in (Get-SupportedEntryExtensions)
}

function Get-UnsupportedEntryTypeMessage {
  param(
    [string]$EntryExtension
  )

  $displayExtension = if ([string]::IsNullOrWhiteSpace($EntryExtension)) {
    '(无扩展名)'
  }
  else {
    $EntryExtension
  }

  return "不支持的启动文件类型: $displayExtension。当前仅支持 $(Get-SupportedEntryExtensionsText)。"
}

function Assert-SupportedEntryExtension {
  param(
    [Parameter(Mandatory = $true)]
    [string]$PathValue
  )

  $entryExtension = Get-EntryExtension -PathValue $PathValue
  if (-not (Test-SupportedEntryExtension -EntryExtension $entryExtension)) {
    throw (Get-UnsupportedEntryTypeMessage -EntryExtension $entryExtension)
  }

  return $entryExtension
}

function Resolve-OutputFileName {
  param(
    [Parameter(Mandatory = $true)]
    [string]$OutputFileName,
    [switch]$ValidateInvalidChars
  )

  if ($ValidateInvalidChars) {
    $invalidNameChars = [System.IO.Path]::GetInvalidFileNameChars()
    foreach ($char in $invalidNameChars) {
      if ($OutputFileName.Contains($char)) {
        throw "输出文件名包含非法字符: $char"
      }
    }
  }

  if (-not $OutputFileName.ToLowerInvariant().EndsWith('.exe')) {
    $OutputFileName += '.exe'
  }

  return $OutputFileName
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

function Format-EnvironmentLines {
  param(
    [Parameter(Mandatory = $true)]
    [object[]]$Items
  )

  $healthyStates = @('正常', '可用', '已安装', '可写')
  $lines = New-Object System.Collections.Generic.List[string]

  foreach ($item in $Items) {
    $line = '[{0}] {1}' -f $item.Status, $item.Name
    if ($item.Status -notin $healthyStates -and -not [string]::IsNullOrWhiteSpace([string]$item.Detail)) {
      $line += " - $($item.Detail)"
    }
    $lines.Add($line)
  }

  return ($lines -join [Environment]::NewLine)
}

function Format-PrecheckLines {
  param(
    [Parameter(Mandatory = $true)]
    [psobject]$Result
  )

  $lines = New-Object System.Collections.Generic.List[string]
  $lines.Add(("[{0}] {1}" -f $Result.State, $Result.Message))

  $priorityMap = @{
    '错误' = 0
    '警告' = 1
    '提示' = 2
    '通过' = 3
  }

  $orderedFindings = @($Result.Findings | Sort-Object {
    if ($priorityMap.ContainsKey($_.Level)) { $priorityMap[$_.Level] } else { 9 }
  })

  $lastBucket = $null
  foreach ($item in $orderedFindings) {
    $currentBucket = if ($item.Level -eq '通过') { 'pass' } else { 'attention' }
    if ($lastBucket -and $currentBucket -ne $lastBucket) {
      $lines.Add('')
    }
    $lines.Add(('[{0}] {1}' -f $item.Level, $item.Message))
    $lastBucket = $currentBucket
  }

  return ($lines -join [Environment]::NewLine)
}

function Test-GuiRelevantLogLine {
  param(
    [string]$Line
  )

  if ([string]::IsNullOrWhiteSpace($Line)) {
    return $false
  }

  $patterns = @(
    '预检状态'
    '\[预检\]\[(错误|警告|提示)\]'
    '图标来源'
    '打包图标'
    '调用 NSIS 编译'
    '打包完成'
    'SHA256'
    '已启动后台打包任务'
    '后台结果提示'
    '结果文件标记为成功'
    '结果异常'
    '结果缺失'
    '取消'
    '失败'
    '错误'
    '未检测到 NSIS'
    '已找到 NSIS'
    '安装 NSIS'
    'NSIS 未生成输出文件'
  )

  foreach ($pattern in $patterns) {
    if ($Line -match $pattern) {
      return $true
    }
  }

  return $false
}

function Format-GuiLogText {
  param(
    [string]$RawText
  )

  if ([string]::IsNullOrWhiteSpace($RawText)) {
    return ''
  }

  $lines = New-Object System.Collections.Generic.List[string]
  foreach ($line in ($RawText -split "\r?\n")) {
    if (Test-GuiRelevantLogLine -Line $line) {
      $lines.Add($line)
    }
  }

  return (($lines.ToArray() | Select-Object -Unique) -join [Environment]::NewLine)
}

# 2. precheck

function New-PrecheckFinding {
  param(
    [Parameter(Mandatory = $true)]
    [string]$Level,
    [Parameter(Mandatory = $true)]
    [string]$Message,
    [switch]$BlocksBuild
  )

  return [pscustomobject]@{
    Level = $Level
    Message = $Message
    BlocksBuild = $BlocksBuild.IsPresent
  }
}

function New-PrecheckResult {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Light', 'Deep', 'Combined')]
    [string]$Scope,
    [object[]]$Findings
  )

  $Findings = @($Findings)
  $blockingCount = @($Findings | Where-Object { $_.BlocksBuild }).Count
  $riskCount = @($Findings | Where-Object { $_.Level -in @('警告', '提示') }).Count

  if ($blockingCount -gt 0) {
    $state = 'Invalid'
    $message = switch ($Scope) {
      'Light' { "轻校验未通过，存在 $blockingCount 项需要先修正的问题。" }
      'Deep' { "深校验未通过，存在 $blockingCount 项阻塞问题。" }
      default { "预检未通过，存在 $blockingCount 项需要先修正的问题。" }
    }
  }
  elseif ($riskCount -gt 0) {
    $state = 'Risk'
    $message = switch ($Scope) {
      'Light' { "轻校验通过，但有 $riskCount 项提示需要注意。" }
      'Deep' { "深校验完成，发现 $riskCount 项风险或提示。" }
      default { "预检完成，发现 $riskCount 项风险或提示。" }
    }
  }
  else {
    $state = 'Ready'
    $message = switch ($Scope) {
      'Light' { '轻校验通过，可以开始打包。' }
      'Deep' { '深校验通过，未发现明显风险。' }
      default { '预检通过，可以开始打包。' }
    }
  }

  return [pscustomobject]@{
    Scope = $Scope
    State = $state
    Message = $message
    Findings = @($Findings)
  }
}

function Merge-PrecheckResults {
  param(
    [Parameter(Mandatory = $true)]
    [object[]]$Results
  )

  $allFindings = New-Object System.Collections.Generic.List[object]
  foreach ($result in $Results) {
    foreach ($finding in $result.Findings) {
      $allFindings.Add($finding)
    }
  }

  return New-PrecheckResult -Scope 'Combined' -Findings ($allFindings.ToArray())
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

function Get-LightPrecheckResult {
  param(
    [string]$ProjectPath,
    [string]$EntryPath,
    [string]$OutputPath,
    [string]$IconPath
  )

  $findings = New-Object System.Collections.Generic.List[object]

  if (-not $ProjectPath) {
    $findings.Add((New-PrecheckFinding -Level '提示' -Message '请选择项目目录。' -BlocksBuild))
    return New-PrecheckResult -Scope 'Light' -Findings ($findings.ToArray())
  }

  if (-not (Test-Path -LiteralPath $ProjectPath)) {
    $findings.Add((New-PrecheckFinding -Level '错误' -Message '项目目录不存在。' -BlocksBuild))
    return New-PrecheckResult -Scope 'Light' -Findings ($findings.ToArray())
  }

  $projectPath = Resolve-NormalPath $ProjectPath
  $projectItem = Get-Item -LiteralPath $projectPath
  if (-not $projectItem.PSIsContainer) {
    $findings.Add((New-PrecheckFinding -Level '错误' -Message '项目目录不是文件夹。' -BlocksBuild))
    return New-PrecheckResult -Scope 'Light' -Findings ($findings.ToArray())
  }

  $findings.Add((New-PrecheckFinding -Level '通过' -Message '项目目录存在。'))

  if (-not $EntryPath) {
    $findings.Add((New-PrecheckFinding -Level '提示' -Message '请选择项目目录内部的启动文件。' -BlocksBuild))
  }
  elseif (-not (Test-Path -LiteralPath $EntryPath)) {
    $findings.Add((New-PrecheckFinding -Level '错误' -Message '启动文件不存在。' -BlocksBuild))
  }
  else {
    $entryPath = Resolve-NormalPath $EntryPath
    if (Test-PathWithinRoot -RootPath $projectPath -ChildPath $entryPath) {
      $findings.Add((New-PrecheckFinding -Level '通过' -Message '启动文件位于项目目录内部。'))
    }
    else {
      $findings.Add((New-PrecheckFinding -Level '错误' -Message '启动文件必须位于项目目录内部。' -BlocksBuild))
    }

    $entryExtension = Get-EntryExtension -PathValue $entryPath
    if (-not (Test-SupportedEntryExtension -EntryExtension $entryExtension)) {
      $findings.Add((New-PrecheckFinding -Level '错误' -Message (Get-UnsupportedEntryTypeMessage -EntryExtension $entryExtension) -BlocksBuild))
    }
  }

  if ($OutputPath) {
    $outputWritable = Test-DirectoryWritable $OutputPath
    if ($outputWritable) {
      $findings.Add((New-PrecheckFinding -Level '通过' -Message '输出目录可写。'))
    }
    else {
      $findings.Add((New-PrecheckFinding -Level '错误' -Message '输出目录不可写，或其父目录不可写。' -BlocksBuild))
    }
  }
  else {
    $defaultOutputDir = Get-DefaultOutputDir -ProjectPath $projectPath
    if (Test-DirectoryWritable $defaultOutputDir) {
      $findings.Add((New-PrecheckFinding -Level '通过' -Message "默认输出目录可写：$defaultOutputDir"))
    }
    else {
      $findings.Add((New-PrecheckFinding -Level '错误' -Message "默认输出目录不可写：$defaultOutputDir" -BlocksBuild))
    }
  }

  if ($IconPath) {
    if (-not (Test-Path -LiteralPath $IconPath)) {
      $findings.Add((New-PrecheckFinding -Level '错误' -Message '自定义图标文件不存在。' -BlocksBuild))
    }
    else {
      $resolvedIconPath = Resolve-NormalPath $IconPath
      $iconExtension = Get-EntryExtension -PathValue $resolvedIconPath
      if ($iconExtension -notin @('.ico', '.exe')) {
        $findings.Add((New-PrecheckFinding -Level '警告' -Message "自定义图标当前仅稳定支持 .ico 或 .exe，当前类型为 $iconExtension。"))
      }
      else {
        $findings.Add((New-PrecheckFinding -Level '通过' -Message "自定义图标可用：$resolvedIconPath"))
      }
    }
  }
  elseif ($EntryPath -and (Test-Path -LiteralPath $EntryPath)) {
    $entryExtension = Get-EntryExtension -PathValue (Resolve-NormalPath $EntryPath)
    if ($entryExtension -ne '.exe') {
      $findings.Add((New-PrecheckFinding -Level '提示' -Message '未设置自定义图标，且当前启动文件不是 .exe，最终将使用 NSIS 默认图标。'))
    }
    else {
      $findings.Add((New-PrecheckFinding -Level '通过' -Message '未设置自定义图标，将默认使用启动文件图标。'))
    }
  }

  return New-PrecheckResult -Scope 'Light' -Findings ($findings.ToArray())
}

function Get-DeepPrecheckResult {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath
  )

  $findings = New-Object System.Collections.Generic.List[object]
  $projectPath = Resolve-NormalPath $ProjectPath

  $exeCount = (Get-ChildItem -LiteralPath $projectPath -Filter '*.exe' -File -ErrorAction SilentlyContinue | Measure-Object).Count
  if ($exeCount -gt 1) {
    $findings.Add((New-PrecheckFinding -Level '提示' -Message "项目根目录下检测到 $exeCount 个 .exe 文件，请确认启动文件选择正确。"))
  }

  $driverCount = (Get-ChildItem -LiteralPath $projectPath -Recurse -Filter '*.sys' -File -ErrorAction SilentlyContinue | Measure-Object).Count
  if ($driverCount -gt 0) {
    $findings.Add((New-PrecheckFinding -Level '警告' -Message '检测到 .sys 驱动文件，这类程序通常不适合 NSIS 解包式主线。'))
  }

  $updaterFiles = Get-ChildItem -LiteralPath $projectPath -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '(?i)(update|updater|auto.?update|unins)' } |
    Select-Object -First 5
  if ($updaterFiles) {
    $findings.Add((New-PrecheckFinding -Level '警告' -Message '检测到疑似更新器/卸载器文件，打包后可能与自更新逻辑冲突。'))
  }

  $projectSize = (Get-ChildItem -LiteralPath $projectPath -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
  if ($projectSize -gt 500MB) {
    $findings.Add((New-PrecheckFinding -Level '提示' -Message ('项目体积约 {0:N1} MB，首次启动时解压会比较慢。' -f ($projectSize / 1MB))))
  }

  return New-PrecheckResult -Scope 'Deep' -Findings ($findings.ToArray())
}

function Get-PrecheckResult {
  param(
    [string]$ProjectPath,
    [string]$EntryPath,
    [string]$OutputPath,
    [string]$IconPath,
    [switch]$IncludeDeep
  )

  $lightResult = Get-LightPrecheckResult -ProjectPath $ProjectPath -EntryPath $EntryPath -OutputPath $OutputPath -IconPath $IconPath
  if ((-not $IncludeDeep) -or $lightResult.State -eq 'Invalid') {
    return $lightResult
  }

  $deepResult = Get-DeepPrecheckResult -ProjectPath $ProjectPath
  return Merge-PrecheckResults -Results @($lightResult, $deepResult)
}

# 3. build

function New-BuildResultObject {
  param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('success', 'failed', 'cancelled', 'missing_result')]
    [string]$Status,
    [string]$OutputExe,
    [string]$Sha256,
    [string]$ErrorMessage,
    [string[]]$Warnings
  )

  return [pscustomobject]@{
    status = $Status
    success = ($Status -eq 'success')
    outputExe = if ($OutputExe) { $OutputExe } else { '' }
    sha256 = if ($Sha256) { $Sha256 } else { '' }
    errorMessage = if ($ErrorMessage) { $ErrorMessage } else { '' }
    warnings = @($Warnings | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  }
}

function Write-BuildResultFile {
  param(
    [string]$ResultFilePath,
    [Parameter(Mandatory = $true)]
    [ValidateSet('success', 'failed', 'cancelled', 'missing_result')]
    [string]$Status,
    [string]$OutputExe,
    [string]$Sha256,
    [string]$ErrorMessage,
    [string[]]$Warnings
  )

  if ([string]::IsNullOrWhiteSpace($ResultFilePath)) {
    return
  }

  $resultDir = Split-Path -Parent $ResultFilePath
  if ($resultDir) {
    New-Item -ItemType Directory -Force -Path $resultDir | Out-Null
  }

  $resultObject = New-BuildResultObject -Status $Status -OutputExe $OutputExe -Sha256 $Sha256 -ErrorMessage $ErrorMessage -Warnings $Warnings
  $resultObject | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $ResultFilePath -Encoding UTF8
}

function Read-BuildResultFile {
  param(
    [string]$ResultFilePath
  )

  if ([string]::IsNullOrWhiteSpace($ResultFilePath)) {
    return New-BuildResultObject -Status 'missing_result' -OutputExe '' -Sha256 '' -ErrorMessage '未提供结果文件路径。' -Warnings @()
  }

  if (-not (Test-Path -LiteralPath $ResultFilePath)) {
    return New-BuildResultObject -Status 'missing_result' -OutputExe '' -Sha256 '' -ErrorMessage '后台任务退出后未生成结果文件。' -Warnings @()
  }

  try {
    $rawResult = Get-Content -LiteralPath $ResultFilePath -Raw | ConvertFrom-Json
  }
  catch {
    return New-BuildResultObject -Status 'missing_result' -OutputExe '' -Sha256 '' -ErrorMessage '结果文件存在，但无法解析。' -Warnings @()
  }

  if (-not ($rawResult.PSObject.Properties.Name -contains 'status')) {
    return New-BuildResultObject -Status 'missing_result' -OutputExe '' -Sha256 '' -ErrorMessage '结果文件缺少 status 字段。' -Warnings @()
  }

  $status = ([string]$rawResult.status).Trim().ToLowerInvariant()
  if ($status -notin @('success', 'failed', 'cancelled', 'missing_result')) {
    return New-BuildResultObject -Status 'missing_result' -OutputExe '' -Sha256 '' -ErrorMessage '结果文件包含无效的 status 字段。' -Warnings @()
  }

  $outputExe = if ($rawResult.PSObject.Properties.Name -contains 'outputExe') { [string]$rawResult.outputExe } else { '' }
  $sha256 = if ($rawResult.PSObject.Properties.Name -contains 'sha256') { [string]$rawResult.sha256 } else { '' }
  $errorMessage = if ($rawResult.PSObject.Properties.Name -contains 'errorMessage') { [string]$rawResult.errorMessage } else { '' }
  $warnings = if ($rawResult.PSObject.Properties.Name -contains 'warnings') { @($rawResult.warnings) } else { @() }

  return New-BuildResultObject -Status $status -OutputExe $outputExe -Sha256 $sha256 -ErrorMessage $errorMessage -Warnings $warnings
}

function Stop-ProcessTreeBestEffort {
  param(
    [Parameter(Mandatory = $true)]
    [int]$ProcessId,
    [scriptblock]$Log = { param($Message) }
  )

  $processIds = New-Object System.Collections.Generic.List[int]
  $queue = New-Object 'System.Collections.Generic.Queue[int]'
  $queue.Enqueue($ProcessId)

  while ($queue.Count -gt 0) {
    $currentId = $queue.Dequeue()
    if (-not $processIds.Contains($currentId)) {
      $processIds.Add($currentId)
    }

    try {
      $children = Get-CimInstance Win32_Process -Filter ("ParentProcessId = {0}" -f $currentId) -ErrorAction Stop
      foreach ($child in $children) {
        $childId = [int]$child.ProcessId
        if (-not $processIds.Contains($childId)) {
          $queue.Enqueue($childId)
        }
      }
    }
    catch {
    }
  }

  $stoppedIds = New-Object System.Collections.Generic.List[int]
  foreach ($id in ($processIds.ToArray() | Sort-Object -Descending -Unique)) {
    try {
      Stop-Process -Id $id -Force -ErrorAction Stop
      $stoppedIds.Add($id)
    }
    catch {
    }
  }

  if ($stoppedIds.Count -gt 0) {
    & $Log ("已请求停止后台进程: {0}" -f (($stoppedIds.ToArray() | Sort-Object) -join ', '))
  }

  return $stoppedIds.ToArray()
}

function Export-BuildIconFile {
  param(
    [Parameter(Mandatory = $true)]
    [string]$SourcePath,
    [Parameter(Mandatory = $true)]
    [string]$DestinationPath
  )

  $resolvedSourcePath = Resolve-NormalPath $SourcePath
  $iconExtension = [System.IO.Path]::GetExtension($resolvedSourcePath).ToLowerInvariant()
  $destinationDir = Split-Path -Parent $DestinationPath
  if ($destinationDir) {
    New-Item -ItemType Directory -Force -Path $destinationDir | Out-Null
  }

  if ($iconExtension -eq '.ico') {
    Copy-Item -LiteralPath $resolvedSourcePath -Destination $DestinationPath -Force
    return $DestinationPath
  }

  Ensure-SystemDrawingLoaded
  $icon = [System.Drawing.Icon]::ExtractAssociatedIcon($resolvedSourcePath)
  if (-not $icon) {
    throw "无法从文件提取图标: $resolvedSourcePath"
  }

  try {
    $stream = [System.IO.File]::Open($DestinationPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
    try {
      $icon.Save($stream)
    }
    finally {
      $stream.Dispose()
    }
  }
  finally {
    $icon.Dispose()
  }

  return $DestinationPath
}

function Resolve-BuildIconSource {
  param(
    [string]$CustomIconPath,
    [Parameter(Mandatory = $true)]
    [string]$EntryPath,
    [Parameter(Mandatory = $true)]
    [string]$StageRoot,
    [scriptblock]$Log = { param($Message) }
  )

  $iconOutputPath = Join-Path $StageRoot 'build-icon.ico'

  if ($CustomIconPath) {
    $resolvedCustomIconPath = Resolve-NormalPath $CustomIconPath
    & $Log "图标来源: 自定义 -> $resolvedCustomIconPath"
    return Export-BuildIconFile -SourcePath $resolvedCustomIconPath -DestinationPath $iconOutputPath
  }

  $resolvedEntryPath = Resolve-NormalPath $EntryPath
  $entryExtension = [System.IO.Path]::GetExtension($resolvedEntryPath).ToLowerInvariant()
  if ($entryExtension -ne '.exe') {
    & $Log "图标来源: 未设置自定义图标，且启动文件类型为 $entryExtension，使用 NSIS 默认图标。"
    return $null
  }

  try {
    & $Log "图标来源: 启动文件 -> $resolvedEntryPath"
    return Export-BuildIconFile -SourcePath $resolvedEntryPath -DestinationPath $iconOutputPath
  }
  catch {
    & $Log "无法从启动文件提取图标，将使用 NSIS 默认图标：$($_.Exception.Message)"
    return $null
  }
}

function Join-NsisRuntimePath {
  param(
    [Parameter(Mandatory = $true)]
    [string]$BasePath,
    [Parameter(Mandatory = $true)]
    [AllowEmptyString()]
    [string]$ChildPath
  )

  $normalizedChildPath = if ($ChildPath) {
    $ChildPath.Replace('/', '\').TrimStart('\')
  }
  else {
    ''
  }

  if ([string]::IsNullOrWhiteSpace($normalizedChildPath)) {
    return $BasePath
  }

  return "$BasePath\$normalizedChildPath"
}

function New-LaunchPlan {
  param(
    [Parameter(Mandatory = $true)]
    [string]$EntryRelativePath
  )

  $normalizedEntryRelativePath = $EntryRelativePath.Replace('/', '\')
  $entryDirectory = Split-Path -Parent $normalizedEntryRelativePath
  $entryExtension = Assert-SupportedEntryExtension -PathValue $normalizedEntryRelativePath
  $nsisEntryPath = Join-NsisRuntimePath -BasePath '$PLUGINSDIR\app' -ChildPath $normalizedEntryRelativePath
  $nsisWorkingDirectory = Join-NsisRuntimePath -BasePath '$PLUGINSDIR\app' -ChildPath $entryDirectory

  $nsisExecCommand = $null
  switch ($entryExtension) {
    '.exe' { $nsisExecCommand = '"' + $nsisEntryPath + '"' }
    '.com' { $nsisExecCommand = '"' + $nsisEntryPath + '"' }
    '.bat' { $nsisExecCommand = '"' + '$SYSDIR\cmd.exe' + '" /d /c ""' + $nsisEntryPath + '"""' }
    '.cmd' { $nsisExecCommand = '"' + '$SYSDIR\cmd.exe' + '" /d /c ""' + $nsisEntryPath + '"""' }
    '.ps1' { $nsisExecCommand = '"' + '$SYSDIR\WindowsPowerShell\v1.0\powershell.exe' + '" -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $nsisEntryPath + '"' }
  }

  if (-not $nsisExecCommand) {
    throw (Get-UnsupportedEntryTypeMessage -EntryExtension $entryExtension)
  }

  return [pscustomobject]@{
    EntryRelativePath = $normalizedEntryRelativePath
    NsisWorkingDirectory = $nsisWorkingDirectory
    NsisExecCommand = $nsisExecCommand
  }
}

function Invoke-PackageBuild {
  param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,
    [Parameter(Mandatory = $true)]
    [string]$EntryPath,
    [string]$OutputPath,
    [string]$OutputFileName,
    [string]$IconPath,
    [string]$ResultFilePath,
    [switch]$SkipDeepPrecheck,
    [scriptblock]$Log = { param($Message) }
  )

  if (-not $ProjectPath) {
    throw '请先选择项目目录。'
  }

  if (-not $EntryPath) {
    throw '请先选择启动文件。'
  }

  $warningMessages = @()
  $outputExe = $null

  $projectPath = Resolve-NormalPath $ProjectPath
  $entryPath = Resolve-NormalPath $EntryPath

  if (-not (Test-PathWithinRoot -RootPath $projectPath -ChildPath $entryPath)) {
    throw '启动文件必须位于项目目录内部。'
  }

  $precheckResult = Get-PrecheckResult -ProjectPath $projectPath -EntryPath $entryPath -OutputPath $OutputPath -IconPath $IconPath -IncludeDeep:(-not $SkipDeepPrecheck)
  & $Log "预检状态: $($precheckResult.State) - $($precheckResult.Message)"
  foreach ($finding in $precheckResult.Findings) {
    & $Log "[预检][$($finding.Level)] $($finding.Message)"
  }
  $warningMessages = @($precheckResult.Findings | Where-Object { $_.Level -in @('警告', '提示') } | ForEach-Object { $_.Message })
  if ($precheckResult.State -eq 'Invalid') {
    throw "预检未通过：$($precheckResult.Message)"
  }

  if (-not $OutputPath) {
    $OutputPath = Get-DefaultOutputDir -ProjectPath $projectPath
  }

  if (-not $OutputFileName) {
    $OutputFileName = Get-DefaultOutputName -ProjectPath $projectPath
  }

  $OutputFileName = Resolve-OutputFileName -OutputFileName $OutputFileName -ValidateInvalidChars

  $outputPath = [System.IO.Path]::GetFullPath($OutputPath)
  $outputExe = Join-Path $outputPath $OutputFileName
  $makensis = Ensure-NSISAvailable -Log $Log
  $entryRelativePath = Get-RelativeWindowsPath -BasePath $projectPath -TargetPath $entryPath
  $launchPlan = New-LaunchPlan -EntryRelativePath $entryRelativePath
  $buildId = [Guid]::NewGuid().ToString('N')
  $stageRoot = Join-Path $env:TEMP "NSIS_TransLauncher\$buildId"
  $nsisIconPath = $null
  $launchCommandDefinePath = Join-Path $stageRoot 'launch-command.nsh'

  & $Log "项目目录: $projectPath"
  & $Log "启动文件: $($launchPlan.EntryRelativePath)"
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

  New-Item -ItemType Directory -Force -Path $stageRoot | Out-Null
  New-Item -ItemType Directory -Force -Path $outputPath | Out-Null

  try {
    $nsisIconPath = Resolve-BuildIconSource -CustomIconPath $IconPath -EntryPath $entryPath -StageRoot $stageRoot -Log $Log

    if (Test-Path $outputExe) {
      & $Log '发现同名输出文件，先删除旧文件...'
      Remove-Item -Force $outputExe
    }

    & $Log '调用 NSIS 编译...'
    $escapedLaunchCommand = $launchPlan.NsisExecCommand.Replace('"', '$\"')
    Set-Content -LiteralPath $launchCommandDefinePath -Encoding UTF8 -Value ('!define LAUNCH_EXEC_COMMAND "{0}"' -f $escapedLaunchCommand)

    $makensisArgs = New-Object 'System.Collections.Generic.List[string]'
    $makensisArgs.Add('/INPUTCHARSET')
    $makensisArgs.Add('UTF8')
    $makensisArgs.Add("/DPROJECT_DIR=$projectPath")
    $makensisArgs.Add("/DOUTPUT_EXE=$outputExe")
    $makensisArgs.Add("/DLAUNCH_WORKDIR=$($launchPlan.NsisWorkingDirectory)")
    $makensisArgs.Add("/DLAUNCH_COMMAND_FILE=$launchCommandDefinePath")
    if ($nsisIconPath) {
      $makensisArgs.Add("/DAPP_ICON=$nsisIconPath")
      & $Log "打包图标: $nsisIconPath"
    }
    else {
      & $Log '打包图标: 使用 NSIS 默认图标'
    }
    $makensisArgs.Add($script:NsisTemplate)
    & $makensis @($makensisArgs) | Out-Host

    if (-not (Test-Path $outputExe)) {
      throw "NSIS 未生成输出文件: $outputExe"
    }

    $hash = (Get-FileHash -Algorithm SHA256 $outputExe).Hash
    & $Log "打包完成: $outputExe"
    & $Log "SHA256: $hash"
    Write-BuildResultFile -ResultFilePath $ResultFilePath -Status 'success' -OutputExe $outputExe -Sha256 $hash -ErrorMessage '' -Warnings $warningMessages
    return [pscustomobject]@{
      OutputExe = $outputExe
      Sha256 = $hash
      Warnings = $warningMessages
    }
  }
  catch {
    Write-BuildResultFile -ResultFilePath $ResultFilePath -Status 'failed' -OutputExe $outputExe -Sha256 '' -ErrorMessage $_.Exception.Message -Warnings $warningMessages
    throw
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

  $resolvedOutputName = Resolve-OutputFileName -OutputFileName $resolvedOutputName

  return [pscustomobject]@{
    OutputDir = $resolvedOutputPath
    OutputName = $resolvedOutputName
    OutputExe = Join-Path $resolvedOutputPath $resolvedOutputName
  }
}

# 4. gui

function New-MainForm {
  Ensure-GuiDependenciesLoaded

  $form = New-Object System.Windows.Forms.Form
  $form.Text = 'NSIS_TransLauncher'
  $form.StartPosition = 'CenterScreen'
  $form.Size = New-Object System.Drawing.Size(760, 560)
  $form.MinimumSize = New-Object System.Drawing.Size(700, 520)

  $font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
  $form.Font = $font
  $form.Padding = New-Object System.Windows.Forms.Padding(0)

  $rootLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $rootLayout.Dock = 'Fill'
  $rootLayout.Padding = New-Object System.Windows.Forms.Padding(14)
  $rootLayout.ColumnCount = 1
  $rootLayout.RowCount = 10
  $rootLayout.AutoScroll = $true
  [void]$rootLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  for ($i = 0; $i -lt $rootLayout.RowCount; $i++) {
    [void]$rootLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
  }
  [void]$form.Controls.Add($rootLayout)

  $labelHeader = New-Object System.Windows.Forms.Label
  $labelHeader.AutoSize = $true
  $labelHeader.Dock = 'Fill'
  $labelHeader.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
  $labelHeader.Text = '按顺序完成项目目录、启动文件和输出设置，然后直接开始打包。'
  [void]$rootLayout.Controls.Add($labelHeader, 0, 0)

  $panelSummary = New-Object System.Windows.Forms.Panel
  $panelSummary.Dock = 'Top'
  $panelSummary.Height = 86
  $panelSummary.Padding = New-Object System.Windows.Forms.Padding(10)
  $panelSummary.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
  $panelSummary.BorderStyle = 'FixedSingle'
  [void]$rootLayout.Controls.Add($panelSummary, 0, 1)

  $summaryLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $summaryLayout.Dock = 'Fill'
  $summaryLayout.ColumnCount = 1
  $summaryLayout.RowCount = 2
  [void]$summaryLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$summaryLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
  [void]$summaryLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
  [void]$panelSummary.Controls.Add($summaryLayout)

  $labelSummary = New-Object System.Windows.Forms.Label
  $labelSummary.AutoSize = $true
  $labelSummary.Dock = 'Fill'
  $labelSummary.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10, [System.Drawing.FontStyle]::Bold)
  [void]$summaryLayout.Controls.Add($labelSummary, 0, 0)

  $labelStage = New-Object System.Windows.Forms.Label
  $labelStage.AutoSize = $true
  $labelStage.Dock = 'Fill'
  $labelStage.Margin = New-Object System.Windows.Forms.Padding(0, 6, 0, 0)
  $labelStage.Text = '当前任务：空闲'
  [void]$summaryLayout.Controls.Add($labelStage, 0, 1)

  $flowLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $flowLayout.Dock = 'Top'
  $flowLayout.AutoSize = $true
  $flowLayout.ColumnCount = 3
  $flowLayout.RowCount = 4
  $flowLayout.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
  [void]$flowLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 110)))
  [void]$flowLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$flowLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 92)))
  for ($i = 0; $i -lt $flowLayout.RowCount; $i++) {
    [void]$flowLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
  }
  [void]$rootLayout.Controls.Add($flowLayout, 0, 2)

  $labelProject = New-Object System.Windows.Forms.Label
  $labelProject.Text = '项目目录'
  $labelProject.Anchor = 'Left'
  $labelProject.AutoSize = $true
  [void]$flowLayout.Controls.Add($labelProject, 0, 0)

  $textProject = New-Object System.Windows.Forms.TextBox
  $textProject.Dock = 'Fill'
  [void]$flowLayout.Controls.Add($textProject, 1, 0)

  $buttonProject = New-Object System.Windows.Forms.Button
  $buttonProject.Text = '浏览...'
  $buttonProject.Width = 84
  $buttonProject.Anchor = 'Right'
  [void]$flowLayout.Controls.Add($buttonProject, 2, 0)

  $labelEntry = New-Object System.Windows.Forms.Label
  $labelEntry.Text = '启动文件'
  $labelEntry.Anchor = 'Left'
  $labelEntry.AutoSize = $true
  [void]$flowLayout.Controls.Add($labelEntry, 0, 1)

  $textEntry = New-Object System.Windows.Forms.TextBox
  $textEntry.Dock = 'Fill'
  [void]$flowLayout.Controls.Add($textEntry, 1, 1)

  $buttonEntry = New-Object System.Windows.Forms.Button
  $buttonEntry.Text = '浏览...'
  $buttonEntry.Width = 84
  $buttonEntry.Anchor = 'Right'
  [void]$flowLayout.Controls.Add($buttonEntry, 2, 1)

  $labelOutput = New-Object System.Windows.Forms.Label
  $labelOutput.Text = '输出目录'
  $labelOutput.Anchor = 'Left'
  $labelOutput.AutoSize = $true
  [void]$flowLayout.Controls.Add($labelOutput, 0, 2)

  $textOutput = New-Object System.Windows.Forms.TextBox
  $textOutput.Dock = 'Fill'
  [void]$flowLayout.Controls.Add($textOutput, 1, 2)

  $buttonOutput = New-Object System.Windows.Forms.Button
  $buttonOutput.Text = '浏览...'
  $buttonOutput.Width = 84
  $buttonOutput.Anchor = 'Right'
  [void]$flowLayout.Controls.Add($buttonOutput, 2, 2)

  $labelName = New-Object System.Windows.Forms.Label
  $labelName.Text = '输出文件名'
  $labelName.Anchor = 'Left'
  $labelName.AutoSize = $true
  [void]$flowLayout.Controls.Add($labelName, 0, 3)

  $textName = New-Object System.Windows.Forms.TextBox
  $textName.Dock = 'Fill'
  [void]$flowLayout.Controls.Add($textName, 1, 3)

  $panelNameSpacer = New-Object System.Windows.Forms.Panel
  $panelNameSpacer.Dock = 'Fill'
  [void]$flowLayout.Controls.Add($panelNameSpacer, 2, 3)

  $buttonToggleIcon = New-Object System.Windows.Forms.Button
  $buttonToggleIcon.AutoSize = $true
  $buttonToggleIcon.Anchor = 'Left'
  $buttonToggleIcon.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
  [void]$rootLayout.Controls.Add($buttonToggleIcon, 0, 3)

  $iconLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $iconLayout.Dock = 'Top'
  $iconLayout.AutoSize = $true
  $iconLayout.ColumnCount = 3
  $iconLayout.RowCount = 1
  $iconLayout.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
  [void]$iconLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 110)))
  [void]$iconLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$iconLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Absolute, 92)))
  [void]$rootLayout.Controls.Add($iconLayout, 0, 4)

  $labelIcon = New-Object System.Windows.Forms.Label
  $labelIcon.Text = '应用图标'
  $labelIcon.Anchor = 'Left'
  $labelIcon.AutoSize = $true
  [void]$iconLayout.Controls.Add($labelIcon, 0, 0)

  $textIcon = New-Object System.Windows.Forms.TextBox
  $textIcon.Dock = 'Fill'
  [void]$iconLayout.Controls.Add($textIcon, 1, 0)

  $buttonIcon = New-Object System.Windows.Forms.Button
  $buttonIcon.Text = '浏览...'
  $buttonIcon.Width = 84
  $buttonIcon.Anchor = 'Right'
  [void]$iconLayout.Controls.Add($buttonIcon, 2, 0)

  $actionsPanel = New-Object System.Windows.Forms.FlowLayoutPanel
  $actionsPanel.Dock = 'Top'
  $actionsPanel.AutoSize = $true
  $actionsPanel.WrapContents = $false
  $actionsPanel.FlowDirection = 'LeftToRight'
  $actionsPanel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 10)
  [void]$rootLayout.Controls.Add($actionsPanel, 0, 5)

  $buttonBuild = New-Object System.Windows.Forms.Button
  $buttonBuild.Text = '开始打包'
  $buttonBuild.AutoSize = $true
  $buttonBuild.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 4)
  [void]$actionsPanel.Controls.Add($buttonBuild)

  $buttonCancel = New-Object System.Windows.Forms.Button
  $buttonCancel.Text = '取消任务'
  $buttonCancel.AutoSize = $true
  $buttonCancel.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 4)
  $buttonCancel.Enabled = $false
  [void]$actionsPanel.Controls.Add($buttonCancel)

  $buttonOpenOutput = New-Object System.Windows.Forms.Button
  $buttonOpenOutput.Text = '打开输出'
  $buttonOpenOutput.AutoSize = $true
  $buttonOpenOutput.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 4)
  $buttonOpenOutput.Enabled = $false
  [void]$actionsPanel.Controls.Add($buttonOpenOutput)

  $detailsTogglePanel = New-Object System.Windows.Forms.FlowLayoutPanel
  $detailsTogglePanel.Dock = 'Top'
  $detailsTogglePanel.AutoSize = $true
  $detailsTogglePanel.WrapContents = $false
  $detailsTogglePanel.FlowDirection = 'LeftToRight'
  $detailsTogglePanel.Margin = New-Object System.Windows.Forms.Padding(0, 0, 0, 8)
  [void]$rootLayout.Controls.Add($detailsTogglePanel, 0, 6)

  $buttonToggleEnv = New-Object System.Windows.Forms.Button
  $buttonToggleEnv.AutoSize = $true
  [void]$detailsTogglePanel.Controls.Add($buttonToggleEnv)

  $buttonTogglePrecheck = New-Object System.Windows.Forms.Button
  $buttonTogglePrecheck.AutoSize = $true
  [void]$detailsTogglePanel.Controls.Add($buttonTogglePrecheck)

  $buttonToggleLog = New-Object System.Windows.Forms.Button
  $buttonToggleLog.AutoSize = $true
  [void]$detailsTogglePanel.Controls.Add($buttonToggleLog)

  $groupEnv = New-Object System.Windows.Forms.GroupBox
  $groupEnv.Text = '环境详情'
  $groupEnv.Dock = 'Fill'
  $groupEnv.Visible = $false
  [void]$rootLayout.Controls.Add($groupEnv, 0, 7)

  $envLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $envLayout.Dock = 'Fill'
  $envLayout.ColumnCount = 1
  $envLayout.RowCount = 2
  [void]$envLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$envLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
  [void]$envLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$groupEnv.Controls.Add($envLayout)

  $envHeaderPanel = New-Object System.Windows.Forms.FlowLayoutPanel
  $envHeaderPanel.Dock = 'Top'
  $envHeaderPanel.AutoSize = $true
  $envHeaderPanel.WrapContents = $false
  $envHeaderPanel.FlowDirection = 'LeftToRight'
  [void]$envLayout.Controls.Add($envHeaderPanel, 0, 0)

  $labelEnvHint = New-Object System.Windows.Forms.Label
  $labelEnvHint.AutoSize = $true
  $labelEnvHint.Margin = New-Object System.Windows.Forms.Padding(0, 8, 0, 0)
  $labelEnvHint.Text = '环境会在界面初始化、开始打包前和任务结束后自动复检。'
  [void]$envHeaderPanel.Controls.Add($labelEnvHint)

  $textEnv = New-Object System.Windows.Forms.TextBox
  $textEnv.Dock = 'Fill'
  $textEnv.Multiline = $true
  $textEnv.ReadOnly = $true
  $textEnv.ScrollBars = 'Vertical'
  [void]$envLayout.Controls.Add($textEnv, 0, 1)

  $groupPrecheck = New-Object System.Windows.Forms.GroupBox
  $groupPrecheck.Text = '预检详情'
  $groupPrecheck.Dock = 'Fill'
  $groupPrecheck.Visible = $false
  [void]$rootLayout.Controls.Add($groupPrecheck, 0, 8)

  $precheckLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $precheckLayout.Dock = 'Fill'
  $precheckLayout.ColumnCount = 1
  $precheckLayout.RowCount = 2
  [void]$precheckLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$precheckLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::AutoSize)))
  [void]$precheckLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$groupPrecheck.Controls.Add($precheckLayout)

  $labelPrecheckHint = New-Object System.Windows.Forms.Label
  $labelPrecheckHint.AutoSize = $true
  $labelPrecheckHint.Margin = New-Object System.Windows.Forms.Padding(3, 0, 3, 6)
  $labelPrecheckHint.Text = '输入变化时自动执行轻校验；启动后台打包后会执行一次完整深校验。'
  [void]$precheckLayout.Controls.Add($labelPrecheckHint, 0, 0)

  $textPrecheck = New-Object System.Windows.Forms.TextBox
  $textPrecheck.Dock = 'Fill'
  $textPrecheck.Multiline = $true
  $textPrecheck.ReadOnly = $true
  $textPrecheck.ScrollBars = 'Vertical'
  [void]$precheckLayout.Controls.Add($textPrecheck, 0, 1)

  $groupLog = New-Object System.Windows.Forms.GroupBox
  $groupLog.Text = '详细日志'
  $groupLog.Dock = 'Fill'
  $groupLog.Visible = $false
  [void]$rootLayout.Controls.Add($groupLog, 0, 9)

  $logLayout = New-Object System.Windows.Forms.TableLayoutPanel
  $logLayout.Dock = 'Fill'
  $logLayout.ColumnCount = 1
  $logLayout.RowCount = 1
  [void]$logLayout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$logLayout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle([System.Windows.Forms.SizeType]::Percent, 100)))
  [void]$groupLog.Controls.Add($logLayout)

  $textLog = New-Object System.Windows.Forms.TextBox
  $textLog.Dock = 'Fill'
  $textLog.Multiline = $true
  $textLog.ScrollBars = 'Vertical'
  $textLog.ReadOnly = $true
  [void]$logLayout.Controls.Add($textLog, 0, 0)

  $folderDialog = New-Object System.Windows.Forms.FolderBrowserDialog
  $openDialog = New-Object System.Windows.Forms.OpenFileDialog
  $openDialog.Filter = Get-SupportedEntryFileDialogFilter
  $iconDialog = New-Object System.Windows.Forms.OpenFileDialog
  $iconDialog.Filter = '图标文件|*.ico;*.exe|所有文件|*.*'

  $appendLog = {
    param($Message)
    $time = Get-Date -Format 'HH:mm:ss'
    $textLog.AppendText("[$time] $Message`r`n")
  }.GetNewClosure()

  $buildState = [pscustomobject]@{
    Process = $null
    OutputLogPath = $null
    ErrorLogPath = $null
    ResultFilePath = $null
    PlannedOutputExe = $null
    LastRenderedLog = ''
    CancellationRequested = $false
    IsBusy = $false
  }

  $uiState = [pscustomobject]@{
    LastLightPrecheck = $null
  }

  $timerBuild = New-Object System.Windows.Forms.Timer
  $timerBuild.Interval = 600

  $setSectionVisible = {
    param(
      [System.Windows.Forms.Control]$Control,
      [int]$RowIndex,
      [bool]$Visible,
      [int]$Height
    )

    $Control.Visible = $Visible
    $rootLayout.RowStyles[$RowIndex].SizeType = 'Absolute'
    $rootLayout.RowStyles[$RowIndex].Height = if ($Visible) { $Height } else { 0 }
  }.GetNewClosure()

  $updateToggleTexts = {
    $buttonToggleIcon.Text = if ($iconLayout.Visible) { '隐藏图标选项' } else { '显示图标选项' }
    $buttonToggleEnv.Text = if ($groupEnv.Visible) { '隐藏环境详情' } else { '显示环境详情' }
    $buttonTogglePrecheck.Text = if ($groupPrecheck.Visible) { '隐藏预检详情' } else { '显示预检详情' }
    $buttonToggleLog.Text = if ($groupLog.Visible) { '隐藏详细日志' } else { '显示详细日志' }
  }.GetNewClosure()

  $canPlanBuildOutput = {
    try {
      if ([string]::IsNullOrWhiteSpace($textProject.Text)) {
        return $false
      }

      $null = Get-PlannedOutputInfo -ProjectPath $textProject.Text -OutputPath $textOutput.Text -OutputFileName $textName.Text
      return $true
    }
    catch {
      return $false
    }
  }.GetNewClosure()

  $updateActionState = {
    $isBusy = [bool]$buildState.IsBusy
    $hasLightResult = $null -ne $uiState.LastLightPrecheck
    $hasValidBuildPlan = & $canPlanBuildOutput
    $buttonBuild.Enabled = (-not $isBusy) -and $hasLightResult -and ($uiState.LastLightPrecheck.State -ne 'Invalid') -and $hasValidBuildPlan
    $buttonCancel.Enabled = $isBusy -and (-not $buildState.CancellationRequested)
    $buttonProject.Enabled = -not $isBusy
    $buttonEntry.Enabled = -not $isBusy
    $buttonOutput.Enabled = -not $isBusy
    $buttonIcon.Enabled = -not $isBusy
    $buttonToggleIcon.Enabled = -not $isBusy
    $buttonToggleEnv.Enabled = -not $isBusy
    $buttonTogglePrecheck.Enabled = -not $isBusy
    $buttonToggleLog.Enabled = $true
    $buttonOpenOutput.Enabled = (-not $isBusy) -and $buildState.PlannedOutputExe -and (Test-Path -LiteralPath $buildState.PlannedOutputExe)
  }.GetNewClosure()

  $updateSummaryDisplay = {
    param(
      [psobject]$Result
    )

    $labelSummary.Text = "校验状态：[{0}] {1}" -f $Result.State, $Result.Message
    switch ($Result.State) {
      'Ready' { $labelSummary.ForeColor = [System.Drawing.Color]::DarkGreen }
      'Risk' { $labelSummary.ForeColor = [System.Drawing.Color]::DarkGoldenrod }
      default { $labelSummary.ForeColor = [System.Drawing.Color]::DarkRed }
    }
  }.GetNewClosure()

  $setIdleState = {
    $buildState.IsBusy = $false
    $buildState.CancellationRequested = $false
    & $updateActionState
  }.GetNewClosure()

  $setBusyState = {
    $buildState.IsBusy = $true
    $buildState.CancellationRequested = $false
    & $updateActionState
  }.GetNewClosure()

  $renderEnvironmentStatus = {
    $textEnv.Text = Format-EnvironmentLines -Items (Get-EnvironmentStatus)
  }.GetNewClosure()

  $renderPrecheck = {
    param(
      [switch]$IncludeDeep
    )

    $result = Get-PrecheckResult -ProjectPath $textProject.Text -EntryPath $textEntry.Text -OutputPath $textOutput.Text -IconPath $textIcon.Text -IncludeDeep:$IncludeDeep
    $textPrecheck.Text = Format-PrecheckLines -Result $result
    if (-not $IncludeDeep) {
      $uiState.LastLightPrecheck = $result
      & $updateSummaryDisplay -Result $result
      if (-not $buildState.IsBusy) {
        & $updateActionState
      }
    }
    return $result
  }.GetNewClosure()

  $refreshDefaults = {
    if ($textProject.Text -and (Test-Path $textProject.Text)) {
      $textName.Text = Get-DefaultOutputName -ProjectPath $textProject.Text
    }
  }.GetNewClosure()

  $renderBuildLogs = {
    param(
      [switch]$Force
    )

    if ((-not $Force) -and (-not $groupLog.Visible)) {
      return
    }

    $tailLineCount = 120
    $segments = New-Object System.Collections.Generic.List[string]

    if ($buildState.OutputLogPath -and (Test-Path -LiteralPath $buildState.OutputLogPath)) {
      $stdoutTail = @(
        Get-Content -LiteralPath $buildState.OutputLogPath -Tail $tailLineCount -ErrorAction SilentlyContinue
      ) -join [Environment]::NewLine
      if (-not [string]::IsNullOrWhiteSpace($stdoutTail)) {
        $segments.Add($stdoutTail)
      }
    }

    if ($buildState.ErrorLogPath -and (Test-Path -LiteralPath $buildState.ErrorLogPath)) {
      $stderrTail = @(
        Get-Content -LiteralPath $buildState.ErrorLogPath -Tail $tailLineCount -ErrorAction SilentlyContinue
      ) -join [Environment]::NewLine
      if (-not [string]::IsNullOrWhiteSpace($stderrTail)) {
        $segments.Add($stderrTail)
      }
    }

    $displayText = Format-GuiLogText -RawText ($segments -join [Environment]::NewLine)

    if ($displayText -ne $buildState.LastRenderedLog) {
      $buildState.LastRenderedLog = $displayText
      $textLog.Text = $displayText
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
    $null = & $renderPrecheck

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

    # Standard output/error redirection may flush slightly later than the process exit.
    # Give the log files a short chance to catch up before reading diagnostics and result.
    for ($i = 0; $i -lt 5; $i++) {
      Start-Sleep -Milliseconds 150
      & $renderBuildLogs -Force
    }

      $result = Read-BuildResultFile -ResultFilePath $buildState.ResultFilePath
      $resultStatus = [string]$result.status
      $buildState.Process = $null

      if ($resultStatus -eq 'success') {
        $builtOutput = [string]$result.outputExe
        $builtOutputExists = $builtOutput -and (Test-Path -LiteralPath $builtOutput)
        $warningMessages = @($result.warnings)
        if ($warningMessages.Count -gt 0) {
          & $appendLog ("后台结果提示：{0}" -f ($warningMessages -join '；'))
        }
        if ($builtOutputExists) {
          $labelStage.Text = "当前任务：打包完成 -> $builtOutput"
          $buttonOpenOutput.Enabled = $true
          [System.Windows.Forms.MessageBox]::Show("打包完成：`r`n$builtOutput", '完成')
        }
        else {
          $labelStage.Text = '当前任务：结果异常（产物缺失）'
          $buttonOpenOutput.Enabled = $false
          $missingOutputMessage = if ([string]::IsNullOrWhiteSpace($builtOutput)) {
            '结果文件标记为 success，但未提供输出文件路径。'
          }
          else {
            "结果文件标记为 success，但未找到输出文件：$builtOutput"
          }
          & $appendLog $missingOutputMessage
          [System.Windows.Forms.MessageBox]::Show("打包结果异常：`r`n$missingOutputMessage", '结果异常')
        }
      }
      elseif ($resultStatus -eq 'cancelled') {
        $labelStage.Text = '当前任务：已取消打包任务'
        $buttonOpenOutput.Enabled = $false
        $cancelMessage = if ([string]::IsNullOrWhiteSpace([string]$result.errorMessage)) {
          '用户主动取消了当前打包任务。'
        }
        else {
          [string]$result.errorMessage
        }
        & $appendLog $cancelMessage
      }
      elseif ($resultStatus -eq 'failed') {
        $errorMessage = if ([string]::IsNullOrWhiteSpace([string]$result.errorMessage)) {
          '后台任务失败，但结果文件未提供错误信息。'
        }
        else {
          [string]$result.errorMessage
        }
        $labelStage.Text = '当前任务：打包失败'
        $buttonOpenOutput.Enabled = $false
        [System.Windows.Forms.MessageBox]::Show("打包失败：`r`n$errorMessage", '打包失败')
      }
      else {
        $exitCodeText = if ($null -eq $exitCode) { '未返回' } else { [string]$exitCode }
        $missingResultMessage = if ([string]::IsNullOrWhiteSpace([string]$result.errorMessage)) {
          "后台进程已退出，但未得到有效结果文件。退出码：$exitCodeText"
        }
        else {
          "{0}`r`n退出码：{1}" -f [string]$result.errorMessage, $exitCodeText
        }
        $labelStage.Text = "当前任务：结果缺失（退出码 $exitCodeText）"
        $buttonOpenOutput.Enabled = $false
        [System.Windows.Forms.MessageBox]::Show("打包结果缺失：`r`n$missingResultMessage`r`n请查看日志。", '结果缺失')
      }
  }.GetNewClosure())

  $buttonProject.Add_Click({
    if ($folderDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      $textProject.Text = $folderDialog.SelectedPath
      if (-not $textOutput.Text) {
        $textOutput.Text = Get-DefaultOutputDir -ProjectPath $folderDialog.SelectedPath
      }
      & $refreshDefaults
      $null = & $renderPrecheck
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

      try {
        $null = Assert-SupportedEntryExtension -PathValue $openDialog.FileName
      }
      catch {
        [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '提示')
        return
      }

      $textEntry.Text = $openDialog.FileName
      $null = & $renderPrecheck
    }
  }.GetNewClosure())

  $buttonOutput.Add_Click({
    if ($folderDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      $textOutput.Text = $folderDialog.SelectedPath
      $null = & $renderPrecheck
    }
  }.GetNewClosure())

  $buttonIcon.Add_Click({
    if ($textProject.Text -and (Test-Path -LiteralPath $textProject.Text)) {
      $iconDialog.InitialDirectory = $textProject.Text
    }

    if ($iconDialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
      $textIcon.Text = $iconDialog.FileName
      $null = & $renderPrecheck
    }
  }.GetNewClosure())

  $textProject.Add_TextChanged({
    $null = & $renderPrecheck
  }.GetNewClosure())

  $textEntry.Add_TextChanged({
    $null = & $renderPrecheck
  }.GetNewClosure())

  $textOutput.Add_TextChanged({
    $null = & $renderPrecheck
  }.GetNewClosure())

  $textName.Add_TextChanged({
    & $updateActionState
  }.GetNewClosure())

  $textIcon.Add_TextChanged({
    $null = & $renderPrecheck
  }.GetNewClosure())

  $buttonOpenOutput.Add_Click({
    if ($buildState.PlannedOutputExe -and (Test-Path -LiteralPath $buildState.PlannedOutputExe)) {
      Start-Process explorer.exe "/select,`"$($buildState.PlannedOutputExe)`""
    }
  }.GetNewClosure())

  $buttonToggleIcon.Add_Click({
    & $setSectionVisible -Control $iconLayout -RowIndex 4 -Visible:(-not $iconLayout.Visible) -Height 42
    & $updateToggleTexts
  }.GetNewClosure())

  $buttonToggleEnv.Add_Click({
    & $setSectionVisible -Control $groupEnv -RowIndex 7 -Visible:(-not $groupEnv.Visible) -Height 120
    & $updateToggleTexts
  }.GetNewClosure())

  $buttonTogglePrecheck.Add_Click({
    & $setSectionVisible -Control $groupPrecheck -RowIndex 8 -Visible:(-not $groupPrecheck.Visible) -Height 170
    & $updateToggleTexts
  }.GetNewClosure())

  $buttonToggleLog.Add_Click({
    & $setSectionVisible -Control $groupLog -RowIndex 9 -Visible:(-not $groupLog.Visible) -Height 190
    & $updateToggleTexts
    if ($groupLog.Visible) {
      & $renderBuildLogs -Force
    }
  }.GetNewClosure())

  $buttonCancel.Add_Click({
    if ($buildState.Process -and -not $buildState.Process.HasExited) {
      try {
        $buildState.CancellationRequested = $true
        & $updateActionState
        $labelStage.Text = '当前任务：正在取消打包任务'
        & $appendLog '正在取消当前打包任务...'

        $stoppedIds = Stop-ProcessTreeBestEffort -ProcessId $buildState.Process.Id -Log $appendLog
        try {
          $buildState.Process.Refresh()
        }
        catch {
        }

        $canRecordCancelled = (@($stoppedIds).Count -gt 0) -or $buildState.Process.HasExited
        $currentResult = Read-BuildResultFile -ResultFilePath $buildState.ResultFilePath
        if ($canRecordCancelled -and $currentResult.status -eq 'missing_result') {
          Write-BuildResultFile -ResultFilePath $buildState.ResultFilePath -Status 'cancelled' -OutputExe '' -Sha256 '' -ErrorMessage '用户主动取消了当前打包任务。' -Warnings @()
        }

        if (@($stoppedIds).Count -eq 0) {
          & $appendLog '未能确认已停止后台进程，将等待后台状态回收。'
        }
      }
      catch {
        $buildState.CancellationRequested = $false
        & $updateActionState
        & $appendLog "取消任务失败：$($_.Exception.Message)"
      }
    }
  }.GetNewClosure())

  $buttonBuild.Add_Click({
    try {
      $buttonOpenOutput.Enabled = $false
      $textLog.Clear()
      $buildState.LastRenderedLog = ''
      $labelStage.Text = '当前任务：正在准备打包'
      & $renderEnvironmentStatus

      if (-not (Test-NSISInstalled)) {
        [System.Windows.Forms.MessageBox]::Show('未检测到 NSIS，工具将先自动安装。安装过程中可能出现系统权限确认，请允许完成。', '自动安装依赖')
      }

      $precheckResult = & $renderPrecheck
      if ($precheckResult.State -eq 'Invalid') {
        throw "预检未通过：$($precheckResult.Message)"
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
      $buildState.ResultFilePath = Join-Path $taskRoot 'result.json'
      $buildState.PlannedOutputExe = $plan.OutputExe
      $buildState.CancellationRequested = $false

      $launcherScriptPath = Get-LauncherScriptPath

      $argumentList = New-Object 'System.Collections.Generic.List[string]'
      $argumentList.Add('-NoProfile')
      $argumentList.Add('-ExecutionPolicy')
      $argumentList.Add('Bypass')
      $argumentList.Add('-File')
      $argumentList.Add($launcherScriptPath)
      $argumentList.Add('-NoGui')
      $argumentList.Add('-ResultFile')
      $argumentList.Add($buildState.ResultFilePath)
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

      if ($textIcon.Text) {
        $argumentList.Add('-IconFile')
        $argumentList.Add($textIcon.Text)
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

      $labelStage.Text = "当前任务：后台打包中 -> $($plan.OutputExe)"
      & $appendLog "已启动后台打包任务（PID=$($buildState.Process.Id)）"
      & $setBusyState
      $timerBuild.Start()
    }
    catch {
      & $appendLog $_.Exception.Message
      $labelStage.Text = '当前任务：启动打包失败'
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

  if ($IconFile) {
    $textIcon.Text = $IconFile
  }

  & $setSectionVisible -Control $iconLayout -RowIndex 4 -Visible:([bool]$IconFile) -Height 42
  & $setSectionVisible -Control $groupEnv -RowIndex 7 -Visible:$false -Height 120
  & $setSectionVisible -Control $groupPrecheck -RowIndex 8 -Visible:$false -Height 170
  & $setSectionVisible -Control $groupLog -RowIndex 9 -Visible:$false -Height 190
  & $updateToggleTexts
  & $setIdleState
  & $renderEnvironmentStatus
  $null = & $renderPrecheck

  return $form
}

if ($NoGui) {
  try {
    $null = Invoke-PackageBuild -ProjectPath $ProjectDir -EntryPath $EntryFile -OutputPath $OutputDir -OutputFileName $OutputName -IconPath $IconFile -ResultFilePath $ResultFile -SkipDeepPrecheck:$SkipDeepPrecheck -Log { param($Message) Write-Host $Message }
    exit 0
  }
  catch {
    Write-BuildResultFile -ResultFilePath $ResultFile -Status 'failed' -OutputExe '' -Sha256 '' -ErrorMessage $_.Exception.Message -Warnings @()
    throw
  }
}

Ensure-GuiDependenciesLoaded
[System.Windows.Forms.Application]::EnableVisualStyles()
[System.Windows.Forms.Application]::SetCompatibleTextRenderingDefault($false)
$mainForm = New-MainForm
[void]$mainForm.ShowDialog()
