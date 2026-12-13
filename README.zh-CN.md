<p align="center">
  <img src="docs/icon.png" width="112" alt="Trike 图标">
</p>

<h1 align="center">Trike</h1>

<p align="center">
  Rex 终端多路复用器的第三方 iOS 客户端，支持 iOS 18 及以上版本。
</p>

<p align="center">
  <a href="README.md">English</a> · <b>简体中文</b>
</p>

<p>
  <img src="docs/screenshots/zh-Hans/iphone-5.png" width="19%" alt="发现 Rex 服务器">
  <img src="docs/screenshots/zh-Hans/iphone-1.png" width="19%" alt="主机、会话与标签页列表">
  <img src="docs/screenshots/zh-Hans/iphone-2.png" width="19%" alt="终端与键栏">
  <img src="docs/screenshots/zh-Hans/iphone-3.png" width="19%" alt="语音输入">
  <img src="docs/screenshots/zh-Hans/iphone-4.png" width="19%" alt="改动页中的 diff">
</p>

## 简介

[Rex](https://www.superlogical.com/rex/docs/what-is-rex) 在 Mac 上保持终端会话持续运行。Trike 用于在 iPhone 或 iPad 上查看和操作这些会话，尤其是其中运行的编程 agent：查看进展、回应提问、检查代码改动。

Trike 的一项设计原则是不进入 agent 的上下文（context）。它只读取终端画面、发送按键，不在 Mac 或 agent 一侧安装任何组件，也不向 agent 提供 skill、工具或额外的指令。因此 agent 不会感知到 Trike 的存在，它的行为也不会因为 Trike 而改变。

## 系统要求与兼容性

截至 2026 年 12 月，Rex 官方的 iOS 应用要求 iOS 26 或更高版本。Trike 支持 **iOS 18 及以上版本**，因此尚未升级或无法升级到 iOS 26 的 iPhone 和 iPad 也可以使用 Rex。

使用 Trike 还需要：

- 一台安装了 Rex 的 Mac（已在 Rex 1.0，API revision 31 上测试；更新的版本预计也可使用，如遇问题欢迎反馈）；
- 一个 [Tailscale](https://tailscale.com) 账号。

## 主要功能

- **内置 Tailscale**：不占用系统 VPN，可与其他 VPN 同时使用；登录后自动发现你的 Rex。
- **查看改动**：在手机上阅读 agent 所做的 git 改动（只读）。
- **语音输入**：设备端识别，文字填入输入框，确认后发送。
- **点按路径**：点击终端输出中的文件路径，直接预览文件。
- **iPad 整窗分屏**：按 Mac 上的布局显示整个窗口。

此外还支持会话状态总览、终端键栏、文件浏览与附件、端口转发、剪贴板（OSC 52）、Siri 与 Spotlight，界面提供英语、简体中文、繁体中文、日语和韩语（译文由语言模型生成，欢迎指正）。

## 隐私

- 本项目以 MIT 许可证开源，应用的全部行为都可以在本仓库中查证。
- 不包含遥测、统计或账号系统，不向开发者发送任何数据。
- 只与用户自己的 Rex 服务器通信；为发现这些服务器，也会探测用户 tailnet 中属于本人的设备。启用内置 Tailscale 时，它会像其他 Tailscale 设备一样与 Tailscale 的协调服务器和中继服务器通信。
- 内置 Tailscale 的日志上传在编译时移除（`ts_omit_logtail`、`ts_omit_netlog`），不会向 `log.tailscale.com` 发送数据。
- 语音识别在设备上完成，音频不离开手机。
- 诊断信息（设置 → 诊断）仅保存在本地，其中的主机名和地址已隐藏；只有用户主动分享时才会离开设备。

## Mac 端设置

1. 在 [Tailscale 管理后台](https://login.tailscale.com/admin/dns) 的 DNS 页面开启 **HTTPS Certificates**。这是整个 tailnet 的一次性设置；开启后，设备名会出现在公开的证书透明度日志中。
2. 在 Rex.app 中打开 **Settings → Server → Tailscale**，开启 **Serve over Tailscale**，并保持 **Limit access to your Tailscale account** 处于勾选状态；按提示登录。完成后，tailnet 中会出现一台名为 `<Mac 名称>-rex` 的设备。

可选：在 Rex.app → Settings → General 中设置登录时打开 Rex，使 Mac 重启后服务器自动恢复。

## 使用方法

1. 打开 Trike。首次启动时的引导会说明上述两项设置，然后登录内置 Tailscale。请使用**与 Mac 相同的 Tailscale 账号**，因为 Rex 默认只允许其所有者连接。
2. Trike 会在你的设备中查找 Rex 并列出结果。选择你的 Mac，点击"添加"。
3. 点击标签页即可打开。可以用键盘和键栏输入，也可以点击 ✎ 打开输入框（支持多行、听写和各种输入法）；按住麦克风可以语音输入。
4. ⋯ 菜单中包含分屏、文件、改动以及标签页和会话的相关操作。

如果手机上已在使用 Tailscale App，也可以手动添加主机（设置 → 添加主机）：地址填写 `wss://<Mac 名称>-rex.<tailnet 名称>.ts.net`，连接方式选择"系统网络"。

## 从源码构建

需要 Xcode 26.3、[XcodeGen](https://github.com/yonaskolb/XcodeGen)，以及 Go（版本见 `Tailnet/go/go.mod`）和 gomobile（参见 [`Tailnet/README.md`](Tailnet/README.md)）。

```sh
git clone https://github.com/liuchengwucn/trike.git
cd trike
bash Tailnet/build.sh          # 生成 Tailnet/Tailnet.xcframework（内置 Tailscale；约 120 MB，不纳入版本管理）
cd App && xcodegen generate    # 增删文件后需要重新运行
open Trike.xcodeproj
```

在模拟器上构建无需签名。安装到设备时，需要新建 `App/Signing.local.xcconfig`（不纳入版本管理），并写入你的 team ID：

```
DEVELOPMENT_TEAM = ABCDE12345
```

如果你的 team 无法使用 bundle ID `com.liuchengwu.trike`，请修改 `App/project.yml` 中的 `PRODUCT_BUNDLE_IDENTIFIER`。

测试：

- `cd TrikeKit && swift test`：协议和会话逻辑，CI 中也会运行；
- `cd Tailnet/go && go test ./...`；
- `python3 tools/check-strings.py`：检查每种语言的每条字符串。

`TrikeKit` 还包含 `trike-cli`，这是一个在 Mac 上针对本机 Rex 测试协议的命令行工具（经由 `tools/rex-relay.py` 连接）。

设计规范见 [`docs/design.md`](docs/design.md)。问题与建议请提交至 [Issues](../../issues)。

## 许可证

本项目采用 [MIT](LICENSE) 许可证。Trike 包含 Ghostty、Tailscale 等开源代码，其许可证见应用内的 设置 → 致谢，以及 [`App/Trike/Licenses/LICENSES.md`](App/Trike/Licenses/LICENSES.md)。

Trike 是独立项目，与 Rex 的开发商 Superlogical 没有关联，也未获得其认可或赞助。文中提及 "Rex" 仅用于说明 Trike 所连接的服务。
