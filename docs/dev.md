# Blue Bloom 本机开发

本地修改放在 `dev`，`main` 用于跟踪上游。自用版基于上游 1.1.2，包含上游 `e3e1402` 的 AVRCP 测试。
本机使用 Apple Silicon、Command Line Tools 中的 macOS 26.5 SDK、Python 3.9、Bazelisk 和 Rust（本机验证版本为 rustc 1.97.1）。Bazel 版本由 `.bazelversion` 固定。

## 更新应用

先退出菜单栏里的 Blue Bloom。在仓库根目录执行以下命令。

```sh
git switch dev
tools/build-dev.py --test --install
open /Applications/BlueBloom.app
```

- 省略 `--install` 会将应用放在 `dist/dev/BlueBloom.app`。命令行工具始终生成在 `dist/dev/bluebloom`。
- 安装脚本只替换已退出的 dev 版本。它不会启动应用、安装系统驱动或重启音频服务。
- 版本在「关于」和诊断信息里显示为 `dev-<提交号>`。有未提交改动时会加上 `-dirty`。建议提交后再安装。
- dev 版默认关闭上游版本提醒，保留手动检查和已保存的设置。更新自用版时重新从本地分支编译。
- 这套脚本用 Bazel 构建本机库和测试，再用 clang 和 swiftc 链接。没有完整 Xcode 时使用仓库的平面图标，直接编译简单字符串目录。应用采用本机临时签名，打包时校验内置驱动和辅助程序。
- 首次使用在菜单栏里按引导授权蓝牙并安装虚拟音频设备。安装驱动需要管理员授权，音频服务会重启。耳机接管和实际使用的编码需连接真机确认。

## aptX Adaptive 自用版

默认优先级为 LDAC、aptX Adaptive、aptX HD、aptX、AAC、SBC。对已设置首选编码的耳机，原选择继续生效。可以在「设置」的设备页改回自动，或直接选择 aptX Adaptive。播放时以菜单栏面板中的编码标记为准。旧缓存中带有原始能力数据的 `D7/AD` 会自动重新识别。若没有显示，清除该耳机的编码缓存后重新连接即可。

本分支使用 [AKS-Logic 的独立 Rust 编码器](https://github.com/AKS-Logic/aptx-adaptive-linux/tree/f21ecec771c5b415b959c67e93aa5ed9f91ab7c7/crates/aptx-adaptive)，只接入立体声 HQ。源码、表格和许可随库保存，构建时使用本机 `rustc` 编译静态库，无需下载 Cargo 依赖或运行 Linux 音频服务。具体来源见 [VERSION](../third_party/aptx_adaptive/VERSION)。此版本未实现 R3 Lossless 和专用低延迟模式。

| 耳机能力 | 采样率 | 逐级调整的标称码率（kbps） |
| --- | --- | --- |
| R1 | 48 kHz | 318、364、427 |
| R2 | 44.1 或 48 kHz | 204、270、340、427 |
| R2 | 96 kHz | 255、340、420、646 |

- 实际可选采样率取决于耳机声明，遇到标记为 2.2 的解码器会跳过可能需要 R3 的 44.1 kHz。每个媒体包长 668 字节。耳机拒绝配置或媒体 MTU 太小时，会按照原有机制尝试下一个可用编码。
- 链路拥堵时通过改变每包承载的音频时长调整码率，恢复后逐级升档。面板显示的是一段时间内的实际发送速率，和标称码率可能有差异。
- aptX 与 aptX HD 在 Wi-Fi 频段变化导致包大小调整时沿用原编码器，保持预测状态与校验周期连续。
- 真机验证时查看 `~/Library/Logs/BlueBloom.log` 中的 `Configuring SEID`、`aptX Adaptive R` 和码率变化记录，结合听感确认。离线测试无法验证特定固件的解码表现。

## 排查短促的单声道爆音

当实时采集队列超过 400 毫秒时，Blue Bloom 会跳过一段音频，只保留最后 100 毫秒。左右声道在跳过前后的波形不同，可能只有一边出现突变。自用版用原本将被丢弃的开头 2 毫秒与保留段的开头交叉淡化。开始或恢复推流时，前 2 毫秒从静音淡入。所有实时编码共享这条路径，正常连续播放不做额外处理。

发生异响时，可在**当时播放的 Mac** 上对照 `~/Library/Logs/BlueBloom.log` 的时间，检查以下记录。记录不包含音频内容。

- `Capture backlog trimmed` 表示采集积压，记录跳过的帧数与过渡长度。
- `media channel blocked` 表示媒体发送被阻塞。单独出现这条记录不一定会丢帧。
- `Resumed after` 或 `Configuring SEID` 可用于核对恢复播放或编码切换。

过渡只能减轻软件跳过采样时的波形突变。它不能补回丢失的音频，也无法判断耳机收到的数据或降噪系统的状态。

## 离线回归

`--test` 运行下列测试。测试使用模拟连接、内存音频和临时套接字，无需接管蓝牙或安装驱动。

| 测试 | 覆盖范围 |
| --- | --- |
| `avrcp_frames` | 遥控命令字段、播放状态订阅、连续 32 次调音量、确认丢失、错配应答和关闭后的对象释放 |
| `aptx_packets` | R1、R2 能力协商和四组参考数据包，aptX 与 aptX HD 在包大小变化时的码流连续性 |
| `session_checks` | 断开中重连、取消重连、软件音量回退、固定长度信令拆包与粘包、多端点协商、编码优先级和拒绝回退、最高采样率和过小的媒体包 |
| `streamer_pacing` | 模拟链路拥堵、恢复、发送节奏、自适应码率、左右声道在过渡处的连续性和环形缓冲区回绕 |
| `awdl_helper_test` | 模拟网络接口和辅助程序协议 |
| `selftest`、`codectest` | aptX 编解码、编入的六种编码及采样率选择 |
| `aac_roundtrip`、`ldac_roundtrip`、`sbc_roundtrip`、`rate_converter` | 三种编码的往返质量、SBC 切换码率时按实际帧数计算信噪比、采样率转换 |

单独运行新增的会话测试和遥控测试可使用以下命令。

```sh
bazel test --lockfile_mode=off --macos_sdk_version=26.5 --test_output=errors \
  //tools/codectest:session_checks //tools/codectest:avrcp_frames
```
