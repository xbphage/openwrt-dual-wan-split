# OpenWrt 双输入分流方案（有线主线 + 无线副线 + Clash Verge 精准联动）

面向 **OpenWrt 25.12+（`apk` + `fw4/nftables`）** 的双上行精确分流一键部署仓库，专为 **128 MB 小内存硬路由**（如 Xiaomi Redmi Router AC2100）设计：

- **有线主上行 (`wan`)**：承担校园网/内网、中国大陆 IP、Tailscale 组网、国内 DoH（`5055`）以及代理客户端的 `DIRECT` 流量。
- **无线副上行 (`wwan`)**：利用闲置 2.4 GHz 射频（`radio0` STA）接入第二个 Wi-Fi / CPE（仅启用 IPv4，不影响 5 GHz AP 发射）。
- **Clash Verge 精准通道**：路由器运行超轻量 **`hev-socks5-server`**（TCP+UDP，~131 KiB，带鉴权），通过独立路由表 `103 wwan_socks` 绑定 `wwan`；PC 端通过扩展脚本注入 `wwan-out` 与 `fallback` 分组 **`wwan-自动`**，连回路由器内网时全部代理节点（含国内中转节点）自动走 `wwan`，离开路由器网络后自动切回 `DIRECT` 正常代理。
- **全设备通用海外分流（含一键开关）**：基于 `pbr` + `luci-app-pbr` + `dnsmasq-full` 按大陆 IPv4 集合与海外域名分流；提供 `foreign-split on|off|status` 与 LuCI 图形开关，关闭后其他设备全走 `wan` 且不影响 Clash Verge 专属 SOCKS5 通道。
- **国内外 DoH 分流**：国内走阿里 DoH（`5055` -> `wan`），海外域名走 DNSPod/阿里 DoH（`5053`/`5054` -> `wwan`），避免国内线路屏蔽海外 DoH 导致的解析超时。
- **双向严格断线隔离**：`wwan` 断开时 `wwan_socks`（表 `103`）与 `pbr_wwan`（表 `257`）自动设为 `unreachable default`，不泄漏流量到有线口；`wan` 断开时国内流量也不自动切到 `wwan` 偷跑流量。

---

## 架构概览

```mermaid
flowchart LR
    LAN["LAN (如 192.168.38.0/24)\n5 GHz AP + LAN1..3"]
    PC["PC Clash Verge\n(wwan-自动 fallback)"]
    OTHER["手机 / Linux 服务器\n等未开代理设备"]

    subgraph OpenWrt["OpenWrt 25.12 (fw4 / nftables)"]
        SOCKS["hev-socks5-server\n:10808 (SO_MARK 0x200 -> 表103)"]
        PBR["pbr\n1. 内网/校园/Tailscale -> ignore\n2. CN IPv4 集 -> wan\n3. [可开关] 其余IP -> wwan"]
        DNS["dnsmasq-full + https-dns-proxy\n国内默认 -> 5055 (wan)\n海外域名 -> 5053/5054 (wwan)"]
        TS["tailscaled (ignored_interface)"]
    end

    WAN["有线 wan"]
    WWAN["无线 wwan (2.4 GHz STA, 仅 IPv4)"]

    PC -- "在路由器内网时: 代理节点 -> wwan-out" --> SOCKS
    PC -- "DIRECT / 离开路由器后" --> PBR
    OTHER --> PBR
    LAN --> DNS

    SOCKS -- "表103 / 断线 unreachable" --> WWAN
    PBR -- "非CN IP (开关开启) / 断线 unreachable" --> WWAN
    PBR -- "内网 + CN IP / 断线 unreachable" --> WAN
    DNS -- "5053/5054" --> WWAN
    DNS -- "5055" --> WAN
    TS --> WAN
```

---

## OpenWrt 端实际配置清单

部署脚本 [openwrt/install.sh](openwrt/install.sh) 会在路由器上自动备份原配置到 `/root/backup_before_dualwan`，并完成以下全部配置：

| 模块 | 配置文件 / 路径 | 说明 |
| :--- | :--- | :--- |
| 软件源 | `/etc/apk/repositories.d/distfeeds.list` | 切换至中科大 OpenWrt 镜像源（`mirrors.ustc.edu.cn/openwrt/`） |
| 核心软件包 | `apk` | 安装 `dnsmasq-full`、`hev-socks5-server`、`pbr`、`luci-app-pbr`、`https-dns-proxy`、`luci-app-https-dns-proxy` |
| 局域网与副线 | `/etc/config/network` | `lan` 迁移至独立网段（如 `192.168.38.1/24`）避开上级网段冲突；新增 `wwan`（`dhcp`、`defaultroute=0`、`peerdns=0`，仅 IPv4） |
| 静态租约 | `/etc/config/dhcp` | 可选自动将原有 `192.168.1.x` 静态租约前缀同步迁至新 LAN 网段；启用 `confdir '/etc/dnsmasq.d'`，默认上游 `127.0.0.1#5055` |
| 无线射频 | `/etc/config/wireless` | 启用 2.4 GHz `radio0` 作为 `wwan` STA 客户端，5 GHz AP 保持不变 |
| 防火墙 | `/etc/config/firewall` | 新建独立 `wwan` 区域（`input=REJECT`、`forward=DROP`、`masq=1`、`mtu_fix=1`）并仅开放 `lan -> wwan` 转发 |
| SOCKS5 通道 | `/etc/hev-socks5-server/main.yml`、`auth.txt` | 仅监听 LAN IP `:10808`（TCP+UDP），开启密码鉴权，设置 `domain-address-type: ipv4` 与 `mark: 0x200` |
| 独立路由与热插拔 | `/etc/iproute2/rt_tables`、`/etc/hotplug.d/iface/99-wwan-socks`、`/etc/rc.local` | 表 `103 wwan_socks` 与 `ip rule pref 29000` 专供 SOCKS5 通道使用，与 `pbr` 解耦；`wwan` 下线时自动置为 `unreachable default` |
| DoH 分流 | `/etc/config/https-dns-proxy`、`/etc/dnsmasq.d/foreign_dns.conf` | 禁用 `dnsmasq_config_update` 自动覆写；`5055` 阿里 DoH 走 `wan`，`5053`/`5054`（`1.12.12.12` / `223.6.6.6`）走 `wwan`，加载精简海外域名清单 |
| 策略路由与开关 | `/etc/config/pbr`、`/etc/pbr/cn_ipv4.txt`、`/usr/share/pbr/pbr.user.*`、`/usr/bin/foreign-split` | 启用 `strict_enforcement=1`、忽略 `tailscale`；本地/校园/CGNAT 放行 -> CN IPv4 集走 `wan` -> 可开关的 LAN 兜底规则走 `wwan` |

---

## 目录结构

```text
.
├── .env.example                          # 参数模板（复制为 .env 后填写，.env 已被 gitignore）
├── .gitignore
├── .gitattributes
├── LICENSE
├── README.md
├── client/
│   └── clash-verge-wwan-dialer.js        # Clash Verge 全局扩展脚本模板（不含敏感凭据）
├── openwrt/
│   ├── install.sh                        # OpenWrt 一键幂等部署脚本
│   ├── rollback.sh                       # 基于 /root/backup_before_dualwan 的一键回滚脚本
│   ├── files/
│   │   ├── etc/hotplug.d/iface/99-wwan-socks
│   │   ├── usr/bin/foreign-split
│   │   └── usr/share/pbr/
│   │       ├── pbr.user.cn_ipv4
│   │       └── pbr.user.lan_foreign
│   └── scripts/
│       └── update-lists.sh               # 更新 CN IPv4 与海外域名清单
└── scripts/
    ├── common.ps1
    ├── deploy.ps1                        # Windows 一键远程部署（及 -Rollback 回滚）脚本
    └── render-client.ps1                 # 从 .env 生成 clash-verge-wwan-dialer.local.js
```

---

## 一键部署方式

### 方式一：Windows 一键远程部署（推荐）

1. 复制参数模板并填写你的路由器地址、密码与新 Wi-Fi 凭据：
   ```powershell
   Copy-Item .env.example .env
   notepad .env
   ```
2. 执行一键部署（自动打包上传 `openwrt/`、在路由器上完成安装验证，并在本地生成 `clash-verge-wwan-dialer.local.js`）：
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\scripts\deploy.ps1
   ```
   > 若路由器已通过 Tailscale 接入，`.env` 中的 `OPENWRT_SSH_HOST` 可直接填路由器的 Tailscale IP；修改 LAN 网段时不会断开 Tailscale 控制会话。

3. 如仅需在本地重新生成客户端脚本而不改动路由器：
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\scripts\render-client.ps1
   ```

### 方式二：直接在 OpenWrt 本机执行

将 `openwrt/` 目录上传至路由器 `/root/dualwan-setup` 后传入参数运行：

```sh
WWAN_SSID="你的新WiFi名称" \
WWAN_KEY="你的新WiFi密码" \
SOCKS5_USER="xbp" \
SOCKS5_PASS="你的强密码" \
OPENWRT_LAN_IP="192.168.38.1" \
OPENWRT_LAN_PREFIX="192.168.38" \
sh /root/dualwan-setup/install.sh
```

---

## Clash Verge 客户端配置

1. 打开 Clash Verge → **订阅（Profiles）** → **全局扩展脚本（Global Extension Script）**（或针对指定订阅启用）。
2. 导入本地生成的 `clash-verge-wwan-dialer.local.js`（未被 Git 追踪，包含你的实际密码与端口）。
3. 生效后代理页末尾会出现 **`wwan-自动`**（`fallback` 分组，`[wwan-out, DIRECT]`）：
   - **连入路由器 Wi-Fi**：`http://connect.rom.miui.com/generate_204` 经 `192.168.38.1:10808` 探活通过，代理流量（含国内中转节点）自动走 `wwan-out`。
   - **离开路由器网络**：30 秒内探活失败后自动切回 `DIRECT`，正常走当前网络代理。
   - **注意**：`fallback` 模式下，如果在宿舍内新 Wi-Fi 自身断网/断电，Clash Verge 同样会回退到 `DIRECT`（走校园网有线）。若需要即使新 Wi-Fi 断网也绝对不走有线，可将模板中的 `type: "fallback"` 改为 `type: "select"` 手动锁定 `wwan-out`。
4. 若同时开启 Clash Verge TUN 模式并远程连接路由器 Tailscale IP，建议在 TUN 绕过列表保留 `100.64.0.0/10`。

---

## 日常运维与回滚

- **切换通用非大陆分流开关**（不影响 Clash Verge 的 `hev-socks5-server` 通道）：
  ```sh
  foreign-split status
  foreign-split off
  foreign-split on
  ```
  也可在 OpenWrt LuCI：**服务 → 策略路由 → 自定义用户包含文件** 中直接勾选/取消 `/usr/share/pbr/pbr.user.lan_foreign` 并保存应用。
- **更新大陆 IP 与海外域名列表**：
  ```sh
  sh /root/dualwan-setup/scripts/update-lists.sh && /etc/init.d/dnsmasq restart && /etc/init.d/pbr restart
  ```
- **一键回滚至安装前状态**：
  ```powershell
  powershell -ExecutionPolicy Bypass -File .\scripts\deploy.ps1 -Rollback
  ```
  或在路由器上直接执行 `sh /root/dualwan-setup/rollback.sh`（自动从 `/root/backup_before_dualwan` 还原）。
