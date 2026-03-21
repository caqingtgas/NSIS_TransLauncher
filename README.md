# NSIS_TransLauncher

一个基于 `NSIS` 的 Windows 单文件分发工具，用来把“需要整目录分发的程序”包装成“更方便交付的单个 `.exe`”。

它解决的是单文件分发问题，不是原地运行问题。最终产物运行时仍会先解包到临时目录，再从临时目录启动真实入口。

---

## 当前能力

- 提供 WinForms 图形界面
- 提供 `-NoGui` 命令行打包入口
- 支持后台打包，界面不中断
- 支持取消当前任务
- 支持打包完成后打开输出位置
- 自动检测 NSIS
- 未安装 NSIS 时，尝试通过 `winget` 安装
- 输入变化时自动执行轻校验
- 启动后台打包后执行一次深校验
- GUI 后台任务通过结构化结果文件判断 `success / failed / cancelled / missing_result`

当前稳定支持的入口类型：

- `.exe`
- `.com`
- `.bat`
- `.cmd`
- `.ps1`

---

## 启动入口

### GUI 入口

对外只保留一个图形界面启动入口：

- `启动工具.vbs`

它会隐藏 PowerShell 窗口并启动主脚本 GUI。

### 开发 / CLI 入口

开发和命令行调用使用：

- `NSIS_TransLauncher.ps1`

无界面打包示例：

```powershell
powershell -ExecutionPolicy Bypass -File .\NSIS_TransLauncher.ps1 `
  -NoGui `
  -ProjectDir "E:\Example\AppFolder" `
  -EntryFile "E:\Example\AppFolder\app.exe" `
  -OutputDir "E:\Example\Output" `
  -OutputName "MyApp-SingleFile.exe" `
  -IconFile "E:\Example\app.ico" `
  -ResultFile "E:\Example\Output\result.json"
```

---

## 图形界面流程

默认主界面是紧凑的单任务流：

1. 项目目录
2. 启动文件
3. 输出目录
4. 输出文件名
5. 图标（可折叠）
6. 开始打包

默认主界面只保留：

- 主流程输入
- 状态摘要
- 开始打包
- 取消任务
- 打开输出

环境详情、预检详情、详细日志都放在折叠详情区，默认收起。

---

## 预检模型

工具现在使用两层预检：

### 轻校验

用于输入变化时自动执行，主要检查：

- 路径是否存在
- 项目目录是否合法
- 启动文件是否位于项目目录内部
- 输出目录是否可写
- 启动文件类型是否合法

### 深校验

在后台打包流程开始后执行一次，主要补充递归扫描类检查，例如：

- 体积风险
- 驱动文件
- 自更新器 / 卸载器

预检统一输出状态模型：

- `Ready`
- `Risk`
- `Invalid`

---

## 命令行参数

- `-ProjectDir`
  项目目录，也就是原始程序根目录

- `-EntryFile`
  项目目录内部的启动文件，仅支持 `.exe`、`.com`、`.bat`、`.cmd`、`.ps1`

- `-OutputDir`
  输出目录，可选；留空时默认输出到项目目录同级

- `-OutputName`
  输出文件名，可选；留空时自动生成

- `-IconFile`
  可选图标文件；当前稳定支持 `.ico` 或 `.exe`

- `-NoGui`
  启用无界面模式

- `-ResultFile`
  可选；用于输出结构化结果文件

- `-SkipDeepPrecheck`
  可选；跳过深校验。默认仅建议在你明确知道项目情况时用于命令行调用。

---

## 打包与启动链路

当前构建链路是：

1. 直接从原项目目录读取文件
2. 构建阶段生成 `LaunchPlan`
3. `LaunchPlan` 生成唯一的 `NsisExecCommand`
4. 构建阶段写入临时 `launch-command.nsh`
5. 调用 `templates\portable-app.nsi`
6. NSIS 打包项目文件，并在运行时 `ExecWait` 这条统一启动命令

当前模板使用的核心构建参数是：

- `PROJECT_DIR`
- `OUTPUT_EXE`
- `LAUNCH_COMMAND_FILE`
- `LAUNCH_WORKDIR`
- `APP_ICON`（可选）

`launch-command.nsh` 当前定义：

- `LAUNCH_EXEC_COMMAND`

`LaunchPlan` 当前包含这些字段：

- `EntryRelativePath`
- `NsisWorkingDirectory`
- `NsisExecCommand`

运行时不再依赖额外 PowerShell 启动脚本，也不再由 NSIS 模板自己按扩展名分支判断启动方式。稳定入口类型的启动规则只在构建阶段维护一份。

---

## 图标处理

图标规则：

- 如果手动指定 `-IconFile` 或界面中选择了图标，优先使用该图标
- 如果没有指定图标，且启动文件是 `.exe`，会尝试提取入口 EXE 图标
- 如果未指定图标且无法提取，则回退到 NSIS 默认图标

当前稳定支持的图标来源：

- `.ico`
- `.exe`

---

## 结果文件与后台任务状态

后台 `-NoGui` 模式可输出结构化结果文件，当前字段为：

- `status`
- `success`
- `outputExe`
- `sha256`
- `errorMessage`
- `warnings`

其中：

- `status` 是主状态字段
- `success` 由 `status` 推导，只有 `status=success` 时才为 `true`

当前状态值：

- `success`
- `failed`
- `cancelled`
- `missing_result`

GUI 主判定只根据后台进程状态和结果文件，不再用日志关键字推断成功失败。

当前 GUI 行为：

- `success` 且产物存在：显示完成，可打开输出
- `success` 但产物不存在：显示结果异常
- `failed`：显示明确失败信息
- `cancelled`：显示任务已取消
- `missing_result`：显示结果缺失，并提示查看日志

取消任务时会对后台进程做 best-effort 清理；如果后台尚未写出结果，GUI 会补写 `cancelled` 状态结果文件。

---

## 环境依赖

运行环境要求：

- Windows
- Windows PowerShell
- 已安装 NSIS，或者系统可用 `winget` 以便自动安装 NSIS

常见 NSIS 路径：

- `C:\Program Files (x86)\NSIS\makensis.exe`

如果目标环境禁用了 PowerShell、脚本执行或 `winget`，需要自行处理依赖。

---

## 适用场景

适合下面这类程序：

- 已经能整目录运行的 Windows 程序
- 便携式桌面工具
- Electron 目录版程序
- 带 DLL / 资源目录的桌面程序
- 需要离线分发给非技术用户的工具

---

## 不适用场景

通常不适合：

- 驱动程序
- Windows 服务
- 强依赖固定安装路径的软件
- 需要 COM / Shell / 系统级注册的软件
- 强依赖自更新覆盖自身的软件
- 严格要求“不落地临时目录”的程序

---

## 已知边界

- 运行时仍依赖临时目录
- 本质是单文件分发，不是真正单二进制
- 默认入口类型仅支持 `.exe`、`.com`、`.bat`、`.cmd`、`.ps1`
- 图标提取只覆盖 `.ico` 和 `.exe`
- 预检是规则检查，不代表绝对兼容
- 取消任务是 best-effort 终止，不保证所有后台子进程都能被完全回收
- GUI 仍是 PowerShell WinForms 实现

---

## 项目结构

```text
NSIS_TransLauncher/
├─ NSIS_TransLauncher.ps1   # 主脚本，包含 GUI、CLI、预检和打包核心
├─ 启动工具.vbs              # 对外 GUI 启动入口
├─ templates/
│  └─ portable-app.nsi      # NSIS 模板
└─ README.md
```
