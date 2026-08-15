<p align="center">
  <a href="README.md">English</a> ·
  <a href="README.zh-CN.md">简体中文</a>
</p>

<h1 align="center">dsh-remote</h1>

<p align="center"><strong>把 DeepSeek Harness 变成扫码即用的网址 —— 不用 App、不用 VPN、不开公网端口。</strong></p>

<p align="center">
  <a href="https://github.com/hadan8977/dsh-remote/stargazers"><img src="https://img.shields.io/github/stars/hadan8977/dsh-remote?style=flat&logo=github" alt="GitHub stars"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/hadan8977/dsh-remote?style=flat" alt="License"></a>
  <a href="https://github.com/topics/dsh-plugin"><img src="https://img.shields.io/badge/dsh--plugin-ecosystem-5c4ee5" alt="dsh-plugin"></a>
  <img src="https://img.shields.io/badge/platform-Linux%20%7C%20macOS%20%7C%20Windows-blue" alt="Platform">
  <a href="CONTRIBUTING.md"><img src="https://img.shields.io/badge/PRs-welcome-brightgreen" alt="PRs welcome"></a>
</p>

dsh-remote 给 DeepSeek Harness 加了一层扫码配对网关和一条只出不进的 Cloudflare 隧道。任何设备——
iPhone、iPad、安卓、Mac、Windows、ChromeOS——浏览器直达，并支持"添加到主屏幕"变成类 App（PWA）。
配对体验对标 Paseo relay：配一次，长期免登录。

> **这是什么？** dsh-remote 是 DeepSeek Harness 的**独立配套应用**，本身不是一个 DSH 插件。
> 它安装在 DSH *旁边*（网关 + 隧道 + 看门狗 + 运维 CLI），并自带一个 DSH 插件
> [`dsh-remote-plugin`](plugin/)，负责把任务通知推送到你的手机。

- **零安装客户端**：相机扫码自动配对直接进入 DSH；PWA 添加到主屏幕后一年免登录。
- **扫码配对**：一次性 8 位配对码（10 分钟过期、单次使用、失败限流）。
- **零公网端口**：cloudflared 只出不进，主机不监听公网、不碰路由器。
- **安全闭环**：HMAC 签名会话、设备级吊销、审计日志、Host 强制回环，详见 [SECURITY.md](SECURITY.md)。
- **一条命令部署**：安装、守护、心跳看门狗、日志轮转、运维 CLI——Linux / macOS / Windows 一视同仁。

```
┌─ 主机（Linux / macOS / Windows，谁当主机都可以）────────────┐
│  dsh-web         DSH，只监听 127.0.0.1:3080               │
│  dsh-gateway     安全网关 127.0.0.1:8080：                │
│                    扫码配对 / HMAC 会话 / 限流 / 吊销      │
│  dsh-tunnel      cloudflared 主动外连 → HTTPS 隧道网址    │
│  看门狗          每 5 分钟心跳检查（全平台）               │
└───────────────────────────────────────────────────────────┘
        ▲ 出站 HTTPS（Cloudflare 隧道）
   ┌────┴──────────────┬──────────────────┐
   │ iPhone / iPad / 安卓 │ Mac / Windows / Linux │
   │ 相机扫码 = 零输入     │ 浏览器 + 配对码        │  ← 全部零安装
   └───────────────────┴──────────────────────┘
```

## 快速开始

### Linux（Ubuntu 20.04+ / Debian）

```bash
curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/server/install.sh -o install.sh && sudo bash install.sh --api-key sk-你的key
```

systemd 守护 + 5 分钟心跳看门狗 + 日志轮转 + `dsh-remote` 运维命令。`--api-key` 安装时即配置并验证
（不传则交互询问，`--no-api-key` 跳过）。

### macOS

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/hadan8977/dsh-remote/main/host/macos/install-macos.sh)
```

需要 [Homebrew](https://brew.sh)。launchd 守护（KeepAlive 自动重启）+ 5 分钟看门狗 + 同一套
`sudo dsh-remote` 运维命令。功能与 Linux 一致。

### Windows

```powershell
Set-ExecutionPolicy -Scope Process Bypass
Invoke-WebRequest https://raw.githubusercontent.com/hadan8977/dsh-remote/main/host/windows/install-windows.ps1 -OutFile install-windows.ps1
.\install-windows.ps1
```

在**管理员** PowerShell 中运行。任务计划守护（失败自动重启）+ 5 分钟看门狗 + `dsh-remote.ps1`
运维命令（支持二维码）。功能与 Linux 一致。

三个平台都是完整主机——任何一个都可以服务其余设备。

## 使用流程

```
首次部署（主机）:   安装脚本 → 终端出现配对码 + 网址

手机（仅一次）:     相机扫码 → 自动配对 → 直接进入 DSH → "添加到主屏幕"
电脑（仅一次）:     打开网址 → 输入 8 位配对码 → 安装 PWA / 收藏

之后每天:           点主屏图标 —— 直接对话，免登录（1 年）

新设备:             sudo dsh-remote pair        （Windows: dsh-remote.ps1 pair）
丢手机:             sudo dsh-remote revoke      （Windows: dsh-remote.ps1 revoke）
```

**配对有两种方式，不依赖相机：**

- **扫码** —— 手机相机扫描 `dsh-remote pair` 打印的二维码。
- **复制粘贴** —— 把邀请链接（或 8 位配对码）发给新设备：在任何浏览器里打开链接即自动配对，
  或在配对页手动输入配对码。设备管理页（`/devices`）有一键**复制邀请链接**按钮。

## 客户端设备

| 设备 | 方式 | 类 App 化 |
|---|---|---|
| iOS / iPadOS | Safari / 相机扫码自动配对 | 分享菜单 → 添加到主屏幕（standalone 全屏） |
| 安卓 | Chrome 扫码自动配对 | 菜单 → 添加到主屏幕 |
| macOS | Safari / Chrome | Safari「文件 → 添加到程序坞」或 Chrome 安装 |
| Windows | Edge / Chrome | 地址栏"安装应用" |
| Linux / 其他 | 任意现代浏览器 | 同上 |

## 文档

- **[安全与威胁模型](SECURITY.md)** — 配对、会话、审计、诚实边界、漏洞上报。
- **[运维与维护](docs/operations.md)** — CLI 参考、更新与回滚、固定网址、故障排查、插件与远程访问 FAQ。
- **[从其他工具迁移](docs/migration/from-others.md)** — Claude Code、Codex、Kimi Code、
  OpenCode/Cursor 及通用指南。
- **[贡献指南](CONTRIBUTING.md)** · **[行为准则](CODE_OF_CONDUCT.md)**

## 同类项目

| 项目 | 覆盖 |
|---|---|
| [dsh-web-auth](https://github.com/kitty-eu-org/dsh-web-auth) | 密码登录门（fork 官方 webserver + 插件） |
| [dsh-passwords](https://github.com/slywalker2006/dsh-passwords) / [dsh-webui-auth](https://github.com/Yuuz12/dsh-webui-auth) | Web UI 认证网关 |
| [dsh-remote-access-web](https://github.com/wikkd/dsh-remote-access-web) | frp 反向隧道公网访问 |
| [dsh-lan-access](https://github.com/Leon0555/dsh-lan-access) | 局域网绑定 + randomUUID polyfill |
| [dsh-backup](https://github.com/xiaoyuyu6420/dsh-backup) / [dsh-updater-ui](https://github.com/xingyingyuzhui/dsh-updater-ui) | 备份 / 更新 |
| [Paseo](https://paseo.sh) | 通用 Agent 遥控平台；本项目把它的 relay 配对体验带到了 DSH |

## License

[MIT](LICENSE)
