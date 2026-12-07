<p align="center">
  <img src="images/icon.png" width="128" height="128" alt="Waygate 图标" />
</p>

<h1 align="center">Waygate</h1>

<p align="center">
  <strong>将你的 Mac 变成局域网内任何设备的智能 VPN 与网络网关。</strong>
</p>

<p align="center">
  <a href="../README.md">English</a> · <strong>简体中文</strong> · <a href="README.ja.md">日本語</a> · <a href="README.ru.md">Русский</a>
</p>

---

**Waygate** 是一款轻量级原生 macOS 应用，基于系统内置的 `pf` 防火墙和 NAT，将 Mac 当前的网络连接（包括已开启的 VPN 和隧道）共享给同一局域网中的其他设备。

无需在每台设备上安装 VPN 客户端，也无需刷写路由器固件，几秒钟内即可让 **iPhone、iPad、Apple TV、PS5、Xbox、Android、Windows 或 Linux 电脑** 通过你的 Mac 访问网络。

<p align="center">
  <img src="images/overview-dark.png" width="840" alt="Waygate 主界面 — 活跃 VPN 网关与 Mac 网络列表" />
</p>

## 为什么做 Waygate？

我平时在家里同时使用一台 Mac 和几台 Linux 电脑，Mac 上运行着多个 VPN。我不想在每台 Linux 机器上都安装、维护或残留各种 VPN 客户端——把 VPN 集中在 Mac 上、让其他机器直接走 Mac 转发要干净得多。另外在东亚旅行时，我也经常遇到同样的需求：想临时把 Mac 的 VPN 共享给同一 Wi-Fi 下的手机、平板、电视或其他设备，又不想动路由器或装多余的软件。Waygate 用一个原生 macOS 应用同时解决了这两个场景。

## 核心功能

- **支持局域网中的任何设备** — iPhone、iPad、Android、Windows、Apple TV、PS5、Xbox 与 Linux，内置一键复制的网关参数和分平台设置指南。
- **按设备独立分流** — 设备可默认“与 Mac 相同”，也可单独指定允许使用的 VPN、隧道或物理网络接口（`pf route-to` + NAT）。
- **默认阻断（Kill-Switch）** — 当 VPN 断开时自动阻断托管设备的公网访问，防止流量走运营商直连泄露。
- **Linux 一键自动配置与回滚** — 通过 SSH 自动配置 NetworkManager，自带 180 秒失联自动回滚保护与一键打开 SSH 终端按钮。
- **菜单栏后台运行** — 关闭窗口后自动驻留系统菜单栏，随时一键开关单个或全部设备。
- **零永久系统残留** — 不安装开机常驻守护进程，不修改 `sudoers` 或 `/etc/pf.conf`，退出应用时自动清理 `pf` 规则并恢复系统设置。
- **内置 4 种界面语言** — 纯 SwiftUI 原生界面（支持 macOS Liquid Glass），零第三方依赖，支持免重启实时切换 **English / Русский / 简体中文 / 日本語**。

## 界面预览

<table>
  <tr>
    <td align="center" width="66%">
      <img src="images/device-routing-dark.png" alt="按设备独立分流与 Kill-Switch 设置" />
      <br />
      <sub><strong>按设备独立分流与 Kill-Switch</strong> — 勾选允许使用的 VPN、查看出口 IP、一键打开 SSH 终端</sub>
    </td>
    <td align="center" width="34%">
      <img src="images/menubar-dark.png" width="260" alt="Waygate 菜单栏快捷弹窗" />
      <br />
      <sub><strong>菜单栏后台模式</strong> — 常驻顶部状态栏，随时一键切换设备</sub>
    </td>
  </tr>
</table>

## 下载与安装

### 方式一：下载预编译 DMG（Universal — Apple Silicon 与 Intel 通用）

1. 在 [**Releases**](https://github.com/blitzederich/waygate/releases) 下载最新的 `Waygate-*.dmg`。
2. 将 **Waygate.app** 拖入 **应用程序（Applications）**。
3. **首次打开（未公证的 Beta 构建）：** 目前 Beta 版使用 ad-hoc 签名，首次打开前请在终端执行一次以下命令以移除隔离属性：

   ```bash
   xattr -cr /Applications/Waygate.app
   ```

   之后即可正常打开 **Waygate**。

### 方式二：从源码构建

需要 macOS 13+ 及 Xcode / Swift 命令行工具：

```bash
git clone https://github.com/blitzederich/waygate.git
cd waygate
./build.sh --install
open ~/Applications/Waygate.app
```

## 安全与隐私

- **完全本地运行、零遥测** — 无账号、无数据上报。
- **临时 root 辅助进程** — 启动前校验 `gateway-core.sh` 的 SHA-256，使用临时 `launchd` 任务监视应用 PID，应用退出或崩溃时自动撤销规则。
- **绝不保存密码** — Linux 配置时输入的 SSH/sudo 密码仅驻留内存，不写入磁盘或日志。

完整架构与 `pf` 规则说明见 [ARCHITECTURE.md](ARCHITECTURE.md)。

## 反馈与贡献

如果您在使用中遇到了 Bug、特定 VPN 或设备的兼容性问题、不够自然的翻译，或者有任何想法与建议，都非常欢迎通过 [Issue](https://github.com/blitzederich/waygate/issues) 告知或提交 Pull Request。衷心感谢每一份反馈与帮助——希望我们能一起把 Waygate 打磨成对大家都真正好用、贴心的工具。

## 许可证

[MIT](../LICENSE)
