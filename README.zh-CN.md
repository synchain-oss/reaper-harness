[English](README.md)

# reaper-harness

> 在 Windows 上用真实的 REAPER 测试你的 VST3 效果器，全程不用人守着，每项测试都给出结论。

<p align="center"><img src="docs/images/readme/real-run.gif" alt="reaper-harness 驱动 REAPER：播放时插件窗口打开又关闭，四轨工程重新打开，实时渲染画出波形，带效果器的轨道被添加又移除。" width="820"></p>
<p align="center"><sub>REAPER 7.82 真机录制，经过剪辑和加速：1 插件窗口自动打开和关闭，2 工程存盘后重开，3 实时渲染，4 反复加减实例。被测的是工具自带的小型 JSFX 延迟效果器，不是 VST3 插件。</sub></p>

做 VST3 效果器，每编译一次都要打开 DAW，把插件窗口、工程重开、渲染结果和上报的延迟手动查一遍。reaper-harness 替你做这些检查。你把插件和测试写进一份 JSON 配置，然后运行一条命令。

[官网](https://www.synchain.cn/zh) · [Releases](https://github.com/synchain-oss/reaper-harness/releases) · [快速开始](#快速开始) · [接入你的插件项目](docs/INTEGRATING.md)

**状态：** 预览版。最新发布是 [v0.2.1](https://github.com/synchain-oss/reaper-harness/releases/tag/v0.2.1)。`dev` 分支上有尚未发布的内容，其中有一个在 LUNA 这款 DAW 里做测试的预览命令，目前只在一台 Windows 电脑上试过（[详情](#状态与限制)）。只支持 Windows x64 和 VST3 效果器；macOS 开发中，现在拒绝运行。

## 为什么用 reaper-harness

- **自己驱动真实宿主。** 一条命令，测试需要启动几次 REAPER 就启动几次，跑完自己关掉。本页展示的这次运行启动了 18 次 REAPER，用时 153.8 秒。
- **查出耳朵听不出的问题。** 渲染结果逐个样本比较。在这次运行里，工具自带的演示延迟效果器被设成不上报它的 64 个样本延迟，这一点被查了出来。每一轮默认还会验证：只错开 1 个样本也能发现。
- **覆盖只在宿主里才出现的问题。** 有些问题要等宿主加载了插件才会出现：播放的时候，工程存盘重开的时候，反复加减实例的时候。五类测试覆盖这些情况（见[测什么](#测什么)）。
- **测的是你刚编译的那一份。** REAPER 可能加载系统里装着的同名发布版，而渲染结果看不出加载的是哪一份。工具会核对 REAPER 实际加载的文件；证明不了，这一轮就不算通过。
- **和你日常用的 REAPER 分开。** 它用自己的私有配置和 Dummy 音频设备，只结束自己启动的 REAPER，每轮前后都核对你自己的 REAPER 设置目录没有被改动。
- **结论清楚。** 没能运行或没法判定的测试会如实标出，不算通过。每一轮默认还会跑内置的反例（加 `-NoNegative` 可以关掉），它们必须按预期的方式出错，以此证明检查本身仍然有效。

## 工作方式

1. **写配置。** 每个插件项目一份 JSON，列出插件、轨道布局和测试。
2. **运行。** 运行一条命令，人可以离开。工具生成 REAPER 工程，启动 REAPER，渲染并比较。
3. **看结果。** 每项测试的结论会打印在控制台，也写进脚本能读的结果文件。再运行一条命令，可以得到一份简短的 Markdown 报告。

<p align="center"><img src="docs/images/readme/real-result.png" alt="reaper-harness 一次运行的终端文字：准备步骤和五个场景 PASS，latency-missing 因偏移 64 个样本而 FAIL，八个内置反例 PASS，共启动 REAPER 18 次，用时 153.8 秒。" width="820"></p>
<p align="center"><sub>同一次运行的控制台输出，颜色是后加的，过长的行有截断。唯一的 FAIL 是故意放的：一个没有上报 64 个样本延迟的效果器。neg- 开头的几行是内置反例，只有得到各自预期的结局（FAIL、INCOMPLETE、SKIPPED 或 REFUSED）才算通过。</sub></p>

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

## 状态与限制

- **发布情况。** 最新发布是 v0.2.1，第三个预览版（[CHANGELOG.md](CHANGELOG.md)）。它没有安装包，也没有二进制文件，用的时候克隆这个标签。`dev` 分支上还有尚未发布的改动，没有单独的版本号，CHANGELOG 把它们列在 Unreleased 下。
- **平台。** 只支持 Windows x64。真机只在 Windows 10 的 REAPER 7.82 上测过。
- **插件。** 只支持 VST3 效果器。不支持 VST3 乐器，VST2、CLAP、AU 插件无法写进配置。
- **macOS。** 开发中，现在拒绝运行。
- **LUNA preview。** 一个单独的命令（`luna.ps1`）：LUNA 分别导出带插件和不带插件的音频，工具再逐个样本比较这些文件。它只在 `dev` 上，v0.2.1 里没有。目前只在一台 Windows 电脑的 LUNA 3.1.4 上试过（[怎么用](docs/LUNA.md)）。
- **格式。** 配置文件和结果文件都带 `schema: 1`：两种格式的改动要么向后兼容，要么升这个数字，并在 CHANGELOG 里写明怎么迁移。0.x 版本之间命令行参数仍可能变。
- **只在本机用。** 它驱动本机装好的 REAPER 7，需要真实的桌面会话；REAPER 的许可按 REAPER 自己的条款办理。它不是给托管的 CI runner 用的。它自己的自测不需要 REAPER，在任何 Windows 机器上都能跑，其中一部分在 Linux 上也能跑。

## 快速开始

需要：Windows 10 或 11、PowerShell 7.4+、REAPER 7（x64）。工具不需要安装，克隆仓库就能用。

```powershell
# 拿到工具（直接克隆得到的是 dev，即最新状态；要用最新发布版，再运行：git checkout v0.2.1）
git clone https://github.com/synchain-oss/reaper-harness.git D:\tools\reaper-harness
cd D:\tools\reaper-harness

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

`my-plugin.json` 是你的配置文件：可以从 [docs/USAGE.md](docs/USAGE.md#listing-parameters) 里的最小配置改起，写法见
[docs/CONFIG.md](docs/CONFIG.md)；[tests/fixtures/config.json](tests/fixtures/config.json) 是写法更全的例子，它引用了同目录下的其他文件。运行前先关掉你自己的 REAPER；本机还有别的 REAPER 在运行时，整次运行会是 SKIPPED。

用 `-Tags` 选择带有指定标签的场景，或用 `-Rerun failed` 重跑失败和未完成的场景。
参见[选择场景](docs/USAGE.md#picking-scenarios)。

退出码：0 PASS，1 FAIL，2 INCOMPLETE，3 SKIPPED，64 被护栏拒绝或用法错误。

`report.ps1` 把一个结果文件做成简短的报告，写出哪些没通过、哪些截图有变化（[验收报告](docs/USAGE.md#acceptance-report)）；退出码：0 全部 PASS，1 FAIL，2 INCOMPLETE，3 SKIPPED，64 被护栏拒绝或用法错误。

## 在你的插件项目里使用

工具单独克隆一份，钉在一个提交上；你自己的仓里只放配置文件（需要时再加模板工程和扩展模块），不要把工具复制进去。
[docs/INTEGRATING.md](docs/INTEGRATING.md) 带着一个完整示例（[examples/scvb/](examples/scvb/)）一步步讲：
怎么拿工具、私有配置目录、写配置、从模板工程取插件 state、读结果、跳过标记与 GUI 锁的约定，以及哪些事绝对不能做。

## 技术细节

- **从配置到结论。** 工具按配置生成 REAPER 工程，经 Lua 脚本驱动 REAPER 渲染，再逐个样本比较渲染结果。
- **隔离。** 私有配置目录不能是 REAPER 的默认资源目录：有这种可能时，工具拒绝启动。
- **核对构建。** 每一轮都从两处证明加载进来的插件二进制是你这份构建的私有副本：REAPER 进程的模块清单，以及 REAPER 自己的 `fx_ident`。
- **结局。** PASS、FAIL、INCOMPLETE（没有结论）、SKIPPED、REFUSED；INCOMPLETE 不算 PASS。内置反例默认每一轮都证明对拍器、看门狗和各道护栏仍然有效。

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

## Synchain 的其他项目

reaper-harness 由 [Synchain](https://www.synchain.cn/zh) 制作。Synchain 是在浏览器里运行的音乐与音频制作协作平台。相关仓库：[SCVB](https://github.com/synchain-oss/scvb)，[examples/scvb/](examples/scvb/) 里那个完整示例测的是这组插件；[luna-tools](https://github.com/synchain-oss/luna-tools)，LUNA preview 用到的命令行工具。
