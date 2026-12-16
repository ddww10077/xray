# Xray VLESS + REALITY 一键安装与管理脚本

使用一个脚本，即可在 Linux VPS 上安装和管理 VLESS + REALITY 服务端，并可选择 **TCP + XTLS Vision** 或 **XHTTP** 传输方式。无需域名和 TLS 证书，通常几分钟内即可完成部署。另提供 Docker 专用脚本，可在没有 systemd 的容器环境中运行。

## 快速开始

在 Linux VPS 上执行：

```bash
wget https://raw.githubusercontent.com/ddww10077/xray/main/xray-install.sh && sudo bash xray-install.sh
```

后续需要管理客户端或服务时，重新执行：

```bash
sudo bash xray-install.sh
```

脚本检测到 Xray 已安装后，会进入中文管理菜单，不会直接覆盖现有配置。

### Docker 容器安装（无需 systemd）

如果需要在 Docker 容器中运行，请使用 `xray-install-docker.sh`。支持 Debian/Ubuntu、Fedora、Alpine、Arch 等镜像。请以 root 身份运行，并确保容器内已安装 bash：

```bash
wget https://raw.githubusercontent.com/ddww10077/xray/main/xray-install-docker.sh && bash xray-install-docker.sh
```

Docker 版与主机版的主要区别：

- Xray 以后台进程方式运行，日志保存在 `/var/log/xray.log`。
- 不创建 systemd 服务、不创建专用系统用户，也不会配置 BBR。
- 需要映射容器的 443 端口，例如：`docker run -p 443:443 ...`。
- 自动检测可用的容器启动方式，以实现容器重启后的自动启动：
  - 如果容器内运行 cron 守护进程，则每分钟检查一次；容器重启或 Xray 意外退出后均可自动恢复。
  - 否则尝试使用 OpenRC（`/etc/local.d`）或 `/etc/rc.local` 在容器启动时运行 Xray。
  - 如果以上方式均不可用，可将服务商提供的容器启动命令设置为 `/usr/local/bin/xray-autostart`，或通过脚本菜单中的“启动 / 重启 Xray”启动服务。

## 脚本功能

### 首次运行：交互式安装

- 固定安装 Xray-core **v26.7.28**，不自动追踪或升级到最新版，并自动识别服务器 CPU 架构。
- 自动检测服务器公网 IP，也可以自行输入域名作为连接地址。
- 自动生成 REALITY 密钥对、UUID 和 Short ID。
- 支持选择传输方式：
  - **TCP + XTLS Vision**：默认方式，客户端兼容性较好。
  - **XHTTP**：适用于支持该传输方式的客户端，具体说明见下文。
- 检测输入的 SNI 原始域名是否支持 TLS 1.3 和 HTTP/2。遇到跨域 HTTP 跳转时仅显示提示，不会直接判定 SNI 不可用，也不会自动将 SNI 替换为跳转目标；检测出现警告时，可以由用户确认是否继续使用原始 SNI。
- 支持选择 DNS：Google、Cloudflare、Quad9、AdGuard、OpenDNS。
- 配置 Xray 服务，默认监听 443 端口，并设置开机启动。
- 校验配置文件，并检查 Xray 是否成功启动；启动失败时显示相关日志。
- 阻止客户端访问服务器本机地址和内网地址，降低访问内部服务及云平台元数据服务的风险，详情见下文。
- 主机版尝试启用 TCP BBR，并写入持久化配置，使其在系统重启后继续生效（需要系统内核支持）。
- 安装完成后显示 VLESS 分享链接和二维码。

### 再次运行：查看状态与管理服务

Xray 安装完成后，再次执行脚本即可进入中文管理菜单。菜单包含以下功能：

```text
Xray VLESS + REALITY 已安装。
请选择操作：
   1) 添加客户端
   2) 删除客户端
   3) 查看已搭建的 VLESS 节点链接 / 二维码
   4) 启动 / 重启 Xray
   5) 卸载 Xray
   6) 退出
```

菜单会显示服务运行状态、开机自启状态、Xray 版本、连接地址、SNI、传输方式、客户端数量和日志查看方式。

**查看已搭建的 VLESS 节点链接 / 二维码：** 脚本会读取现有服务端配置，为已配置的客户端生成对应分享链接；如果系统已安装 `qrencode`，还会显示二维码。该操作只读取现有配置，不会修改节点参数，也不会重启 Xray。支持 TCP + Vision 和 XHTTP 传输方式。

如果开机自启曾被关闭，脚本会尝试重新启用。添加或删除客户端时，会先校验新配置，再替换正在使用的配置。

**卸载 Xray：** 主机版卸载操作会删除 Xray 程序、配置文件、systemd 服务及脚本配置的 BBR 设置。

## 系统要求

- Linux VPS（Debian、Ubuntu、CentOS、Fedora、Arch 等）。
- Root 权限。
- 服务器防火墙和服务商安全组需放行 443 端口（或你实际配置的端口）。

脚本会自动安装所需依赖。

## 工作原理

REALITY 是 Xray 项目提供的一种安全传输机制。它让代理连接表现得更接近访问真实 HTTPS 网站的连接。与传统 TLS 代理不同，REALITY 服务端不需要申请和配置 TLS 证书，也不要求你拥有自己的域名；只需要一台具有公网 IP 的 VPS。

REALITY 上层可使用 TCP + XTLS Vision 或 XHTTP 传输数据。

本项目固定使用 Xray-core **v26.7.28**，并在 REALITY 服务端配置中设置 `minClientVer: 1.0.0`。脚本不会自动将 Xray 升级到其他版本。

### 如何选择 SNI 域名

SNI 应选择合适的 HTTPS 站点，建议支持 TLS 1.3；脚本也会检测 HTTP/2。

安装程序检测你输入的原始 SNI，不跟随 HTTP 跳转。如果该域名跳转到另一个域名，脚本会将其作为提示信息显示，而不是直接判定检测失败。TLS 或 HTTP/2 检测出现警告时，你可以选择是否继续使用原始 SNI；脚本不会擅自将其替换为跳转后的域名。

建议优先选择与 VPS 所在网络环境相匹配、连接稳定的站点。不要仅凭域名知名度选择 SNI：如果 VPS 的 IP 与所使用的知名网站网络特征不匹配，反而可能更容易被识别。

预检测通过也不代表 REALITY 一定能够成功连接。安装后仍应使用客户端实际测试节点。

## 传输方式：TCP + Vision 或 XHTTP

| 对比项目 | TCP + XTLS Vision | XHTTP |
|---|---|---|
| 客户端支持 | 主流客户端普遍支持 | 需要较新版本的 Xray-core，详见[客户端软件](#客户端软件) |
| 连接表现 | 一条持续的 TLS 连接 | 使用 HTTP 请求，连接行为特征有所不同 |
| Flow | `xtls-rprx-vision` | 无（Vision 仅适用于 TCP） |

XHTTP 配置参考 [Project X 官方示例](https://github.com/XTLS/Xray-examples/tree/main/VLESS-XHTTP-Reality)：脚本只设置随机 `path`，`mode` 使用 `auto`（REALITY 场景下由客户端选择 `stream-one`），其他参数使用 Xray 默认值。

XHTTP 要求 Xray-core **v25.3.6 或更高版本**。使用 XHTTP 时，请勿在客户端中启用 Mux（mux.cool）。

传输方式在安装时选择。如需切换传输方式，需要重新安装；切换后客户端需要使用新生成的节点链接。

## 内网与私有地址访问限制

客户端只能通过服务器访问互联网，无法通过代理连接服务器自身及指定的内网、私有地址。脚本会配置规则拦截以下地址：

- `127.0.0.0/8`、`::1`：服务器本机服务，例如数据库、管理面板和监听在 localhost 的 API。
- `10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`100.64.0.0/10`、`fc00::/7`：服务商内网、局域网及 Docker 主机网络。
- `169.254.0.0/16`、`fe80::/10`：链路本地地址，包括云平台元数据服务地址 `169.254.169.254`。

该规则也覆盖解析到上述地址的主机名，例如 `localhost`、`/etc/hosts` 中的条目，以及指向 `127.0.0.1` 的公网域名。Xray 自身的 DNS 查询会直接路由，因此系统本地 DNS 解析仍可正常工作。

如确实需要允许客户端访问这些地址，可以编辑 `/etc/xray/config.json`，从 `routing.rules` 中移除以下拦截规则：

```json
{"outboundTag": "block"}
```

修改后重启 Xray。请谨慎调整，以免开放对服务器内部服务或云平台元数据的访问。

## 客户端软件

安装完成后，可将脚本生成的 VLESS 分享链接导入客户端，或扫描二维码添加节点。

下表所列客户端均支持 **TCP + XTLS Vision**。XHTTP 需要客户端基于较新版本的 Xray-core（v25.3.6 或更高版本）；通常基于 sing-box 内核的客户端不支持此处使用的 XHTTP。

| 平台 | 客户端 | XHTTP 支持情况 |
|---|---|---|
| iOS | [Shadowrocket](https://apps.apple.com/app/shadowrocket/id932747118)、[V2BOX](https://apps.apple.com/app/v2box-v2ray-client/id6446814690) | 请以客户端当前版本为准 |
| macOS | [Shadowrocket](https://apps.apple.com/app/shadowrocket/id932747118)、[V2BOX](https://apps.apple.com/app/v2box-v2ray-client/id6446814690) | 请以客户端当前版本为准 |
| Android | [v2rayNG](https://github.com/2dust/v2rayNG) | 支持（Xray-core） |
| Android | [NekoBox](https://github.com/MatsuriDayo/NekoBoxForAndroid) | 不支持（sing-box 内核） |
| Windows | [v2rayN](https://github.com/2dust/v2rayN) | 支持（Xray-core） |
| Linux | [v2rayA](https://github.com/v2rayA/v2rayA) | 支持，需使用 Xray-core |
| Linux | [Nekoray](https://github.com/Mahdi-zarei/nekoray)、[Hiddify](https://github.com/hiddify/hiddify-app) | 通常不支持（sing-box 内核） |

使用 XHTTP 时，请确保客户端中的 **Mux 保持关闭**。

## 文件路径

| 路径 | 说明 |
|---|---|
| `/usr/local/bin/xray` | Xray-core 可执行文件 |
| `/etc/xray/config.json` | 服务端配置文件 |
| `/etc/xray/public.key` | REALITY 公钥 |
| `/etc/xray/server.addr` | 用于生成客户端链接的服务器地址（IP 或域名） |
| `/etc/xray/vless-*.png` | 二维码图片 |
| `/etc/systemd/system/xray.service` | systemd 服务配置 |
| `/etc/sysctl.d/99-xray-bbr.conf` | TCP BBR 配置 |

注意：`/etc/xray/config.json` 中包含 REALITY 私钥等敏感信息，请勿公开分享。客户端配置使用公钥，不要泄露服务端私钥。

## 许可证

MIT
