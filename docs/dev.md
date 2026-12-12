# Blue Bloom 本机开发

本地修改放在 `dev`，`main` 用于跟踪上游。自用版基于上游 1.1.2，包含上游 `e3e1402` 的 AVRCP 测试。
本机使用 Apple Silicon、Command Line Tools 中的 macOS 26.5 SDK、Python 3.9 和 Bazelisk。Bazel 版本由 `.bazelversion` 固定。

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

## 离线回归

`--test` 运行下列测试。测试使用模拟连接、内存音频和临时套接字，无需接管蓝牙或安装驱动。

| 测试 | 覆盖范围 |
| --- | --- |
| `avrcp_frames` | 遥控命令字段、播放状态订阅、连续 32 次调音量、确认丢失、错配应答和关闭后的对象释放 |
| `session_checks` | 断开中重连、取消重连、软件音量回退、固定长度信令拆包与粘包、多端点协商、最高采样率和过小的媒体包 |
| `streamer_pacing` | 模拟链路拥堵、恢复、发送节奏和自适应码率 |
| `awdl_helper_test` | 模拟网络接口和辅助程序协议 |
| `selftest`、`codectest` | aptX 编解码、编入的五种编码及采样率选择 |
| `aac_roundtrip`、`ldac_roundtrip`、`sbc_roundtrip`、`rate_converter` | 三种编码的往返质量、SBC 切换码率时按实际帧数计算信噪比、采样率转换 |

单独运行新增的会话测试和遥控测试可使用以下命令。

```sh
bazel test --lockfile_mode=off --macos_sdk_version=26.5 --test_output=errors \
  //tools/codectest:session_checks //tools/codectest:avrcp_frames
```
