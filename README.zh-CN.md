# reaper-harness

在 Windows 上用 REAPER 无人值守地测试 VST3 插件：渲染对拍（null test）、旁路、存盘重开、反复加减实例。
每次运行都用一份私有的、隔离的 REAPER 配置，不会碰你自己的 REAPER 设置。

> **状态：** v0.2.1，第三个预览版（[CHANGELOG.md](CHANGELOG.md)）。只支持 Windows x64 和 VST3 效果器；真机只在 REAPER 7.82
> 上测过。配置文件和结果文件都带 `schema: 1`：两种格式的改动要么向后兼容，要么升这个数字，并在 CHANGELOG 里写明怎么迁移。
> 0.x 版本之间命令行参数仍可能变。
>
> **macOS：** 开发中，现在拒绝运行。**LUNA preview：** 一个单独的命令，目前只在一台 Windows 电脑的 LUNA 3.1.4 上试过
> （[怎么用](docs/LUNA.md)）。

[English](README.md)

- **每个插件项目一份配置文件。** 项目在里面列出自己的插件、轨道布局和测试场景；工具据此生成 REAPER 工程，
  经 Lua 脚本驱动 REAPER 渲染，再逐个样本比较渲染结果。
- **默认安全。** REAPER 走 Dummy 音频设备，用私有配置目录。这个目录有可能是 REAPER 的默认资源目录时，
  工具拒绝启动；只结束自己启动的进程；每轮前后都核对默认资源目录没有被改动。
- **测的就是你给的那份构建。** 每一轮都从 REAPER 进程的模块清单和 REAPER 自己的 `fx_ident` 两处证明：
  加载进来的插件二进制是你这份构建的私有副本，而不是系统里装着的同名发布版。
- **不会悄悄放行。** 结局只有 PASS、FAIL、INCOMPLETE（没有结论）、SKIPPED、REFUSED；INCOMPLETE 永远不算 PASS。
  内置反例每一轮都证明对拍器、看门狗和各道护栏仍然有效。
- **只在本机用。** 它驱动本机装好的 REAPER 7，需要真实的桌面会话；REAPER 的许可按 REAPER 自己的条款办理。
  它不是给托管的 CI runner 用的。它自己的自测不需要 REAPER，在任何 Windows 机器上都能跑。

## 测什么

| kind | |
|---|---|
| `render` | 渲染一个布局（轨道、文件夹、发送、声像与静音、FX 链，参数按名字设定或用带名字的插件 state，每轨可有自己的测试信号或使用者自己的 WAV 文件），与干声渲染、重复渲染或一个变体（换块长、渲染方式、旁路或布局）比较，或者单独判定：逐位相同，或残差在限内，或只测量并报告残差、不作判定；对齐偏移等于预期；可加峰值、静音和每声道电平与平衡检查；可在源结束后多渲染最多 60 秒（尾巴）；总输出之外任意轨道可单独导出成 stem，可按需保留；一个场景可展开成多个参数变体（插件参数、state、旁路），每个变体都是单独的场景；插件的测试构建可以拿到自己的文件和一个目录，它写进目录的文件会被收集 |
| `device` | Dummy 设备按配置的块长、采样率和预测性 FX 处理设置运行；每个 FX 都已加载、不是 offline、报出预期的延迟，参数读回与设定一致，持有给它的那份 state |
| `savereopen` | 存盘再打开（一次或多次）后每个 FX、参数与 state 都不变，重开的工程渲染结果逐位相同 |
| `instances` | 反复加减实例，句柄与内存的增长不超过上限 |
| `transport` | 让一条轨依次经过走带（停止、播放、暂停）、录音待命与输入监听的各种状态，逐个检查它的 FX 链有没有被调用、从工具喂入的输入收到了什么，也可以同时反复开关插件窗口，让它保持打开并截图；从不录音 |

工具自带一个很小的 JSFX：把信号延迟若干样本，并（按设定）把这段延迟报成插件延迟，用来测延迟补偿，不依赖 REAPER
自带的效果器；另有两个给 `transport` 用：一个数 FX 链被调用的块，一个给轨道的输入喂数据。插件的测试构建可以[自己报计数](docs/CONFIG.md#reports)，比如宿主有没有告诉它这次渲染是离线的，和音频一起判定。渲染场景可以[保留它的渲染文件与 stem](docs/CONFIG.md#keep)，放在结果文件旁边，每个场景在清单里记一行：每个文件是什么、每轨播放了什么、每个 FX 渲染时的样子，供工具之外分析。扩展可以加产品专用的 kind 和驱动步骤（[docs/EXTENDING.md](docs/EXTENDING.md)）。

被测插件可以是 VST3 bundle，也可以是单个 `.vst3` 文件。没有 `moduleinfo.json` 的插件，或者含多个类的 bundle，在配置里写明它的[类](docs/CONFIG.md#class)；`run.ps1 -List classes` 列出 REAPER 在其中找到的类，每个类一行，可以直接抄进配置。插件需要放在自己旁边的文件或文件夹，作为它的 [resources](docs/CONFIG.md#resources) 一起复制。

## 快速开始

需要：Windows 10 或 11、PowerShell 7.4+、REAPER 7（x64）。

```powershell
# 一次性：建私有配置目录（永远不能在 %APPDATA% 下）
pwsh doctor.ps1 -CfgDir D:\reaper-harness\cfg -Init

# 检查配置文件和本机（不会启动 REAPER）
pwsh doctor.ps1 -CfgDir D:\reaper-harness\cfg -Config my-plugin.json -PluginDir D:\build\VST3

# 列出插件的参数（启动一次 REAPER，不跑场景）
pwsh run.ps1 -List params -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results

# 列出 REAPER 给插件显示的类（启动一次 REAPER，不跑场景）
pwsh run.ps1 -List classes -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results

# 运行
pwsh run.ps1 -Config my-plugin.json -CfgDir D:\reaper-harness\cfg -PluginDir D:\build\VST3 -ResultDir D:\reaper-harness\results

# 把一个结果文件做成简短的 Markdown 报告，并给出相对基线变了的截图（不会启动 REAPER）
pwsh report.ps1 -Result D:\reaper-harness\results\<result>.json -Baseline D:\reaper-harness\baseline

# 工具自己的自测（不需要 REAPER）
pwsh run.ps1 -SelfTest
```

用 `-Tags` 选择带有指定标签的场景，或用 `-Rerun failed` 重跑失败和未完成的场景。
参见[选择场景](docs/USAGE.md#picking-scenarios)。

退出码：0 PASS，1 FAIL，2 INCOMPLETE，3 SKIPPED，64 被护栏拒绝或用法错误。

`report.ps1` 把一个结果文件做成简短的报告，写出哪些没通过、哪些截图有变化（[验收报告](docs/USAGE.md#acceptance-report)）；退出码：0 全部 PASS，1 FAIL，2 INCOMPLETE，3 SKIPPED，64 被护栏拒绝或用法错误。

## 在你的插件项目里使用

工具单独克隆一份，钉在一个提交上；你自己的仓里只放配置文件（需要时再加模板工程和扩展模块），不要把工具复制进去。
[docs/INTEGRATING.md](docs/INTEGRATING.md) 带着一个完整示例（[examples/scvb/](examples/scvb/)）一步步讲：
怎么拿工具、私有配置目录、写配置、从模板工程取插件 state、读结果、跳过标记与 GUI 锁的约定，以及哪些事绝对不能做。

## 文档

文档正文是英文：

- [CHANGELOG.md](CHANGELOG.md)：每个版本改了什么
- [docs/INTEGRATING.md](docs/INTEGRATING.md)：在你的插件项目里使用，附完整示例
- [docs/USAGE.md](docs/USAGE.md)：怎么运行、各个参数、退出码
- [docs/CONFIG.md](docs/CONFIG.md)：配置文件；`schema/config.schema.json` 是它的 JSON Schema
- [docs/SAFETY.md](docs/SAFETY.md)：保证了什么、为什么
- [docs/RESULTS.md](docs/RESULTS.md)：结果文件
- [docs/EXTENDING.md](docs/EXTENDING.md)：扩展模块与 Lua 步骤
- [docs/LUNA.md](docs/LUNA.md)：LUNA preview

REAPER 是 Cockos Incorporated 的商标。本项目与 Cockos 没有关联，也未获其认可。

## 许可证

MIT，见 [LICENSE](LICENSE)。
