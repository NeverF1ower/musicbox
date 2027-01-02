# musicbox

**当前脚本版本 `v0.3.21`** · [快速开始](#快速开始) · [Tsubasa 隧道](#tsubasa-隧道) · [命令行选项](#命令行选项) · [更新](#更新)

musicbox（原 songbox）是一款面向 Linux VPS 的交互式管理脚本。可在同一台服务器上管理 Sing-box、Xray-core、Snell、Realm 和 Tsubasa，也可单独使用端口转发、证书、备份和系统维护工具。

| 想做什么 | 入口 |
| --- | --- |
| 安装常用代理协议 | 主菜单 `1` |
| 更新已安装的脚本 | 主菜单 `11`，更新完成后重新运行 `mb` |
| 配置 Realm 端口转发 | 主菜单 `15` |
| 部署 Tsubasa 隧道 | 主菜单 `18` 或 `mb --tsubasa` |
| 加固中转机到落地机的线路 | 主菜单 `15 → 15` 或 `mb --tslink` |
| 路由器 OpenClash 接入 Tsubasa | 主菜单 `18 → 17 → 6` 或 `mb --tsubasa router` |

> 脚本需要 root 权限。不同操作可能修改系统服务、路由、防火墙、证书和内核参数。请只在有权管理的机器上使用，并保留可用的 SSH 或控制台恢复通道。

## 项目特点

- 多协议共存：一次选择多个协议，按输入顺序完成安装。
- Sing-box 管理常用协议，Xray-core 按需安装，Snell、Realm 与 Tsubasa 分别运行独立服务。
- 多实例与多用户：管理端口、凭据、启停状态、到期时间和用户出口。
- 证书管理：支持 ACME 申请、DNS API、续期、自签证书和现有证书接管。
- 客户端输出：生成分享链接、终端二维码以及 Clash/Mihomo、Surge、V2Ray 通用订阅。
- 高级分流：支持链式代理、规则分流、多 IP 出口、WARP、访问限制和 geosite/geoip 规则集。
- 中转能力：内置 Realm 管理，可将中转机端口原样转发至落地机。
- 运维能力：服务启停、日志查看、配置重建、端口级流量统计、可验证备份、失败自动回滚和脚本更新。
- 安全输入：API Token、密码、PSK、UUID、分享链接和订阅 URL 在 SSH 终端中关闭回显。
- 网络优化：根据 VPS 配置自动生成 BBR/BBR3、IPv4、IPv6 与 conntrack 调优方案，并可安装 XanMod BBRv3 内核、优化系统内核参数。
- NAT 机资源限制：代理服务 CPU 限额与 TUIC / Hysteria2 / Realm 的 UDP 限速，避免长时间满载被商家关机（systemd 与 Alpine OpenRC 均支持）。
- 系统工具：系统更新、系统清理、Docker 管理、SSH 登录方式与端口、虚拟内存、DNS 优化、切换软件源。
- 一键重装系统：基于 [bin456789/reinstall](https://github.com/bin456789/reinstall)，支持 Debian 12 / 13、Alpine、Kali、飞牛 fnOS、Windows。

## 工作原理

```mermaid
flowchart LR
    A["交互式脚本 musicbox.sh"] --> B["状态数据库 db.json"]
    A --> K["Realm 配置"] --> L["Realm 服务"]
    A --> M["Tsubasa 配置"] --> N["Tsubasa 服务"]
    B --> X["Xray 配置"] --> Y["vless-mb-xray 服务"]
    B --> C["生成 Sing-box 配置"]
    B --> D["生成 Snell / ShadowTLS 服务"]
    B --> E["生成订阅与分享链接"]
    B --> F["生成分流、WARP 与防火墙规则"]
    B --> G["生成自适应 sysctl 配置"]
    C --> H["vless-singbox 服务"]
    D --> I["独立 Snell 服务"]
    E --> J["Nginx 订阅服务"]
```

Sing-box、Xray 和 Snell 使用 `/etc/vless-reality/db.json` 管理配置。菜单中的安装、用户、路由等操作先更新数据库，再生成 Sing-box、Snell、Nginx、iptables 和服务管理器所需的配置。Sing-box 配置生成失败时，脚本会尽量保留原配置，避免错误配置直接替换正在运行的版本。

Debian、Ubuntu、CentOS 使用 systemd 管理服务，Alpine 使用 OpenRC。配置数据库带锁更新，代理凭据、证书私钥、订阅信息和备份文件会使用私有文件权限保存。

## 支持的协议

| 类型 | 协议 |
| --- | --- |
| VLESS（Xray） | ENC + XHTTP + TLS + Vision（直连或 CDN），ENC + TCP + TLS + Vision |
| VLESS（Sing-box） | REALITY、Vision、WebSocket + TLS、WebSocket 无 TLS（适合配合 CF Tunnel） |
| VMess | VMess + WebSocket + TLS |
| Trojan | Trojan、Trojan + WebSocket + TLS |
| QUIC/UDP | Hysteria2、TUIC v5 |
| 其他 Sing-box 入站 | AnyTLS、Shadowsocks 2022、传统 Shadowsocks、SOCKS5、NaïveProxy |
| ShadowTLS | Shadowsocks 2022 + ShadowTLS v3 |
| Surge/Snell | Snell v4、v5、v6（跟随官方 6.0.0，支持 default / unshaped / unsafe-raw 模式），以及 Snell v4/v5 + ShadowTLS v3 |
| 独立隧道 | [Tsubasa](#tsubasa-隧道) 多客户端网关、本机单端口 UDP 转发、[中转加固通道](#tsubasa-加固通道中转--落地) |

传统 Shadowsocks 与 Snell 使用单用户配置。Tsubasa 网关每台 VPS 一个实例，最多 64 个客户端；加固通道独立于网关运行。

## Xray 独立服务

原来的安装选项 1–18 保持原编号。需要新协议时，在主菜单选 1，再选以下一项。仅升级脚本不会安装 Xray，也不会迁移现有 REALITY 节点。

| 协议安装选项 | 用途 | 默认设置 |
| --- | --- | --- |
| 19 | VLESS + ENC + XHTTP + TLS + Vision | 直连，客户端 auto |
| 20 | 同上，经 CDN 接入 | 客户端 packet-up，使用 CDN 域名 |
| 21 | VLESS + ENC + TCP + TLS + Vision | 直连，不带 XHTTP 字段 |

建议先执行 `mb --backup` 并妥善保管离线备份。在新端口测试 19，保留原节点直到新订阅在各客户端连通。已有 Xray 实例和新实例默认独立直连。需要共享分流时执行 `mb --xray routing on`。新协议使用 H2，不提供独立的 H3、上下行分离和 XMUX 自定义向导。

### 域名、证书和端口

- 复用或申请覆盖实际 SNI 的可信证书。所有本机托管 TLS 协议共用一套证书文件，替换前请核对全部域名。建议用 SAN 或通配符覆盖已有节点。客户端始终开启证书校验。
- Xray 监听端口应与 Sing-box、Realm 及其他服务错开。公网端口用于订阅，NAT 映射需要由主机商或网关提供。20 需要自行配置 CDN 的 DNS、严格 HTTPS 回源和不缓存规则，确认公网端口及源站端口均受支持。
- 选择 Y 时会自动检查或安装 Nginx 与 Python 3，核对域名证书，用本机回环端口连接 Xray。填写对外 HTTPS 端口和 Nginx 本机监听端口，非 NAT 通常两者相同。客户端使用公网端口。选择 N 时仍由 Xray 独立监听。
- 脚本按 `nginx -T` 的实际站点匹配域名与 TLS 端口。已有站点只插入带标记的 XHTTP 配置。没有匹配站点时，在标准 include 目录新建专用站点。遇到同名冲突、手工 include 或相同路径会停止，保留原文件。手工片段可继续用 `mb --xray nginx` 查看，自动模式下不要重复添加。
- 改动前备份至 `/etc/vless-reality/nginx-backup-*`。检查 `nginx -t`、后端 TLS、前端 HTTP/2 协商及指定路径的 XHTTP 预检响应。本机检测失败尝试恢复配置，外部地址检测失败单列警告，便于分辨 CDN、NAT 回环和 DNS 问题。公网检测由服务器自身发起，客户端 VLESS 认证和实际转发需另测。
- 自动模式适用于标准 Debian/Ubuntu、RHEL 系及 Alpine 的本机 Nginx。应具备 HTTP/2 模块和受信的完整证书链。容器内 Nginx、非标准服务名、仅特定 IP 监听、复杂模板或通配符站点请先核对，必要时选 N。脚本不代配云防火墙或 CDN。
- Xray 独立运行于 `vless-mb-xray`，二进制在 `/usr/local/bin/musicbox-xray`。首次安装固定 [v26.11.9](https://github.com/XTLS/Xray-core/releases/tag/v26.11.9)，下载时核对 SHA-256。主动升级依赖 GitHub 官方 release 元数据提供校验摘要。所有 Xray 实例共用该服务，Xray 重启期间其已有连接会断开。
- `xray vlessenc` 生成一组配对参数，默认选用第一组 X25519 认证。服务端 decryption 只保存在私有配置中。每端口使用独立密钥，新端口沿用同协议已有用户。重新配置已有实例保留密钥。用户和证书备份包含敏感信息，请勿提交到 GitHub。

### 客户端与检查

OpenClash 使用支持 VLESS Encryption、XHTTP 和 Vision 的 Mihomo 内核，建议以 v1.19.35 测试。Surge iOS 6.0+、Mac 6.12+ 使用 `/surge-vless`，旧版使用 `/surge`。V2Ray 分享链接仅适用于支持对应组合的内核。使用原有订阅地址刷新即可。

```bash
mb --xray status
mb --xray check
mb --xray logs
mb --xray nginx-apply
mb --xray probe
```

v0.3.0 已选 Y 的用户可以直接执行 `mb --xray nginx-apply`。命令读取现有数据库，不重置 UUID 或密钥。若原来手动配置过同路径或 include，先备份并处理重复配置。需要随时复查可用 `mb --xray probe`。

### 共享分流

在分流管理第 10 项或 Xray 管理第 11 项开启。也可以运行以下命令。

```bash
mb --xray routing on
mb --xray routing status
# 示例，按本机 Xray 监听端口替换 32100
mb --xray outlet 32100 warp
mb --xray outlet 32100 inherit
mb --xray routing off
```

- Xray 解密后通过 127.0.0.1 上的随机端口和认证 SOCKS5 入口把流量交给本机 Sing-box。首次开启按需安装或重载后者，现有连接可能中断。两个内核都需要运行。关闭后恢复独立直连，保留用户及端口策略供下次开启使用。
- 启用后沿用原分流菜单的域名、IP、GeoSite、GeoIP、访问限制、WARP、链式出口、负载均衡和指定本机源 IP。WARP 需配好出口并在规则中选用。访问限制先行，再依次匹配固定端口、用户和全局规则。未命中沿用 Sing-box 默认出口。指定端口或用户的出口失效时拒绝该策略的连接。规则集或全局出口缺失时拒绝应用不完整配置，请修复后再次同步。
- 本机中转不保留原客户端源 IP 和原始入站 IP，多 IP 按入站地址映射仅适用于原 Sing-box 入站。可用端口或用户选择 bind 出口。XHTTP/ENC 作为上游链式节点的导入限制不变。共享入口不进入任何订阅，停止 Sing-box 后不会绕回 Xray 直连。

主菜单 2 → 6 或 7 → x 可单独管理 Xray。CPU 独立限额受主机 cgroup 能力限制，systemd 上同时受已有共享限额约束。配额沿用原脚本的记录功能。订阅中的节点名带本机端口，以免多端口重名。

发布前可在仓库根目录执行。测试使用临时目录，不启动系统服务。指定实际内核路径可额外执行离线配置检查。

```bash
bash -n musicbox.sh
bash tests/test_xray_dual.sh
bash tests/test_xray_031.sh
bash tests/test_surge_vless.sh
bash tests/test_subscription_sync.sh
XRAY_TEST_BIN=/usr/local/bin/musicbox-xray MIHOMO_TEST_BIN=/usr/local/bin/mihomo bash tests/test_xray_dual.sh
```

## 系统要求

- Alpine Linux、Debian、Ubuntu 或 CentOS。
- Bash `4.1` 或更高版本。
- root 权限。
- 常见架构：`x86_64/amd64`、`aarch64/arm64`；ARMv7/ARMv6 是否可用取决于对应上游组件是否提供构建。
- Realm 会按本机 glibc 版本自动选择官方构建：glibc ≥ 2.38 用默认构建，2.28–2.37（Oracle Linux 8/9、Ubuntu 22.04、Debian 12 等）用 `-glibc2.28` 构建，更老或 musl 系统用静态 musl 构建；下载后会实测能否运行，不行就换下一个。
- 对外提供服务时，需要可达的公网地址或 NAT 端口映射。Tsubasa 两种模式均需可达的 UDP 端口，网关还需要 IPv4 出口。
- 能访问 GitHub、证书颁发机构和协议组件的下载地址。
- 云厂商安全组与本机防火墙需要放行实际使用的 TCP/UDP 端口。

脚本会按发行版自动安装 `curl`、`jq`、`openssl`、`cron`、`iproute2`、`iptables`、`unzip`、DNS 工具等依赖；`qrencode` 属于可选组件。

## 快速开始

以下命令会安装必要的下载工具、从新仓库的 `main` 分支获取脚本，并立即以 root 权限运行。首次执行前，建议先阅读 `musicbox.sh` 并确认脚本内容。

### Debian

```bash
sudo apt-get update && sudo apt-get install -y curl && curl -fsSL -o musicbox.sh https://raw.githubusercontent.com/NeverF1ower/musicbox/main/musicbox.sh && chmod +x musicbox.sh && sudo ./musicbox.sh
```

### Ubuntu

```bash
sudo apt update && sudo apt install -y curl && curl -fsSL -o musicbox.sh https://raw.githubusercontent.com/NeverF1ower/musicbox/main/musicbox.sh && chmod +x musicbox.sh && sudo ./musicbox.sh
```

### Alpine Linux

Alpine 默认不提供 Bash，以下命令请在 root 账户下执行：

```bash
apk update && apk add --no-cache bash curl && curl -fsSL -o musicbox.sh https://raw.githubusercontent.com/NeverF1ower/musicbox/main/musicbox.sh && chmod +x musicbox.sh && bash ./musicbox.sh
```

首次运行后，脚本会创建快捷命令（两者等价，`vless` 为兼容旧版保留）：

```bash
mb
vless
```

如果只使用 Tsubasa，可直接进入主菜单第 `18` 项，无需先安装 Sing-box。其他代理协议按以下步骤配置。

1. 运行脚本，选择“安装协议”。
2. 输入一个或多个协议编号，例如 `1 8 9`。
3. 按向导设置端口、域名、证书、密码或 UUID。
4. 确认云厂商安全组已经放行对应的 TCP/UDP 端口。
5. 在“查看协议配置 / 分享链接”中获取客户端参数。
6. 安装完成后脚本会自动生成本地订阅文件；如需让客户端通过 URL 拉取，再在“订阅服务管理”中启用服务。

涉及真实 TLS 证书的协议需要正确解析到 VPS 的域名。NaïveProxy 会严格校验证书，不应使用自签证书。

## 主要管理能力

### 协议与用户

- 安装或删除指定协议，支持多个协议和端口实例共存。
- 更新 Sing-box、Snell 等核心组件；Sing-box 更新会先用候选核心预检现有配置，启动或端口验证失败时自动恢复旧核心、配置和服务单元。
- 添加、删除、启用或禁用用户。
- 设置用户到期日期，并通过定时任务自动禁用过期用户。
- 为用户记录流量配额并指定单独出口。

> 流量配额目前仅记录，不会自动断流；端口流量统计来自 iptables 计数器，不等同于逐用户计费。

### 证书与伪装站

- ACME HTTP/DNS 方式申请和续期证书。
- 接管已有证书，修复自动续期链路。
- 为 REALITY 配置外部握手目标或本机 HTTPS 伪装站。
- 管理证书域名、续期状态及各协议 SNI。

### 订阅与客户端配置

首次安装常规代理协议时，脚本会生成以下本地订阅文件，并在新增、替换、删除协议，修改协议地址/SNI、用户启停或节点名称后自动刷新。这个过程不要求启用 Nginx 订阅服务：

- Clash / Mihomo YAML
- Surge 配置（兼容版 `/surge`：不含 VLESS，适用于全部 Surge 版本）
- Surge 配置（VLESS 版 `/surge-vless`：含 VLESS-REALITY / Vision / WS / XHTTP / ENC，需 Surge iOS 6.0+ / Mac 6.12+）
- V2Ray / 通用 Base64 订阅
- 单节点分享链接与终端二维码

本地文件保存在 `/etc/vless-reality/subscription/<随机UUID>/`。启用订阅服务后，Nginx 才会通过 URL 对外提供这些文件；停用服务不会删除文件，后续配置变化仍会继续更新。订阅路径包含随机 UUID，但它本质上仍是访问凭据，请勿公开传播。

旧版 Surge 遇到无法识别的 `vless` 代理行会拒绝加载整份配置，所以 VLESS 节点单独放在 `/surge-vless`。从旧版本升级后，脚本在下一次刷新订阅时会自动生成 `surge-vless.conf`，并为已启用的 Nginx 订阅服务补上对应路由。

Tsubasa 网关可单独导出 [Yamabiko 原生订阅并接入 Clash、Surge](#yamabiko-订阅与-clashsurge)。本机入口由你手动启用，原生节点密钥只保存在专用文件中。

### 分流与中转

- 添加上游代理节点并配置链式代理。
- 按域名、IP、geosite、geoip 等规则选择出口。
- 配置多公网 IP 的入站与出站绑定。
- 使用 WARP 作为指定流量或默认出口。
- 设置端口访问限制并审计脚本写入的防火墙规则。
- 使用 Realm 建立中转机到落地机的 TCP/UDP 端口转发，可选经 [Tsubasa 加固通道](#tsubasa-加固通道中转--落地) 承载。
- 内网访问保护（`v0.3.2` 起默认开启，「分流管理 → 11」可关闭）：拒绝经节点访问私有、本机、链路本地地址（含云元数据 `169.254.169.254`）以及 `localhost`、`*.local`、`*.lan`、`*.internal` 等本机域名，防止共享节点的用户借道访问 VPS 内部服务；Xray 直连出口自带同等默认策略。需要经节点访问家里或公司内网（EasyTier / Tailscale 网段等）时再关闭。
- Xray 入站启用 `rejectUnknownSni`：SNI 与证书不符（含不带 SNI）的探测在 TLS 握手阶段即被拒绝。VLESS Encryption 不能与 `fallbacks` 同时使用，因此 TCP-ENC 无法配置回落伪装站。
- 分流规则选择“仅 IPv4 / 仅 IPv6”时，域名与 geosite 规则只决定出站的解析策略，不再附加 `ip_version` 匹配条件（sing-box 对域名目标不匹配 `ip_version`，v0.1.x 中这类规则实际从未命中）。

### Tsubasa 隧道

脚本默认安装 [Tsubasa 最新版](https://github.com/AFK-in-RL/tsubasa/releases/latest)，下载 Linux 静态程序，核对 SHA-256、版本和架构后安装，无需在 VPS 上编译 Go。上游采用 PolyForm Noncommercial 许可证，用于付费服务需另行取得作者的商业授权。[Yamabiko 客户端](https://github.com/AFK-in-RL/yamabiko/releases) 请使用与服务端相同的版本号，规则见 [版本与升级](#版本与升级)。

| 系统 | 服务管理 | 支持的架构 |
| --- | --- | --- |
| Debian、Ubuntu | systemd | x86_64 / amd64、aarch64 / arm64 |
| Alpine Linux | OpenRC | x86_64 / amd64、aarch64 / arm64 |

本模块暂不支持 CentOS、32 位 x86 和 ARMv7。Alpine 请先安装 Bash。

#### 选择运行模式

| 模式 | 服务端与客户端 | 适用条件 |
| --- | --- | --- |
| Yamabiko 网关 | `tsubasa-tun` 配合 Yamabiko | 转发客户端的 IPv4 流量，最多 64 个客户端，每人独立密钥。需要 `/dev/net/tun`、`CAP_NET_ADMIN`、IPv4 默认路由、可用的 IPv4 出口和 NAT 权限。 |
| 本机单端口 UDP 转发 | `tsubasa-server` 配合 `tsubasa-client` | 无需 TUN。仅转发至本机 `127.0.0.1` 上的一个 UDP 端口。目标服务须监听回环或通配地址。该模式无法接入 Yamabiko，`tsubasa-client` 一次只服务一个本地程序，不能用作多用户中转。 |

#### 安装与检查

1. 以 root 身份执行 `mb --tsubasa check` 查看系统、内存和网关权限。没有 TUN 的机器可评估单端口转发模式。
2. 进入主菜单 `18`，选择 `2` 安装。按提示选择模式，填写 VPS 内部监听端口（可填范围）、公网地址和公网 UDP 端口，网关模式还会询问客户端的多路径数。FEC 默认开启，可在安装时关闭以减少冗余流量。
3. 安装成功后，在 Tsubasa 子菜单选择 `3` 查看客户端配置。网关模式请将 `yamabiko.toml` 安全复制到客户端，转发模式请参阅 `client.txt`。两份文件均含密钥，勿上传仓库或公开截图。
4. 执行 `mb --tsubasa status` 检查进程和本地 UDP 监听，再从外部网络连接验证。子菜单 `5`、`6`、`7` 可启动、停止、重启服务，`8` 查看日志。停止服务会保留开机启动设置。

**NAT 端口示例**

假设商家将公网 `edge.example.org:35300/udp` 映射到 VPS 的 `15300/udp`，安装时按下表填写。

| 提示 | 填写内容 |
| --- | --- |
| VPS 内部 UDP 监听端口 | `15300` |
| 客户端访问的公网 IP 或域名 | `edge.example.org` |
| 公网 UDP 端口 | `35300` |

请核对商家映射、安全组和主机防火墙。只有 TCP 映射时，这两种模式均不可用。网关会创建 `mbts0`、开启 IPv4 转发并添加 NAT 规则，正常停止时上游程序会撤回相应变更。两端都应避免隧道网段与现有 VPN、Docker 或局域网冲突。

#### Yamabiko 订阅与 Clash、Surge

仅适用于 **Yamabiko 网关**。单端口 UDP 转发模式请继续使用 `client.txt`。v0.2.2 安装的网关可直接升级脚本，无需重装服务或更换密钥。

在 VPS 上执行 `mb --tsubasa sub`，或从主菜单进入 `18 → 10`，即可加入 Clash 和 Surge 订阅。新装网关时也会询问。脚本读取安装时填写的公网地址和外部 UDP 端口，保留内网段和 FEC 设置。只想导出 Yamabiko 文件时，执行 `mb --tsubasa export` 即可。

| 文件 | 使用方法 |
| --- | --- |
| `/etc/vless-reality/subscription/<UUID>/clash.yaml` | 原 Clash 配置。启用后，`Proxy` 组新增 `Tsubasa-Yamabiko-17891`，原 `/clash` 链接不变。 |
| `/etc/vless-reality/subscription/<UUID>/surge.conf`、`surge-vless.conf` | 两份 Surge 配置，同样新增 `Tsubasa-Yamabiko-17891`，原 `/surge`、`/surge-vless` 链接不变。 |
| `/opt/musicbox-tsubasa/yamabiko.txt` | Yamabiko 原生订阅，一行一个 `tsubasa://` 链接，包含密钥。 |
| `/opt/musicbox-tsubasa/yamabiko-nodes.toml` | 原生模式的完整启动配置，含节点、隧道地址、FEC 和已启用的订阅 URL。 |
| `/opt/musicbox-tsubasa/yamabiko-socks.toml` | 配合 Clash 或 Surge 使用。Yamabiko 在客户端回环地址提供 SOCKS5 服务。 |

**使用 FlClash / Mihomo**

1. 通过 SFTP 将 `yamabiko-socks.toml` 安全复制到运行 FlClash 的电脑。安装与服务端版本号相同的 [Yamabiko](https://github.com/AFK-in-RL/yamabiko/releases)（用 `mb --tsubasa status` 查看）。
2. Windows 在程序目录用 PowerShell 执行 `.\yamabiko.exe -config .\yamabiko-socks.toml`。Linux 执行 `yamabiko -config yamabiko-socks.toml`。使用期间保持该进程运行，无需在 VPS 上另开 SOCKS5 端口。
3. 刷新原 Clash 订阅，或导入本地 `clash.yaml`，在 `Proxy` 里手选 `Tsubasa-Yamabiko-17891`。此节点连接本机 `127.0.0.1:17891`。Mihomo 通过 SOCKS5 把流量交给 Yamabiko，后者连接 VPS。开启 TUN 时，请确认 Yamabiko 进程的流量走直连，防止回环。
4. 若本机端口已占用，执行 `mb --tsubasa sub 18891`，重新复制 SOCKS 配置并刷新 Clash。每台客户端都要运行对应的 Yamabiko，多个网关在同一电脑上使用时请分别指定空闲端口。

**使用 Surge**

- **Mac**：先运行 `yamabiko -config yamabiko-socks.toml`，刷新 Surge 订阅，再手选 `Tsubasa-Yamabiko-17891`。配置里已开启 `udp-relay`，并让 `yamabiko` 进程直连，防止增强模式下回环。
- **iPhone / iPad**：节点会显示，但设备上没有 Yamabiko，选中后不能联网。请连接由[软路由](#openwrt-路由器接入-openclash)代理的 Wi-Fi，外出时改用其他节点。

本机入口仅供手选，已有的 `Auto` 测速组只包含常规节点。仅安装 Tsubasa 时生成单节点 `Proxy` 组，使用该配置前请先启动 Yamabiko。Clash、Surge 订阅里只有本机地址，不含 Tsubasa 密钥。通用 Base64 订阅不含此节点。

**直接使用 Yamabiko**

通过 SFTP 复制 `yamabiko-nodes.toml`，以管理员权限执行 `.\yamabiko.exe -config .\yamabiko-nodes.toml` 或 `sudo yamabiko -config yamabiko-nodes.toml`。Windows 的 TUN 模式按上游要求准备 `wintun.dll`。直接导入 `yamabiko.txt` 中的 URI 时，需另行确认客户端的 FEC 设置。同一个客户端的两种运行方式选一种即可；给其他人用请为其单独添加客户端。

**可选的 HTTPS 订阅**

- 新装网关默认只在 VPS 本地生成文件。需要在线刷新时，在主菜单 `6` 配置 HTTPS 订阅和客户端信任的证书，再执行 `mb --tsubasa publish` 或选择 `18 → 11`。将终端显示的专用 URL 交给 Yamabiko 的订阅功能，或复制发布后更新的 `yamabiko-nodes.toml`。NAT 机器还需映射 HTTPS 所用的 TCP 端口。内外端口不同时，请将 URL 中的端口改为公网 TCP 端口。
- 原生订阅使用独立随机令牌，只有节点列表可通过该 URL 下载。请保管好链接和所有客户端文件，勿上传 GitHub。自签证书须先在客户端建立信任。切换域名、重配或停用订阅服务后，旧专用链接会撤销，需要时请重新发布。
- `mb --tsubasa unpublish` 撤销原生链接，`mb --tsubasa sub-off` 从 Clash 和 Surge 订阅移除本机入口。两项独立控制。撤销链接无法收回已下载的密钥，若密钥泄露需更换。SOCKS 模式使用独立的静态配置，公网地址或密钥发生变化后请重新导出并复制。

**小内存 VPS**

启动时的密钥派生约需 64 MiB，Go 运行时及网络缓冲还会消耗额外内存。脚本综合系统与 cgroup 信息，在有效内存低于 192 MiB、估算余量低于 96 MiB 或无法确认内存时提示风险。这些数值仅用于安装提醒。可在状态页查看当前驻留内存 `VmRSS` 和本次进程的峰值 `VmHWM`。

#### 多客户端网关

v0.3.3 起，新装的网关使用 `/24` 网段和 `peers.toml`，每位使用者有独立的密钥和隧道地址，最多 64 个（上游上限）。服务端不再设共享密码，客户端只能使用分配给自己的地址，彼此默认隔离。

| 操作 | 菜单 / 命令 |
| --- | --- |
| 列出客户端 | `18 → 17` 或 `mb --tsubasa clients` |
| 添加客户端 | `mb --tsubasa client-add <名称>`，文件在 `/opt/musicbox-tsubasa/clients/<名称>/` |
| 为某人单独发布订阅 | `mb --tsubasa publish <名称>`，撤销用 `unpublish <名称>` |
| 移除客户端 | `mb --tsubasa client-del <名称>`，其密钥立即失效 |

`default` 是安装时生成的主客户端，沿用原来的顶层文件，供 Clash、Surge 本机入口和原有订阅使用，不能移除。增删客户端时网关会重启，在线的客户端几秒内自动重连。

**旧版网关迁移。** v0.3.2 及更早版本安装的网关是 `/30` 单客户端。执行 `mb --tsubasa migrate`（或 `18 → 16`），原客户端保留为 `default`，密钥和 `.2` 地址不变，已经分发出去的 `/30` 客户端配置不用修改就能继续连接。迁移失败会自动还原。

**端口范围与多路径。** 安装时监听端口可填范围，如 `15300-15303`（最多 64 个）。客户端会在各端口之间挑选两个方向上丢包最少的路径，某个端口被封时也能换到其他端口。端口范围要求公网端口与内部端口一致，NAT 机需 1:1 映射整段端口。网关模式会询问客户端的 `paths`（1–8），丢包严重的线路建议设为 2–4。

#### 版本与升级

v0.3.5 起不再固定 Tsubasa 版本，上游发新版后无需更新 musicbox。

| 操作 | 命令 |
| --- | --- |
| 升级到最新版 | `mb --tsubasa upgrade`（或 `18 → 15`），网关和加固通道一起升级 |
| 安装或切换到指定版本 | `mb --tsubasa upgrade 312.25`，最低 310.29 |
| 安装时固定版本 | 运行前设置环境变量 `MUSICBOX_TS_VERSION=312.25` |
| 升级路由器 | `tsubasa-router update`，或 `tsubasa-router update 312.25` |

- **不会自动升级。** 只在你执行上面的命令，或从路由器触发时更新，避免两端版本错开后突然断线。
- **同一代互通，换代必须两端一起升级。** 版本号形如 `312.25`，310–319 属于同一代。同代内可以只升级一端。换代后新旧协议完全不能连接，脚本会读取程序自报的协议版本，发现变化时先说明后果再询问，默认不升级。
- **换代时的顺序：** 先在 VPS 执行 `mb --tsubasa upgrade` 并确认，隧道随即断开；再在路由器执行 `tsubasa-router update`。如果 VPS 还没升级，路由器会拒绝单独换代。路由器断线期间需能经其他节点或直连访问 GitHub。
- **失败自动回退。** 程序先下载并校验，再替换并重启；健康检查不通过时换回旧程序。原本已停止的服务升级后保持停止。
- **校验方式。** 基准版本 312.25 的 SHA-256 写在脚本里；其他版本使用同一 release 的官方 `SHA256SUMS` 文件。后者能发现下载损坏和镜像篡改，但不能防范上游账号被盗。在意这一点时请固定版本。
- **从 v0.3.4 及更早版本升级：** 300 / 301 属于旧协议，与 310 以上不互通。更新 musicbox 后执行 `mb --tsubasa upgrade`；路由器需重新下载脚本再更新：`curl -fsSL -o /tmp/tsubasa-openwrt.sh https://raw.githubusercontent.com/NeverF1ower/musicbox/main/router/tsubasa-openwrt.sh && sh /tmp/tsubasa-openwrt.sh update`。原有密钥和配置不变。

### Tsubasa 加固通道（中转 ⇄ 落地）

在中转机和落地机之间建立 `tsubasa-tun` 站点隧道（FEC + 多路径）。中转机上的 Realm 规则把远程主机写成 `@别名`，流量就会经隧道转发到落地机。用户端协议（Hysteria2、TUIC、VLESS、Trojan 等）不用做任何改动。iOS 上的 Surge、手机上的 FlClash 等无法运行 Tsubasa 的客户端，也能用上加固后的线路。

```
用户 ──原协议──> 中转机 Realm :8443 ──> mbtl-jp ══ tsubasa ══ mbtl0 ──> 落地机 :443（sing-box 等）
```

| 角色 | 入口 | 说明 |
| --- | --- | --- |
| 落地端 | Realm 菜单 `15 → 1`，或 `mb --tslink server` | 安装后显示第一台中转机的接入码。之后每增加一台中转机用 `mb --tslink add <名称>` |
| 中转端 | Realm 菜单 `15 → 5`，或 `mb --tslink join` | 粘贴接入码，给落地机起个别名（如 `jp`） |
| 转发规则 | Realm 菜单 `2`，远程主机填 `@jp` | 规则列表中会显示 `(@jp)` |

- 落地端为 `/24` + peers，每台中转机有独立的密钥和地址，中转机之间互相隔离。落地端不开网关，也不做 NAT，只让中转机访问本机服务。本机代理需监听通配地址，脚本默认 `::` 或 `0.0.0.0`。
- 两端都需要 `/dev/net/tun` 和 `CAP_NET_ADMIN`。没有 TUN 的 NAT 容器请先在商家面板开启。
- 接入码以 `mbtl1:` 开头，包含落地机地址、隧道地址和密钥，请私下传递。`mb --tslink code <名称>` 可重新显示。
- 落地机有多个公网 IP 时，请填中转机实际访问的那个 IP，并确认它就是落地机发往中转机时使用的源地址。上游服务端监听 `0.0.0.0`，回包按路由选择源地址；源地址不一致时，中转端会收不到回包，接入时会提示"暂未收到响应"。
- 不使用 `tsubasa-client`。实测它一次只服务一个本地发送方，多个来源同时发送时只有一个能收到回包，不适合多用户中转。
- 落地端增删中转机会重启服务，已接入的中转机几秒内重连，期间可能丢少量 UDP 包。
- `mb --tslink status` 查看两端状态，`mb --tslink unlink <别名>` 移除通道（会列出依赖该通道的 Realm 规则）。接入码带有落地机的版本，新接入的中转机会安装同一版本。升级时在落地机和每台中转机上分别执行 `mb --tslink upgrade`，换代时须同时进行。

### OpenWrt 路由器接入 OpenClash

OpenClash 的内核不支持 Tsubasa 协议。`router/tsubasa-openwrt.sh` 在路由器上运行 Yamabiko，再以本机 SOCKS5 节点的形式接入 OpenClash。家里的手机、电视等设备连上 Wi-Fi 即可使用，无需另装客户端。

```
LAN 设备 ──> OpenClash ──socks5 127.0.0.1:17891──> yamabiko ══ tsubasa ══> VPS 网关
```

**要求**

- VPS 上是多客户端网关（见上文，旧版 `/30` 网关请先迁移）。
- 路由器为 OpenWrt / ImmortalWrt，x86_64 或 aarch64。上游没有 MIPS 和 armv7 程序。
- 约 18 MB 可用存储空间，已安装 `curl`（OpenClash 自带依赖）。
- 自动接入需要带「覆写模块」功能的 OpenClash，旧版本会显示节点配置，由你手动添加。

**安装**

1. 在 VPS 上执行 `mb --tsubasa router`（或 `18 → 17 → 6`）。首次执行会为路由器建立独立客户端，然后显示安装命令和以 `mbrt2,` 开头的接入码。接入码带有服务端版本，路由器会安装同一版本的 Yamabiko。
2. 在路由器上执行显示的命令，粘贴接入码，SOCKS5 端口直接回车。
3. 填写节点名称，可以带国旗。不方便输入 emoji 时写国家代码，如 `:us: 美国 Tsubasa` 会变成 `🇺🇸 美国 Tsubasa`。直接回车使用 `Tsubasa`。
4. 按提示接入并重启 OpenClash，在面板里选择这个节点，它在各策略组的最后。

接入码含密钥，一个接入码只给一台设备使用。同一密钥在两台设备上同时运行会互相顶替。

**添加多台 VPS**

每台 VPS 对应一个节点，最多保存 99 个，同时启用 32 个。在另一台 VPS 上执行 `mb --tsubasa router` 取得它自己的接入码，再到路由器上执行：

```bash
tsubasa-router install
```

粘贴接入码后选「添加为新节点」，端口直接回车，填一个不同的名称。已有节点和它们的密钥不变，添加时也不断线。粘贴的是已有 VPS 的新接入码时，脚本会认出来并询问是否更新那个节点。

- 每个节点是一个独立进程，看门狗只重启不通的那个。一台 VPS 断线不影响其他节点。
- 所有节点共用一个 Yamabiko 程序，因此各台 VPS 的 Tsubasa 需要是同一代版本（如都是 310–319）。
- 不常用的节点可以停用（菜单 `12`，或 `tsubasa-router off 2 3`）：只保存名称、密钥和限速，不运行、不占内存，也不出现在 OpenClash 里。用 `on` 重新启用。至少保留一个启用的节点。
- 每个启用的节点平时约占 15 MB 内存，启动时短暂用到约 75 MB。可用内存偏少时，添加前会提醒。

**菜单**

在路由器上输入 `tsu` 打开菜单。顶部显示脚本和 Yamabiko 的版本、是否有新版（后台查询 GitHub，结果缓存 6 小时，不会自动升级），以及所有节点的状态、地址和限速，下面可以添加、改名、排序、删除节点，设置限速，升级脚本和 Yamabiko。系统里已有别的 `tsu` 命令时不会覆盖，请改用 `tsubasa-router`。

**限速与限流**

菜单 `5` 或 `tsubasa-router limit`，按节点设置，0 为不限：

| 项目 | 说明 |
| --- | --- |
| 下载限速（Mbit/s） | 限制路由器本机的 SOCKS5 连接，VPS 随之降速，不增加公网重传。立即生效 |
| 上传限速（Mbit/s） | 使用 Yamabiko 的 `max-rate`，改动时该节点重连几秒 |
| 每秒新建连接数 | 避免 BT、测速等瞬间打开大量连接。超出的连接稍后自动重试 |
| 多路径数 paths | 1–8，改动时该节点重连几秒。统一设置见菜单 `14`，或 `tsubasa-router paths 3` |
| FEC | `fec=on` 或 `fec=off`，改动时该节点重连几秒，见下文 |

例如 `tsubasa-router limit 1 down=100 up=20 conn=100`，取消用 `tsubasa-router limit 1 off`，全部节点把序号换成 `all`。没有写的项目，各节点保持原样。

- 限速只针对 TCP，UDP（游戏、语音、QUIC）不受限制。实际速度可能比设定值高一成左右。
- 下载限速和新建连接限制需要系统带 `nft`（OpenWrt 22.03 起自带）。
- 这里只管这台路由器。要保护 VPS 不被所有客户端跑满，在 VPS 上执行 `mb --tsubasa limit 280`（或 `18 → 18`），限制全部客户端合计的 TCP 下载速度，`off` 取消。

**检查和开关 FEC（v0.3.21 起）**

FEC 补回 UDP（游戏、通话、QUIC）丢失的包。网页和下载的 TCP 走流模式，自带另一套修复，不受这个开关影响。菜单 `14` 或：

```bash
tsubasa-router fec          # 查看各节点的开关和累计补回的包数
tsubasa-router fec test     # 收发一批 UDP 包，约 10 秒到 1 分钟，看是否补包
tsubasa-router fec on       # 全部开启，后面可写序号只改部分节点
tsubasa-router fec off 3
```

| 结果 | 含义 |
| --- | --- |
| 正常工作 | 有包丢失并被补回 |
| 没看到丢包，没补包 | 线路当时没丢包，FEC 没有用上。可在晚上高峰再测 |
| UDP 太少，看不出 | 还没有足够的 UDP 流量，用 `fec test` |
| 未启用 | 路由器或 VPS 有一端关着 |
| 没起作用 | 有丢包却没补回 |

- 两端都开才有用。VPS 默认开启，可用 `mb --tsubasa fec on`（或 `18 → 21`）修改，会影响该 VPS 的所有客户端。
- 表格里 VPS 一栏取自接入码，不是实时查询。测到补包后会自动改为「开」。
- 测试包由 OpenClash 的内核临时转发，没有装 OpenClash 时只能查看累计值。
- 数据只反映下载方向，上传方向由 VPS 修复。

**负载均衡和带宽叠加（v0.3.19 起）**

菜单 `15` 或 `tsubasa-router balance`，把几个节点合成 OpenClash 里的一个选项：

| 方式 | 效果 | 适合 |
| --- | --- | --- |
| 按网站（`site`） | 同一网站固定走一台，不同网站分到各台 | 日常使用，不容易掉登录 |
| 按连接（`conn`） | 每条连接轮流走各台，多线程下载可叠加带宽。网站会看到多个 IP | 下载 |

例如 `tsubasa-router balance add site 1 2 3 4 name=:us: 均衡`。建议只合并同一国家的节点。不通的节点会自动避开。

- 由 OpenClash 内核的 `load-balance` 组实现，复用现有节点和密钥，不增加常驻进程，VPS 端不用改。
- 它不看各台的带宽大小。带宽相差很大时，不要放在同一组。
- 单条连接不会变快，带宽叠加只对多连接下载有效，总速度也不会超过家里的宽带。
- Yamabiko 自带的 `by:site`、`by:connection` 和 `goes:last` 只能在网卡模式使用，本脚本用的是 SOCKS5 模式。

**网站分流（v0.3.20 起）**

菜单 `16` 或 `tsubasa-router site`，让指定网站固定走某个节点或均衡组，优先于 OpenClash 里的其他规则：

```bash
tsubasa-router site add 1 netflix example.com   # 走第 1 个节点
tsubasa-router site add b1 ai                   # 走第 1 个均衡组
tsubasa-router site list
tsubasa-router site del 2
```

- 可填域名（包含子域名），或类型名：`netflix`、`youtube`、`openai`、`telegram`、`ai` 等，取自 OpenClash 的 GeoSite 数据。写入前会用内核确认类型存在。
- 指定的节点不通时，这些网站就打不开，不会自动换到其他节点。要自动避开故障，请指向均衡组。
- 节点停用后，对应规则暂时不写入，网站按 OpenClash 原来的规则走。

**运营商限制 UDP 时：TCP 伪装**

UDP 被限速时，隧道再优化也快不起来。可以让隧道套上 TCP 头（上游的 fake-TCP），仍然是流模式：

1. 在 VPS 上执行 `mb --tsubasa transport auto`（或 `18 → 19`），同一端口同时接受 UDP 和 TCP 伪装，原有客户端不受影响。
2. 在安全组放行同一端口的 **TCP**。NAT 机要确认端口映射包含 TCP。
3. 在路由器上执行 `tsubasa-router limit 1 transport=tcp`（或 `tsu → 5`）。连不上会自动换回原来的方式。

`transport=auto` 平时用 UDP，发现 TCP 伪装更快时自动切换，`transport=udp` 恢复默认。TCP 伪装需要原始套接字，所以这种节点的 yamabiko 以 root 运行，其他节点仍是 `nobody`。它会多占一些 VPS 的 CPU，UDP 正常时不需要开。两端都用 313.05 或更新版本效果更好。

**从路由器查看和升级各 VPS 的 Tsubasa（v0.3.16 起）**

1. 每台 VPS 先把 musicbox 更新到 0.3.16 或更新，再执行一次 `mb --tsubasa remote on`（或 `18 → 20`）。路由器用的客户端不叫 `router` 时，在后面写上名称。不需要更换接入码。
2. 路由器上执行 `tsu`，菜单会显示每台 VPS 的 Tsubasa 版本。选 `13` 可升级一台或全部，也可以执行 `tsubasa-router vps upgrade all`。

升级时节点会断开几秒。失败时 VPS 自动换回旧程序，路由器上会显示原因。新版更换协议时不会远程升级，仍需按 [版本与升级](#版本与升级) 的顺序手动操作。

这个功能默认关闭。VPS 只在隧道地址上监听 TCP 19531，公网访问不到，也不用放行端口。请求要带由客户端密钥推导的令牌，只能查看版本和升级到最新版，不能指定版本或执行其他命令。拿到该接入码的人同样可以触发升级，所以只给自己的路由器开启。`mb --tsubasa remote off` 关闭，移除客户端后也会失效。

**路由器上的命令**

| 命令 | 功能 |
| --- | --- |
| `tsu` 或 `tsubasa-router` | 打开菜单 |
| `tsubasa-router order [新顺序]` | 调整节点顺序，如 `order 3 1 2` |
| `tsubasa-router limit [序号\|all] [...]` | 限速与限流，见上文 |
| `tsubasa-router self-update` | 更新脚本本身 |
| `tsubasa-router paths [数量] [序号...]` | 统一设置多路径数，默认用于全部节点 |
| `tsubasa-router fec [show\|test\|on\|off] [序号...]` | 查看、检查和开关 FEC |
| `tsubasa-router balance [list\|add\|del]` | 管理负载均衡组 |
| `tsubasa-router site [list\|add\|del]` | 管理网站分流 |
| `tsubasa-router vps [show]` | 查看各 VPS 上的 Tsubasa 版本 |
| `tsubasa-router vps upgrade [序号...\|all]` | 让 VPS 升级到最新版 |
| `tsubasa-router status` / `test` / `logs` | 查看状态、测试隧道、查看日志 |
| `tsubasa-router openclash [策略组]` | 接入 OpenClash。不写策略组时加入所有手动选择（select）组 |
| `tsubasa-router install` | 添加另一台 VPS，或更换现有节点的接入码 |
| `tsubasa-router on [序号...]`、`off [序号...]` | 启用或停用节点，可一次写多个序号 |
| `tsubasa-router del [序号]` | 删除一个节点，序号见菜单或 `status` |
| `tsubasa-router rename [序号] [名称]` | 修改节点名称。改名后，正在使用它的策略组需要重新选择 |
| `tsubasa-router openclash-off` | 从 OpenClash 移除 |
| `tsubasa-router stop` / `start` / `restart` | 停止后看门狗不会再拉起，重启路由器也不会自动运行 |
| `tsubasa-router update [版本]` | 更新 Yamabiko，默认最新版，检查不通过时换回旧程序 |
| `tsubasa-router uninstall` | 卸载程序、配置、看门狗和 OpenClash 模块 |

**说明**

- 节点放在独立的提供者 `🪽Tsubasa` 里，排在策略组最后，不改变已选的节点，也不加入自动测速组。内核过旧时改为直接写入策略组，可能排在订阅节点前面，安装时会提示。脚本只新增一个名为 `musicbox_tsubasa` 的覆写模块，不修改订阅和你的自定义脚本。
- Yamabiko 以 `nobody:nogroup` 运行。OpenClash 的防火墙规则跳过 `nogroup`，因此它连接 VPS 的流量不会被再次代理。
- 看门狗每 2 分钟经 SOCKS5 访问一次测试网址，连续 3 次失败就重启 Yamabiko，用来处理"进程还在但 SOCKS5 无响应"的情况。仍不恢复时逐步拉长重启间隔，最长约 48 分钟。建议在 OpenClash 中保留 Hysteria2 等节点作为备用。
- 公网地址是域名时，模块会把它加入 `fake-ip-filter`（黑名单模式），避免解析到 fake-ip。
- 从 GitHub 下载慢时，可在命令前加 `TR_MIRROR=<加速前缀>`，或用 `TR_FILE=<压缩包路径>` 指定手动下载的文件。两种方式都会核对 SHA-256，校验值始终直接取自 GitHub，不经过加速前缀。
- 刷写固件后需要重新安装。`mb --tsubasa router` 可随时重新显示接入码。

**FlClash**：v0.9.6 起内核由 mihomo 换成 Concord，同样不支持 Tsubasa。桌面版可按上文「使用 FlClash / Mihomo」用 Yamabiko 桥接，建议先执行 `mb --tsubasa client-add pc`，为电脑使用独立的 `clients/pc/yamabiko-socks.toml`。Yamabiko 官方没有安卓版，安卓手机请连接上述路由器，或使用经加固通道中转的普通节点。

### 出站仅 IPv4

VPS 有 IPv6 时，网站可能看到本机的 IPv6 地址。主菜单 `9 → 9` 或下面的命令，让整台 VPS 访问外部只走 IPv4：

```bash
mb --ipv4-out on        # 开启，重启后仍有效
mb --ipv4-out status
mb --ipv4-out off
```

- 对所有协议生效：Sing-box、Xray、Snell、Tsubasa，以及本机的其他程序。用 nftables 拒绝本机发起的 IPv6 连接，程序随即改用 IPv4。Sing-box 和 Snell 同时改为只解析 IPv4。
- 从 IPv6 连进来的不受影响：SSH、节点入口、伪装站照常。
- 只有 IPv6 的网站会打不开。没有可用 IPv4 出口的 VPS 会拒绝开启。
- Realm、链式代理、加固通道里直接写明的 IPv6 上游自动放行。上游写的是域名且只有 IPv6 时，需要手动放行：`mb --ipv4-out allow <IPv6>`。
- Docker 容器和 NAT 小鸡的转发流量不受影响。需要 nftables 与 `NET_ADMIN` 权限。

### NAT 机资源限制

在「管理协议服务」中设置，修改即时生效、重启后保留：

| 功能 | systemd（Debian / Ubuntu / RHEL 系） | Alpine OpenRC |
| --- | --- | --- |
| CPU 限额 | Sing-box、Realm、Snell 和已安装的 Tsubasa 共同放入 `mbproxy.slice`，在 slice 上设置 `CPUQuota`，限制合计用量 | 作用于 Sing-box 的 OpenRC cgroup |
| UDP 限速 | `musicbox-udp-limit.service` + nftables，按方向限速 TUIC / Hysteria2（可选 Realm）端口 | `songbox-udp-limit` OpenRC 服务 |

Alpine 的 CPU 限额只约束 Sing-box。两种服务管理方式下，内置 UDP 限速都不覆盖 Tsubasa。

`100%` 等于一个 vCPU。LXC / OpenVZ 等容器 VPS 若未开放 cgroup CPU 控制器，限额无法生效，脚本会明确提示；UDP 限速需要 nftables 与 `NET_ADMIN` 权限。TCP 流量由拥塞控制自行收敛，CPU 限额会同时约束其处理开销。

### 系统工具

主菜单 `16`：

- 系统更新 / 系统清理（软件包缓存、无用依赖、旧日志、可选 Docker 悬空镜像）。
- BBR / 内核参数优化：进入下方的自适应网络调优，另含系统通用参数（文件句柄、inotify、swappiness、panic 自动重启）和 XanMod BBRv3 内核安装 / 更新 / 卸载（Debian 12+ / Ubuntu 24.04+ 的 x86_64 KVM 机器）。
- Docker 管理：安装（官方源或阿里云镜像）、容器新建 / 启停 / 日志 / 终端 / 删除 / 重启策略、镜像、Compose 项目、网络与数据卷、`daemon.json`（日志轮转、IPv6、镜像加速、live-restore）、清理与卸载。
- SSH：修改 root 密码、开启 root 密码登录或改为仅密钥登录、修改端口。受管配置写在 `sshd_config` 顶部，优先于 cloud-init 等 drop-in；改端口会注释其它 `Port` 行，处理 Ubuntu 的 `ssh.socket` 与 SELinux，`sshd -t` 校验失败或新端口未监听时自动回滚。
- 虚拟内存：创建 / 调整 / 删除 `/swapfile`（兼容 btrfs），写入 fstab。
- DNS 优化：国际（Cloudflare + Google）、国内（阿里 + 腾讯）或自定义；兼容 systemd-resolved，可一键恢复。
- 切换系统更新源：官方、阿里云、腾讯云、中科大、清华；支持 Debian（含 deb822）、Ubuntu（含 ARM ports）、Kali、Alpine，切换后验证，失败自动还原。

### 一键重装系统

主菜单 `17`，调用 [bin456789/reinstall](https://github.com/bin456789/reinstall)（运行时从 GitHub 下载，失败时使用作者的国内镜像 cnb.cool）。

- 目标系统：Debian 13 / 12、Alpine、Kali Rolling、飞牛 fnOS、Windows（Windows 11 / 10 LTSC、Server 2025 / 2022、Windows 11 Pro 或自定义 ISO）。
- 安装前依次设置：用户名、密码（可随机生成）或 SSH 公钥（支持 `github:用户名`）、SSH 端口、主机名；Windows 另设语言与 RDP 端口。
- 显示完整摘要（含密码）后，必须手动输入 `REINSTALL` 才会执行；重启前可运行 `bash reinstall.sh reset` 取消。
- 检测到代理或 Realm 配置时先提示导出 musicbox 备份，并提醒把备份下载到本地（重装会清空整块硬盘）。
- 不支持 OpenVZ / LXC 等容器 VPS，脚本会直接拒绝。
- fnOS 设置的账号只用于安装期间查看日志，装好后请访问 `http://IP:5666` 创建用户。

## BBR3、双栈与 NAT 自适应优化

主菜单第 `9` 项会先检测 VPS 能力，再展示当前值、推荐值和参数来源，不会在查看状态时直接修改系统。

检测内容包括：

- CPU 型号、物理核心、线程、频率和 AES 指令能力。
- 内存、Swap、架构与虚拟化类型；识别 cgroup v1/v2 的内存硬/软上限、CPU 配额和 cpuset，取当前进程及可见父级中最严格的限制。Swap 不计入调优预算。
- global IPv4/IPv6 地址及默认路由。
- 主网卡、MTU、可读取的虚拟链路速率。
- 当前拥塞控制算法、队列算法和 conntrack 使用量。

缓冲上限按有效内存分档，不再因为单核或双核降到 8/16 MiB；CPU 单独决定 netdev 队列处理预算。

| 有效内存 | TCP 收发与 UDP socket 基础上限 |
| --- | --- |
| < 128 MiB | 内存的 1/16，最低 256 KiB，启用微型保护 |
| 128–511 MiB | 32 MiB |
| 512–2047 MiB | 64 MiB |
| 2048–8191 MiB | 128 MiB |
| ≥ 8192 MiB | 256 MiB |

对 ≥ 128 MiB 的机器，可读取的出口链路速率会进一步上调上限，为假设的 200ms 路径预留约两倍 BDP；最高为有效内存的 1/4 与 512 MiB 中的较小值。虚拟网卡速率不是 VPS 套餐带宽，也不是 RTT 实测；速率未知时使用内存分档。预算内已有的更大 TCP/core 缓冲上限会保留。

上限不代表每个连接预分配同等内存：TCP 接收初始值为 128 KiB，发送为 64 KiB，启用 `tcp_moderate_rcvbuf`、window scaling、SACK 后按路径需求增长。`tcp_mem` 总预算低水位/压力/上限为有效内存的 1/8、1/4、1/2，`udp_mem` 为 1/32、1/16、1/8，按本机实际页大小转换。NAT 容量按约 1 KiB/连接、1/16 内存估算，基础预算最多 1048576；已有连接较多时至少保留当前连接数加 25% 与 1024 条余量，避免缩容后无法接收新连接，必要时会超过基础预算。这是预算估算，实际占用取决于内核和扩展。

自适应策略还会调整：

- `fq` 与可用的 BBR 拥塞控制，算法名优先级为 `bbr3`、`bbr2`、`bbr`。
- TCP/UDP socket 缓冲区。
- `somaxconn`、SYN backlog、netdev backlog/budget。`netdev_budget`、`netdev_budget_usecs` 只上调、不会低于当前值。
- 本地端口范围、keepalive、MTU probing、TCP Fast Open。
- 文件句柄上限和 conntrack 容量。
- IPv4 转发、重定向保护与代理/NAT 所需的基础内核能力。

检测到 global IPv6 地址后，还会配置 IPv6 forwarding，并设置 `accept_ra=2`，避免部分依赖 SLAAC/RA 的 VPS 在开启转发后丢失 IPv6 默认路由；支持 veth 的 `@peer` 后缀与带点号的 VLAN 网卡名。网卡上的 `accept_ra` 已被网络管理器或管理员显式设为 0（静态或 DHCPv6 地址）时保持不变，不会强行改回接受 RA。

**重启后保持不变。** systemd-sysctl 与 procps 把 `/etc/sysctl.d`、`/run/sysctl.d`、`/usr/lib/sysctl.d` 等目录里的 `*.conf` 不分目录、按文件名统一排序应用，`/etc/sysctl.conf` 最后应用。脚本的 `99-zz-` 文件只在 `/etc/sysctl.d` 内排在最后，`/run`、`/usr/lib` 下文件名更靠后的配置，或 `/etc/sysctl.conf` 里的旧 BBR 行，都会在重启后把 BBR、`fq` 改回去，而会话内 `sysctl -p` 总是脚本文件最后应用，看不出这个问题。因此第 `9` 项写入配置后会：

- 按上述系统真实顺序检查，列出重启时会被谁改成什么值；支持行首带 `-` 的写法和 `net/ipv4/...` 斜杠写法。
- 把调优依赖的可加载内核模块写入 `/etc/modules-load.d/99-vless-bbr.conf`：BBR 无论这次是否需要 `modprobe` 都会持久化；配置里有 conntrack 参数时持久化 `nf_conntrack`，否则 `nf_conntrack_max` 在 sysctl 阶段模块尚未加载时写入失败，重启后只剩内核默认值。内置进内核的模块不需要也不会写入。
- 安装启动后复核服务 `songbox-sysctl`（systemd 单元，Alpine 为 OpenRC 服务）：在系统 sysctl 全部应用之后、网络配置之前预加载模块并重放本脚本的 sysctl 文件，重启后以本脚本为准；服务安装时会立即运行一次，单元有误当场暴露。
- “仅补齐”模式下，`default_qdisc` 与 `tcp_congestion_control` 即使被其它文件声明过也会核对值：其它文件把它们设成 `cubic`、`fq_codel` 等与 BBR 方案不一致的值时由本脚本接管；其它参数仍保持“已有则不动”。

可用以下命令确认重启后的实际结果：

```
sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc net.core.rmem_max net.netfilter.nf_conntrack_max
systemctl status songbox-sysctl --no-pager
journalctl -b -u songbox-sysctl -u systemd-sysctl --no-pager
tc qdisc show
```

需要注意：

- Linux 标准 sysctl 的 `bbr` 名称不提供精确版本号，脚本会区分明确的 `bbr3`/`bbr2` 名称与基于内核发行标识的推断，不把普通 `bbr` 直接认定为 v1。
- 脚本可以加载已有的 `tcp_bbr` 模块，但不会自动替换或升级 VPS 内核；内核不支持 BBR 时会提示并保留当前拥塞控制，仍应用其它调优。
- BBR 只作用于 TCP。Hysteria2 和 TUIC 使用用户态 QUIC 拥塞控制，不会直接受益于内核 BBR。
- `default_qdisc=fq` 是新建网卡队列的默认值，已有队列需重启后采用；不会覆盖正在使用的限速/整形拓扑。`fs.file-max` 不会调低现有上限，进程自身的 `LimitNOFILE`/ulimit 仍需满足并发需求。
- 网络优化只准备转发能力并调整 conntrack，不会创建或覆盖你的 DNAT、SNAT、MASQUERADE 拓扑。
- 要提升已有的低缓冲参数，请在第 `9` 项中选择 `3) 完整套用 VPS 自适应策略`（推荐），它会先备份，再覆盖同名参数；备份失败则停止写入。“仅补齐”保留其它文件已有值，所以可能仍低于推荐上限。
- 参数调优不能保证所有网络路径都达到硬件峰值；实际吞吐仍取决于套餐限速、RTT/丢包、对端窗口、应用显式 socket 缓冲及代理加密开销。

## 命令行选项

除交互菜单外，脚本还提供以下入口：

| 命令 | 功能 |
| --- | --- |
| `vless --check-expire` | 检查并禁用过期用户 |
| `vless --sync-ruleset` | 更新 geosite/geoip 规则集并重载配置 |
| `vless --regen-config` | 重建并重启已安装的 Sing-box 和 Xray |
| `mb --xray status/check/start/stop/restart/logs/nginx` | 选择其中一个子命令 |
| `mb --xray nginx-apply` / `probe` | 修复反代或仅测试 |
| `mb --xray routing on\|off\|status` | 共享分流开关和状态 |
| `mb --xray outlet 端口 出口` | direct、warp、block、chain:名称、balancer:组名、bind:IP 或 inherit |
| `mb --xray update [版本]` | 更新 Xray 内核 |
| `mb --xray cpu N` | 独立 CPU 百分比，0 移除独立限额 |
| `mb --xray purge` | 在卸载全部 Xray 节点后清理专用二进制 |
| `vless --show-traffic` | 显示端口级流量统计 |
| `vless --cert-check` | 检查证书并在剩余不足 20 天时续期 |
| `vless --cert-status` | 显示证书状态和协议 SNI |
| `vless --cert-fix` | 接管现有证书并修复续期任务 |
| `vless --realm-restart` | 重启 Realm 服务 |
| `mb --tsubasa` | 打开 Tsubasa 管理菜单 |
| `mb --tsubasa check` | 检查架构、内存和网关条件 |
| `mb --tsubasa status` | 查看服务状态、UDP 监听和内存占用 |
| `mb --tsubasa export` | 仅导出本地 Yamabiko 文件 |
| `mb --tsubasa sub [端口]` | 导出文件并将本机 SOCKS5 入口加入 Clash 和 Surge 订阅，首次默认 17891 |
| `mb --tsubasa sub-off` | 从 Clash 和 Surge 订阅移除本机入口 |
| `mb --tsubasa publish [名称]` | 在现有 HTTPS 订阅站点开启或查看某客户端独立的 Yamabiko 链接 |
| `mb --tsubasa unpublish [名称]` | 撤销原生订阅链接 |
| `mb --tsubasa upgrade [版本]` | 原地升级网关、转发与加固通道，默认最新版，失败自动回退 |
| `mb --tsubasa limit [速度]` | 网关发往全部客户端的总下载限速（Mbit/s），`off` 取消 |
| `mb --tsubasa transport [auto\|udp]` | 网关是否同时接受 TCP 伪装，见 [TCP 伪装](#openwrt-路由器接入-openclash) |
| `mb --tsubasa remote [on [名称]\|off]` | 允许路由器经隧道查看版本，并让本机升级到最新版 |
| `mb --tsubasa migrate` | 旧版 `/30` 单客户端网关迁移为多客户端 |
| `mb --tsubasa clients` | 列出网关客户端 |
| `mb --tsubasa router [名称]` | 生成 OpenWrt 路由器的安装命令与接入码 |
| `mb --tsubasa client-add <名称>` / `client-del <名称>` | 添加或移除网关客户端 |
| `mb --tslink [status]` | 加固通道菜单或状态 |
| `mb --tslink server` / `add <名称>` / `code <名称>` | 落地端：安装、新增中转机、重新显示接入码 |
| `mb --tslink join [别名]` / `unlink <别名>` | 中转端：接入落地机、移除通道 |
| `vless --firewall-status` | 审计脚本写入的防火墙规则 |
| `vless --backup [路径]` | 导出配置、用户、密钥和证书备份 |
| `vless --list-backup <文件>` | 只读查看备份中的协议、端口和用户数 |
| `vless --verify-backup <文件>` | 校验归档结构、文件类型、大小、内部清单和 `db.json` |
| `vless --restore <文件> [--only p1,p2]` | 完整或按协议恢复配置 |
| `vless --cpu-quota [百分比\|0]` | 查看或设置 NAT 机 CPU 限额 |
| `vless --udp-limit [接收 发送 [--realm\|--no-realm] \| 0]` | 查看或设置 UDP 端口限速（Mbps） |
| `vless --help` | 查看命令行帮助 |

**Tsubasa 需单独备份。** `--backup` 和 `--restore` 均不包含 Tsubasa。重装系统前，请将 `/opt/musicbox-tsubasa/` 与 `/opt/musicbox-tslink/` 中的配置和客户端文件另行加密保存。

以下命令可用于常规配置的备份和检查。

```bash
vless --backup /root/musicbox-backup.tar.gz
vless --verify-backup /root/musicbox-backup.tar.gz
vless --list-backup /root/musicbox-backup.tar.gz
vless --restore /root/musicbox-backup.tar.gz --only vless-reality,hy2
```

新备份在发布前会调用恢复解析器自检，并写入覆盖包内全部普通文件的 `manifest.sha256`。恢复会先在临时目录完成路径、文件类型、体积、清单与 JSON 校验，再原子切换配置；新服务启动失败时自动回滚旧配置。兼容旧版的 `db.json`、`etc/db.json`、`etc/vless-reality/db.json`、外层包装目录、`root/.acme.sh` 和 `var/www/decoy` 布局。

跨机器传输时建议在可信设备另存整个备份的 SHA-256，并在恢复前传入；包内清单能发现损坏和漏文件，但不能代替外部可信哈希：

```bash
SONGBOX_RESTORE_SHA256='<64位哈希>' vless --restore /root/musicbox-backup.tar.gz
```

非交互恢复还必须显式设置 `SONGBOX_RESTORE_ASSUME_YES=1`。备份包包含代理凭据、用户信息、DNS API 凭据和证书私钥，默认权限为 `600`；请及时下载到可信设备并加密保存。

## 伪装站资源

仓库的 [`assets/decoy-sites`](assets/decoy-sites) 提供三个无外部依赖的原创单文件模板：服务状态页、产品文档页和个人作品页。脚本同时恢复了 v2ray-agent 当前的 `html1.zip`–`html9.zip` 九套完整静态站入口（旧版本曾只随机选择 1–6）：新手引导、游戏网站、个人博客、企业站、音乐解锁工具、mikutap、第二套企业站、第二套个人博客和 404 跳转页。

九个第三方压缩包固定到 v2ray-agent 的具体提交，不跟随 `master` 漂移；下载后必须通过仓库记录的 SHA-256、归档路径和解包文件类型检查才会部署。约 36 MiB 的压缩包没有复制进本仓库 Git 历史，来源、许可证和哈希记录见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) 与 [`v2ray-agent.sha256`](assets/decoy-sites/v2ray-agent.sha256)。下载失败时仍可使用三套 musicbox 轻量页或内置极简页。

## 重要文件

| 路径 | 用途 |
| --- | --- |
| `/etc/vless-reality/db.json` | 核心状态数据库，包含协议、实例、用户和路由参数 |
| `/etc/vless-reality/xray-core.json` | 按数据库 xray_core 字段生成的 Xray 配置 |
| `/etc/vless-reality/singbox.json` | 生成的 Sing-box 运行配置 |
| `/etc/vless-reality/certs/` | 证书和私钥 |
| `/etc/vless-reality/ruleset/` | geosite/geoip 规则集缓存 |
| `/usr/local/bin/sing-box` | Sing-box 二进制 |
| `/opt/musicbox-tsubasa/server.toml` | Tsubasa 服务端配置，含密钥 |
| `/opt/musicbox-tsubasa/yamabiko.toml` 或 `/opt/musicbox-tsubasa/client.txt` | 按模式生成的客户端文件，含密钥 |
| `/etc/systemd/system/musicbox-tsubasa.service` 或 `/etc/init.d/musicbox-tsubasa` | Tsubasa 服务单元 |
| `/usr/local/bin/musicbox.sh` | 安装后的规范管理脚本 |
| `/usr/local/bin/songbox.sh` | v0.1.x 旧路径，升级后为指向 `musicbox.sh` 的兼容链接 |
| `/usr/local/bin/vless-server.sh` | 兼容旧安装的符号链接 |
| `/usr/local/bin/mb`、`/usr/local/bin/vless`、`/usr/bin/vless` | 管理脚本快捷命令 |
| `/var/log/vless-server.log` | 脚本运行日志 |
| `/var/log/vless-singbox.log` | Sing-box debug 日志（仅在菜单切到 debug 时写入，超过 50 MiB 自动截断；默认 warn 级别走 journald / OpenRC 日志） |
| `/etc/sysctl.d/99-zz-vless-tuning.conf` | 网络优化生成的 sysctl 配置 |
| `/etc/modules-load.d/99-vless-bbr.conf` | 网络优化依赖的可加载内核模块（如 `tcp_bbr`、`nf_conntrack`） |
| `/etc/systemd/system/songbox-sysctl.service`、`/etc/init.d/songbox-sysctl` | 启动后复核服务（systemd / Alpine OpenRC） |

不要手工把 `db.json` 与生成的 `singbox.json` 分别改成不同状态。需要修改配置时优先使用菜单；如确需手工修复，完成后运行 `vless --regen-config`。

## 卸载与恢复

主菜单中的“完全卸载”会停止服务，清理脚本生成的服务单元、Nginx 配置、数据库配置和防火墙统计规则。Sing-box、Snell 的程序文件及证书目录默认保留。

若只移除 Tsubasa，进入主菜单 `18`，再选子菜单 `9`。该操作和主菜单的“完全卸载”都会删除本模块管理的 Tsubasa 服务、程序、配置与密钥。重新安装会生成新密钥，请同步更新客户端。

如果曾启用第 `9` 项网络优化，并希望恢复原有 sysctl，请先进入网络优化菜单，选择“移除本脚本写入的配置”，它会同时移除模块加载文件与启动后复核服务；部分内核状态需要重启后才会完全回到默认值。完全卸载不会移除网络优化。

执行完全卸载或系统重装前，建议先运行：

```bash
vless --backup
```

## 安全提示与免责声明

- 不要在 Issue、截图或日志中公开 UUID、密码、PSK、私钥、订阅 URL 和备份文件。
- 自动放行端口不能替代云厂商安全组配置，也不能替代对公网暴露面的审计。
- SOCKS5 属于明文协议，建议仅监听本地地址或放在可信网络中。
- TCP Fast Open 可能带来可识别特征，部分中间设备也可能丢弃相关 SYN；出现间歇性连接失败时请关闭。
- WARP、第三方下载镜像、CDN、证书颁发机构及各协议核心均受其上游可用性和服务条款约束。
- 本项目不承诺适用于所有云厂商、内核或网络环境。修改网络和防火墙前请保留可用的 SSH/控制台恢复通道。

## 更新

已安装 musicbox 的 VPS 可运行 `mb`，选择主菜单 `11`。确认更新后重新运行 `mb`，检查标题栏版本。更新脚本不会自动安装或升级独立的 Tsubasa 服务，请另行执行 `mb --tsubasa upgrade`。

### v0.3.21

- 路由器客户端：第 14 项增加 FEC，可查看开关、检查是否生效，全部开启或关闭。
- 新增 `mb --tsubasa fec on|off`（或 `18 → 21`）：安装后也能开关网关的 FEC。
- 修复：路由器日志里反复出现 `permission denied`。线路记录在重启节点后保留（重启路由器后清空）。首次升级后，节点会因此重启一次。

### v0.3.20

- 新增「出站仅 IPv4」（`mb --ipv4-out on`，或主菜单 `9 → 9`）：整台 VPS 访问外部只走 IPv4，所有协议生效，IPv6 入站不受影响。
- 路由器客户端：第 16 项「网站分流」，让指定网站或类型固定走某个节点或均衡组。
- 运行 `bash tests/test_ipv4_out.sh` 可离线检查出站规则。

### v0.3.19

- 路由器客户端：第 14 项统一设置所有节点的多路径数（`tsubasa-router paths 3`），节点表格增加 paths 一列。
- 路由器客户端：第 15 项把几个节点合成 OpenClash 负载均衡组，可按网站或按连接分担。
- 修复：给全部节点改某一项设置时，第一个节点的其他限速会套用到所有节点。

### v0.3.18

- 路由器客户端：节点列表改为对齐的表格，菜单改为两列。表格里的国旗显示为国家代码（如 US），OpenClash 里仍是国旗。

### v0.3.17

- 由脚本安装 Nginx 时去掉系统自带的默认页，不再占用 80 端口。机器上原有的 Nginx 不改动。以前装过的可手动去掉：`rm /etc/nginx/sites-enabled/default && systemctl restart nginx`（Debian / Ubuntu，确认没有自己的网站在用它）。
- 修复：Reality 自有域名的伪装站目录权限不对，访问只返回 403，看不到网页。更新后打开一次 `mb` 会自动修正。

### v0.3.16

- 新增 `mb --tsubasa remote on`：允许路由器经隧道查看 VPS 的 Tsubasa 版本，并让 VPS 升级到最新版。默认关闭。
- 路由器客户端：菜单和测试结果显示各 VPS 的 Tsubasa 版本，新增第 13 项，可一次升级全部 VPS。
- 修复：2 分钟内多次重启网关（连续增删客户端、升级）时，systemd 拒绝启动，网关停止。
- 运行 `bash tests/test_tsubasa_remote.sh` 可离线检查令牌、请求限制和批量升级。

### v0.3.15

- 更新 Sing-box 前先检查端口。旧脚本遗留的 Xray 占用端口时，经确认后停用并继续；更新失败会恢复旧服务。被其他程序占用时直接停止，不改动 Sing-box。
- 新核心启动失败时，显示 Sing-box 的报错和没有监听的端口；启动等待时间由 5 秒延长到 15 秒。

### v0.3.14

- 路由器客户端：菜单顶部分别显示脚本和 Yamabiko 的版本，并提示是否有新版。

### v0.3.13

- 新增 `mb --tsubasa transport auto`，网关同时接受 UDP 和 TCP 伪装（fake-TCP），供限制 UDP 的线路使用。
- 路由器客户端：每个节点可选 UDP、TCP 伪装或自动，连不上时自动换回。
- 路由器客户端：启动时把系统的 UDP 接收缓冲上限放宽到 8 MB，减少高速下载时的丢包。

### v0.3.12

- 路由器客户端：节点可单独启用 / 停用，停用的只保存，不运行、不占内存。可保存 99 个，同时启用 32 个。
- 路由器客户端：添加、启停节点时其他节点不再断线。删除节点时通常也不断线，只有删除最早安装的那个（占用节点 1 的位置）时例外。

### v0.3.11

- 路由器客户端：节点上限由 8 个提高到 32 个，内存偏少时添加前会提醒。
- `mb --tsubasa limit` 的提示写明限制的是 TCP 下载。

### v0.3.10

- 路由器客户端：修复 OpenWrt 上提示 `cksum: not found`，上传限速和 paths 改动后没有生效的问题。下载限速不受影响。
- 测试改为只使用 OpenWrt 默认自带的命令，避免同类问题。

### v0.3.9

- 路由器客户端：输入 `tsu` 打开菜单，直接显示节点状态，可改名、排序、删除、升级。
- 路由器客户端：按节点设置下载、上传限速和每秒新建连接数，见 [限速与限流](#openwrt-路由器接入-openclash)。
- 新增 `mb --tsubasa limit`，限制网关总下载速度，减轻小机器的 CPU 负载。
- 已安装的路由器：重新下载脚本后执行 `sh /tmp/tsubasa-openwrt.sh`，节点和密钥不变。以后可在菜单里升级脚本。
- 运行 `bash tests/test_tsubasa_limit.sh` 可离线检查限速、排序和脚本更新。

### v0.3.8

- 路由器客户端可同时接入多台 VPS，每台一个节点，各自命名，见 [添加多台 VPS](#openwrt-路由器接入-openclash)。
- 已安装的路由器：重新下载脚本后执行 `sh /tmp/tsubasa-openwrt.sh install` 添加，原有节点不变。
- 连不上 VPS 时给出明确提示。某台 VPS 断线不再妨碍更新和启动其他节点。

### v0.3.7

- 路由器客户端的节点名称可在安装时填写，支持国旗 emoji，之后用 `tsubasa-router rename` 修改。
- 节点固定排在 OpenClash 策略组最后。此前在使用订阅提供者（`use`、`include-all`）的组里会排到订阅节点前面，`include-all` 的自动测速组也会包含它。
- 已安装的路由器：重新下载脚本后执行 `sh /tmp/tsubasa-openwrt.sh rename`，再重启 OpenClash。

### v0.3.6

- `mb --tsubasa sub` 同时把 Tsubasa 节点加入 Clash 和两份 Surge 订阅，原链接不变。已启用过的网关，更新脚本后运行一次 `mb` 会自动补上 Surge 节点。
- 新装 Yamabiko 网关后询问是否加入订阅。
- 运行 `bash tests/test_tsubasa_subscription.sh` 可离线检查两种订阅的生成、移除和升级补齐。

### v0.3.5

- Tsubasa 不再固定版本，安装和升级默认取上游最新版，也可指定版本。详见 [版本与升级](#版本与升级)。
- 适配上游 310 起的新协议。协议换代前先提示并询问，路由器和中转机的接入码带有服务端版本，自动安装同一版本。
- 原生链接带上分配的隧道地址，导入后不会选到被网关拒绝的地址。
- 运行 `bash tests/test_tsubasa_versions.sh` 可离线检查版本选择、校验、换代提示和回退。

### v0.3.4

- 新增 [OpenWrt 路由器客户端](#openwrt-路由器接入-openclash) `router/tsubasa-openwrt.sh`：在路由器上运行 Yamabiko 301.01 并接入 OpenClash，带看门狗和更新回退。
- 新增 `mb --tsubasa router`：为路由器建立独立客户端并生成接入码。
- VPS 端 Tsubasa 仍为 300.07，与 301.01 客户端互通，已安装的服务无需改动。
- 运行 `bash tests/test_tsubasa_router.sh` 可离线检查接入码、覆写模块和看门狗。

### v0.3.3

- Tsubasa 升级到 300.07。修复新版 `-version` 输出导致的安装校验失败，新增原地升级，失败自动回退。
- 网关改为 `/24` + peers 多客户端，每人独立密钥和订阅；旧版 `/30` 网关可一键迁移，原客户端配置不变。
- 支持监听端口范围和客户端多路径（`paths`）。
- 新增 Tsubasa 加固通道：中转机与落地机之间运行站点隧道，Realm 规则的远程主机填 `@别名` 即可经隧道转发 TCP 和 UDP。
- 运行 `bash tests/test_tsubasa_tslink.sh` 可离线检查版本校验、端口范围、peers 读写和接入码。

### v0.3.1

- 双内核管理，增加 XHTTP、CDN 和 TCP 三种 ENC + Vision 安装选项。
- 新增 OpenClash、Surge 与 VLESS URI 输出，保留旧版 Surge 订阅。
- 独立数据库字段、配置校验、按协议恢复和内核更新回滚。

### v0.2.3

- Tsubasa 网关支持导出 Yamabiko 原生订阅、完整节点配置和本机 SOCKS5 配置，保留 NAT 公网端口。
- 可将本机入口加到现有 Clash 手动选择组，或单独发布、撤销 Yamabiko HTTPS 订阅。
- 运行 `bash tests/test_tsubasa.sh` 可离线检查安装、订阅生成、Nginx 配置回退和卸载清理。

### v0.2.2

- 主菜单第 `18` 项管理 Tsubasa，可选择 Yamabiko 网关或本机单 UDP 端口转发。
- 支持单独设置 NAT 内外端口、检查网关权限、查看内存峰值和安装失败回退。
- 版本测试会核对脚本头部、运行时版本和 README 中的当前版本。可在仓库根目录执行 `bash tests/test_name_compat.sh` 和 `bash tests/test_tsubasa.sh` 做离线检查。

### v0.2.1

修复 acme.sh 3.1.8 起拒绝 `-k ec-256` 导致的证书申请失败，改用 `ec-384`。

### 从 songbox 升级到 musicbox

`v0.2.0` 起项目改名为 musicbox，规范安装路径为 `/usr/local/bin/musicbox.sh`，新增快捷命令 `mb`，`vless` 继续可用。`/etc/vless-reality` 下的配置、证书、用户和所有服务名都不变，升级不会中断代理。

已安装 songbox 的 VPS 直接在旧菜单执行“检查脚本更新”即可：旧更新器会下载仓库里的 `songbox.sh`——它现在是一个迁移引导，运行后自动下载并校验 `musicbox.sh`、安装到新路径，再把 `songbox.sh`、`vless-server.sh` 改成兼容链接（原文件备份为 `.pre-musicbox.bak`）。新版更新器只会下载 `musicbox.sh`，不会再拉取迁移引导。

`v0.1.3` 已通过 Sing-box `v1.13.12` 和 `v1.14.0` 的真实内核配置校验。`v0.1.3` 起服务端配置不再写入 `auto_detect_interface` 与 `experimental.cache_file`：前者会拉起 sing-tun 的 networkUpdateMonitor，在 netlink 事件频繁的宿主机上可能 select 空转并占满一个 CPU 核心；后者在纯服务端没有可缓存的状态。脚本继续兼容旧 VPS 上的 Sing-box `v1.11`，新安装和“更新到最新版”会使用官方最新稳定版本。核心更新采用暂存下载、SHA-256 校验、候选配置预检、原子切换、服务与监听端口验证；失败时自动回滚旧核心和旧配置。

`v0.1.6` 已通过 Sing-box `v1.14.8` 和 `v1.15.0-alpha.17` 的全协议配置校验（16 个入站，含 ShadowTLS 后端、链式出站与分流规则），没有弃用告警。Alpine 等 musl 系统改用官方静态 musl 构建，不再依赖 gcompat。

更早使用 `vless-server.sh` 的 VPS 同样可以在旧菜单执行“检查脚本更新”：旧脚本会从原仓库地址下载新版，新版首次启动后会迁移到规范路径，并把 `/usr/local/bin/vless-server.sh` 改成兼容链接；旧文件会保留为 `.pre-songbox.bak`。新版更新器同时尝试新旧仓库地址，仓库改名期间不会中断升级链路。原有 `/etc/vless-reality` 配置和服务名保持不变。

第三方下载镜像默认关闭。只有在你确认镜像可信时才应临时设置 `ALLOW_THIRD_PARTY_MIRRORS=1`；官方发布未提供 SHA-256 时，交互模式会要求确认，非交互模式默认拒绝。

问题反馈时，请提供系统发行版、CPU 架构、内核版本、脚本版本、所用协议和脱敏后的错误日志；请务必删除所有凭据与公网订阅路径。
