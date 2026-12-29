**English** · [简体中文](README.md)

# JK Bridge for Mac

This native SwiftUI client uses system OpenSSH and Tailscale to open Linux services on your Mac. It shares the [one-time Linux helper](../scripts/jkbridge-linux.py) and [V1 pairing protocol](../docs/PAIRING_PROTOCOL.md) with the Windows client. The Mac interface is currently in Simplified Chinese.

## Download and install

**[Download JK Bridge for Mac 1.0.1 (universal ZIP)](https://github.com/Mathjk/jk-bridge/releases/download/1.0.1-macos.1/JKBridge-macOS-1.0.1-universal.zip)** · [SHA-256 checksum](https://github.com/Mathjk/jk-bridge/releases/download/1.0.1-macos.1/JKBridge-macOS-1.0.1-universal.zip.sha256) · [Release notes](https://github.com/Mathjk/jk-bridge/releases/tag/1.0.1-macos.1)

One download supports Apple silicon and Intel Macs running macOS 14 or later. The prebuilt app does not require Xcode or .NET.

1. Save the ZIP and checksum file in the same folder. If you use the default Downloads folder, run the command below in Terminal. Check for `OK` before installing.

   ```bash
   cd ~/Downloads
   shasum -a 256 -c JKBridge-macOS-1.0.1-universal.zip.sha256
   ```

2. Extract the ZIP and drag **JK Bridge.app** into Applications. Open it from there.
3. This preview uses an ad hoc signature and has no Apple notarization. If macOS cannot verify the developer, confirm the source and checksum before reviewing the app’s options in **System Settings → Privacy & Security**. Follow [Apple’s guidance](https://support.apple.com/en-us/102445). Stop if the file is damaged or macOS reports malware.

[Continue to pairing](#pair-a-linux-device)

**Upgrading from a previous version?** Quit JK Bridge from the menu bar and replace the old app with the extracted copy. Your pairing and service settings carry over without running the Linux helper again.

## Build and install

Use macOS 14 or later with Xcode or Apple Command Line Tools including Swift 5.10 or newer. The build reads the Linux helper, icon, and license from the full repository. If you already have a checkout, start at the repository root with `cd macOS`.

```bash
git clone https://github.com/Mathjk/jk-bridge.git
cd jk-bridge
cd macOS
./Packaging/build.sh --universal
open "dist/JK Bridge.app"
```

You can drag `dist/JK Bridge.app` into Applications. The script also creates a universal ZIP for Apple silicon and Intel and a SHA-256 checksum file in `dist/`. The app uses an ad hoc signature and has no Apple notarization.

## Pair a Linux device

1. Sign in to [Tailscale on the Mac](https://tailscale.com/download/mac) and on Linux. Both devices must be online and able to reach one another on the same tailnet. Linux needs Python 3.9+, an OpenSSH server with an Ed25519 host key, and a web app listening on loopback.
2. Check the ports and launch paths in **全部服务** (All Services). To reuse services from Windows, export a V1 service profile on Windows, then use **设置 → 服务迁移** (Settings → Service migration) on the Mac. Review the changes before replacing your Linux service list. Each device pairs separately with its own key.
3. Choose **配对设备 → 复制配对命令** (Pair Device → Copy pairing command). Run the command in a Linux terminal as a regular user. It carries the helper and verifies its SHA-256 digest offline. Keep the terminal open.
4. Select only the services you need. Paste the whole `jkbridge://` code into the Mac app and choose **配对并连接** (Pair and connect). The Linux prompt may mention Windows. The same code format works on the Mac. Codes expire after ten minutes by default and work once.
5. Choose **打开** (Open) or double-click a service. Star a service to open it from the menu bar. Closing the window keeps the connection running. Quitting the app stops the tunnel.

## Automatic connections (from 1.0.1)

When launched from Finder, the Dock, or a login item, JK Bridge checks the network in [Tailscale CLI mode](https://tailscale.com/docs/reference/tailscale-cli?tab=macos). Existing pairings carry over.

- **启动时自动连接** opens the SSH tunnel for authorized Linux services once Tailscale is ready. To also launch the app at login, enable **登录 Mac 时启动** separately.
- **网络恢复后自动重连** retries while Tailscale is starting, its status is temporarily unreadable, or the Linux host is offline. Click the network status in the sidebar to retry immediately. A different network or a changed SSH host key stops the connection.
- **连接时自动接通 Tailscale** is off by default. If enabled, automatic startup or a click on **连接设备** can run `tailscale up` once for a stopped, signed-in network that matches the pairing. Background retries and wake events leave a stopped network alone. Use Tailscale to sign in, switch accounts, or approve a device.

## Ports, diagnostics, and recovery

The Overleaf example forwards Mac port 8080 to Linux port 80 and opens `http://127.0.0.1:8080/project`. First launch may choose a different Mac port for a sample service if its default is taken. Use the URL shown in the window.

- Change a Mac port or launch path without pairing again. Pair again after enabling a new Linux destination port, or to remove grants you no longer use.
- A single SSH process carries the selected routes. If a saved port is busy, choose **自动更换为可用端口** in its menu to select a free port, or edit the route. The app leaves the existing process running.
- **本机服务 → 发现服务** checks existing loopback listeners on the Mac. Local entries stay separate from Linux forwarding and authorization.
- HTTP health checks use HEAD. JSON checks expect a GET response with a Boolean `ok` set to true. A TCP check confirms only that the local port accepts connections.
- **连接日志** holds up to 200 events from the current session in memory. If the host key changes, verify the Linux machine independently before pairing again.

## Optional service controls

If Linux already runs [jkbridge-ctl](../scripts/jkbridge-ctl.py), choose **添加服务 → 配置 Linux 服务控制** to add its tunnel, normally on port 8890. Pair again to authorize the new port. Service IDs must match the daemon's allowed targets.

Open **管理 Linux 服务** from a service menu and supply the control token to read status, view the latest 100 log lines, or confirm a restart. Services with their own restart API can use a custom path and forwarded port. The app writes a token to Keychain only when you choose **钥匙串 → 保存当前令牌**. Remove saved tokens from the same menu before retiring a device. Check URLs and paths for sensitive parameters before sharing an exported service profile.

## Storage and revocation

The app stores settings, a backup, and a dedicated SSH key under `~/Library/Application Support/JKBridge/`. Keep that folder private. To revoke a Mac, copy the removal command under **设备配对 → 密钥与撤销授权**, disconnect, and run the command under the original Linux account. Then choose **移除配对** on the Mac. Forgetting a pairing locally leaves the Linux grant in place and retains the Mac key and service list. For a lost Mac, use the Linux helper's `status` and `remove` commands.

## Test and debug

Run these commands from the repository root.

```bash
cd macOS
./Packaging/test.sh
./Packaging/build.sh --debug
open "dist/JK Bridge.app"
```

The test script uses XCTest when available and compiles the same test sources with a small assertion module on Command Line Tools installations. Run the packaged app to include the SSH supervisor and embedded helper. The Mac client currently supports V1 service profiles and manual upgrades. Before distribution, verify pairing, sleep, reconnect, and permissions on target hardware and arrange Developer ID signing and notarization as needed.
