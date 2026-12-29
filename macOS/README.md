[English](README.en.md) · **简体中文**

# JK Bridge for Mac

此目录是 JK Bridge 的原生 macOS 客户端。使用 SwiftUI、系统 OpenSSH 和已有的 Tailscale 网络。配对时使用仓库中的 [Linux 一次性助手](../scripts/jkbridge-linux.py)，与 Windows 版本使用相同的 [V1 协议](../docs/PAIRING_PROTOCOL.md)。

## 下载安装

**[下载 JK Bridge for Mac 1.0.1 通用 ZIP](https://github.com/Mathjk/jk-bridge/releases/download/1.0.1-macos.1/JKBridge-macOS-1.0.1-universal.zip)** · [SHA-256 校验文件](https://github.com/Mathjk/jk-bridge/releases/download/1.0.1-macos.1/JKBridge-macOS-1.0.1-universal.zip.sha256) · [发布说明](https://github.com/Mathjk/jk-bridge/releases/tag/1.0.1-macos.1)

支持 macOS 14 及以上版本，适用于 Apple 芯片和 Intel，界面为简体中文。使用预编译版本无需安装 Xcode 或 .NET。

1. 将 ZIP 和校验文件保存到同一目录。若使用默认下载目录，在终端运行下方命令，确认结果为 `OK`。若校验失败，请停止安装。

   ```bash
   cd ~/Downloads
   shasum -a 256 -c JKBridge-macOS-1.0.1-universal.zip.sha256
   ```

2. 解压 ZIP，将 **JK Bridge.app** 拖入“应用程序”，然后打开它。
3. 首次打开时，macOS 可能提示无法验证开发者。此预发布版采用临时签名，未经 Apple 公证。确认来源可信、校验通过后，可按照 [Apple 的安全说明](https://support.apple.com/zh-cn/102445) 在“系统设置 → 隐私与安全性”中查看该应用的打开选项。若系统报告恶意软件或文件损坏，请勿继续。

[继续配对 Linux 设备](#首次使用)

**从旧版升级**时，请先在菜单栏退出 JK Bridge，然后用解压后的应用替换旧版。保留原有配对和服务设置，无需在 Linux 上重新运行配对命令。

## 从源码安装

如需自行构建，请安装带 Swift 5.10 或更新编译器的 Xcode 或 Command Line Tools，然后在终端运行以下命令。如果已有完整仓库，直接从仓库根目录执行最后三行即可。

```bash
git clone https://github.com/Mathjk/jk-bridge.git
cd jk-bridge
cd macOS
./Packaging/build.sh --universal
open "dist/JK Bridge.app"
```

构建脚本会读取仓库中的 Linux 脚本、原版图标和许可证，请保留完整的仓库目录。输出的 `dist/JK Bridge.app` 可拖入“应用程序”。`dist/` 还包含适用于 Apple 芯片与 Intel 的通用 ZIP 和 SHA-256 校验文件。应用使用临时签名，未经过 Apple 公证。

## 首次使用

1. 确认 Mac 和 Linux 的 Tailscale 都已登录同一网络且互相可达。Mac 客户端支持 [Tailscale 应用](https://tailscale.com/download/mac) 和常见 Homebrew 安装位置。Linux 须有 Python 3.9 以上版本、OpenSSH 服务、Ed25519 主机密钥以及已在回环地址运行的网页。
2. 在“全部服务”调整服务名、Mac 端口、Linux 端口和打开路径。有 Windows 配置时，可在“设置 → 服务迁移”导入 Windows 客户端导出的 V1 服务列表。确认前检查所有变更。服务列表不包含主机身份或端口授权，每台 Mac 都要单独配对。
3. 点“配对设备 → 复制配对命令”，用 Linux **普通用户** 在终端粘贴运行，保持窗口打开。命令内含带 SHA-256 校验的离线脚本，无需在 Linux 下载文件。原脚本提示中的 Windows 也适用于 Mac。
4. 只勾选需要的服务，将完整的 `jkbridge://` 配对码直接粘贴到 Mac 客户端，点击“配对并连接”。默认十分钟内有效且限一次。不要把配对码发给别人。
5. 连接后点“打开”，或双击服务。点亮星标后，还能从菜单栏的链环图标打开。关闭窗口会保留隧道，退出应用会关闭它。

## 自动连接（从 1.0.1 开始）

从访达、程序坞或登录项启动 JK Bridge 时，应用会使用 [Tailscale 命令行模式](https://tailscale.com/docs/reference/tailscale-cli?tab=macos) 检查网络。已经配对的 Mac 升级后无需重新配对。

- **启动时自动连接**会在 Tailscale 就绪后为已授权的 Linux 服务建立 SSH 隧道。需要随系统登录启动应用时，另行开启“登录 Mac 时启动”。
- **网络恢复后自动重连**会在 Tailscale 尚未就绪、状态暂时不可读或 Linux 离线时重试。点击侧栏的网络状态可以立即重试。网络身份或 SSH 主机公钥不匹配时会停止连接。
- **连接时自动接通 Tailscale** 默认关闭。开启后，仅在启动自动连接或手动点击“连接设备”时，如果 Tailscale 已停止且能够确认已登录原网络，JK Bridge 会尝试一次 `tailscale up`。后台重试和唤醒不会主动接通已断开的 Tailscale。首次登录、换账号和设备审批请在 Tailscale 中完成。

## 理解服务地址

以 Overleaf 为例，Linux 端口是 80，打开路径为 `/project`。Mac 端口默认为 8080，浏览器打开的是 `http://127.0.0.1:8080/project`。如果首次启动时该端口已被占用，示例会优先选用附近可用的端口。请以窗口显示的网址为准。

- 改 Mac 端口和网址路径无需重新授权。启用新的 Linux 目标端口时，请重新配对。关闭某个已有服务会停止转发，若要同步收紧 Linux 端白名单也需重新配对。
- 已保存的端口发生冲突时，可在服务菜单选择“自动更换为可用端口”或手动编辑。应用不会结束占用端口的程序。一个 SSH 进程承担全部选中转发，任何转发建立失败时整条连接会停止。
- “本机服务 → 发现服务”只检查现有的 IPv4、IPv6 回环监听，跳过已分配端口。已确认的网页可直接添加。仅 TCP 监听不是已确认的网页。移除本机条目不会结束原服务。
- HTTP 检查使用 HEAD，JSON 检查要求 GET 返回布尔值 `ok=true`。自签名 HTTPS 可用 TCP 检查，它只证明本机端口接受连接。隧道建立后，即使网页健康检查异常，仍可以打开浏览器查看。
- “连接日志”仅在内存保留本次运行最近 200 条事件。遇到主机密钥变化，先通过可信渠道核实 Linux 设备，再选择“设备配对 → 重新配对”。

## 可选的 Linux 服务控制

普通网页转发无需部署守护进程。如果 Linux 已配置 [jkbridge-ctl](../scripts/jkbridge-ctl.py)，可在“添加服务 → 配置 Linux 服务控制”中添加默认 8890 端口，再重新配对。

连接后，从服务的“…”菜单进入“管理 Linux 服务”。输入控制令牌即可查看状态、读取最近 100 行日志或确认重启。目标服务标识需与 Linux 守护进程的允许列表一致。新建服务时可在“服务控制”中设置标识。若网页服务已有自己的重启接口，也能配置相对路径和对应隧道端口，发送单次 POST 请求。

控制令牌仅在点击“钥匙串 → 保存当前令牌”时写入本机钥匙串。令牌和 Linux 日志不会写入服务列表。更换设备前可从同一菜单移除令牌。服务导出会保留网址和自定义路径，分享前请确认其中没有敏感参数。

## 数据与撤销

应用数据保存在 `~/Library/Application Support/JKBridge/`。设备配置与上次有效备份保存在该目录，SSH 专用密钥和已固定的主机公钥存放于 `ssh/`。不要把整个目录复制到另一台机器。连接前会重新查询 MagicDNS 对应的在线设备，并核对客户端指纹和授权端口。

请在“设备配对 → 密钥与撤销授权”复制撤销命令，断开连接后在原 Linux 账户运行，再选择“移除配对”。仅移除本机记录时，Linux 授权仍存在，本机保留专用密钥和服务列表。Mac 丢失时，可在 Linux 运行助手的 `status` 子命令找到指纹，再按[安全说明](../docs/SECURITY.md)撤销。

## 开发与验证

在仓库根目录运行以下命令，执行测试并生成本机调试包。项目不依赖外部 Swift 包。

```bash
cd macOS
./Packaging/test.sh
./Packaging/build.sh --debug
open "dist/JK Bridge.app"
```

- `./Packaging/build.sh --debug` 构建本机调试包，省略参数则构建本机正式包。通用包分别编译两种架构，再合并、签名、验证并生成 ZIP 和 SHA-256 校验文件。
- `./Packaging/test.sh` 在完整 Xcode 下执行 SwiftPM 测试。在仅有命令行工具的环境里，它会在临时目录编译同一套测试和最小断言模块。
- GUI 和监管进程分开打包。请从生成的应用包运行，以便加载配对脚本、图标和监管程序。打包工具使用仓库原始 SVG 图标与 MIT 许可证。
- Mac 客户端支持导入 V1 服务列表，暂不支持旧版本完整配置迁移或应用内更新。发布前请在目标机实测配对、断网恢复、睡眠唤醒和系统权限，并按需添加 Developer ID 签名与公证。
