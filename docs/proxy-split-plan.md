# Cat Q10 分流插件（mihomo）开发计划

> 版本：v1.0（评审稿）
> 日期：2026-12-10
> 设备：Compal Cat_Q10 / HT63 / MT6890（aarch64）
> 固件：OpenWrt 19.07-SNAPSHOT `r0+11075-7943205`，内核 4.19.205
> 目标形态：mihomo 核心 + 现有 `/app/` 控制台集成，全家 TCP 透明代理分流
> 状态：方案评审通过，待 P0 可行性验证（需订阅/节点）

---

## 1. 背景与目标

### 1.1 目标

在 Cat Q10 上增加「分流」能力：局域网客户端的 TCP 流量按规则走代理或直连，DNS 同步分流，管理入口复用现有控制台。

- 国内域名/IP 直连，其余走代理节点
- 支持节点组、延迟测试、订阅更新
- 全家设备统一生效，无需逐台配置
- 全部改动可一键回滚，不影响厂商 Flutter 首页与 LuCI

### 1.2 明确边界

| 项目 | 结论 | 原因 |
|---|---|---|
| 多 WAN / 链路负载均衡 | 不做 | 本机只有单 5G WAN `ccmni2`，无第二出口 |
| UDP 全量代理（QUIC/游戏） | 首期不做 | 无 TPROXY，需 TUN 改默认路由，风险高；P3 再评估 |
| 替换厂商首页 `/` | 不做 | 沿用既有约定，仅挂在 `/app/` |
| 修改 mtd / 只读分区 | 不做 | 所有新增文件只落 overlay 与 `/data` |
| 引入 nftables / bash 依赖 | 不做 | 设备无 nft、无 bash，仅用 iptables legacy + ash |

### 1.3 名词

- **REDIRECT 模式**：iptables nat 把 TCP 连接重定向到本机代理端口，只处理 TCP，不改默认路由。
- **TUN 模式**：创建虚拟网卡接管路由，支持 TCP+UDP，但会改变全局路由，首期不启用。
- **fail-open**：核心异常时自动撤掉拦截规则，保证不断网。

---

## 2. 设备实测基线（方案依据）

以下均为 2026-12-10 在 `192.168.1.1` 实测结论。

| 项 | 实测结果 | 对方案的影响 |
|---|---|---|
| 架构 | `aarch64_cortex-a55_neon-vfpv4`，musl | Go 静态二进制可直接运行 |
| 内核 | 4.19.205 | 支持 TUN；无 nft |
| TUN | `/dev/net/tun` 存在，`ip tuntap add` 实测成功 | TUN 模式技术可行（P3 备选） |
| TPROXY | 无 `xt_TPROXY.ko`、无 `xt_socket.ko`，iptables 报 `unknown option --on-port` | **PassWall 经典 TPROXY 方案不可行** |
| REDIRECT | `xt_REDIRECT` 已加载，fw3 正在使用 | TCP 重定向可行 |
| ipset | `ipset 7.3` 已安装，内核协议 v6（兼容） | 可做 IP/设备白名单 |
| nftables | 未安装 | 仅 iptables legacy |
| opkg 源 | 19.07-SNAPSHOT 官方源 503 | **不能在线装包**，只能手工投放二进制 |
| overlay | 65.8MB，剩 57.8MB | 只放启动脚本，核心与规则放 `/data` |
| `/data` | 195.6MB，剩 187.7MB | 核心、配置、规则集、日志 |
| 内存 | 645MB 总，可用约 390MB，swap 226MB | 单核心足够 |
| WAN | `ccmni2`，MTU 1400，CGNAT `10.23.0.247/28` | 需保留 MSS clamp，注意 MTU |
| 防火墙 | fw3，nat/mangle 已有 `qos_Default` 等自定义链 | 新增独立链，避免污染既有规则 |
| Web | uhttpd 单实例 `:80`，docroot `/www_phoneapp`，Lua CGI 可执行 | UI/API 直接复用，无需新端口 |
| 运行库 | curl / wget / tar / gzip / ipset / sqlite3 可用；无 bash、无 unzip | 脚本用 ash；订阅下载用 curl |
| DNS | dnsmasq 2.80，上游来自 `/tmp/resolv.conf.auto` | 需改造上游指向 mihomo DNS |

---

## 3. 选型评审结论

| 方案 | 分流能力 | 改造量 | 主要风险 | 结论 |
|---|---|---|---|---|
| **mihomo + REDIRECT + 现有控制台** | 强：域名/IP/设备分流、规则集、订阅、策略组、fake-ip | 中 | 低-中 | **采用** |
| sing-box + 控制台 | 强，但需手写 JSON，订阅与规则维护成本高 | 中高 | 中 | 备选 |
| 移植 ShellCrash | 强（内置多核心） | 中 | 中高：busybox/19.07 适配、脚本假设 tproxy、升级不可控 | 不采用 |
| 移植 PassWall2 | 强 | 高：需 SDK 交叉编译整套依赖，且本机无 TPROXY | 高 | 不采用 |
| v2rayA | 中：规则分流弱 | 高：核心 + Go 服务 + 前端，资源占用大 | 中高 | 不采用 |
| 旁路由（PVE） | 强 | 低，不动 CPE | 需改局域网网关/DHCP | 零风险备选，保留 |

采用 mihomo 的核心理由：

1. 单文件 Go 静态二进制，适配 musl/aarch64，不依赖 opkg；
2. 原生支持 REDIRECT，绕开本机缺失 TPROXY 的限制；
3. 自带 REST API（`external-controller`），现有 Lua CGI 可直接反代，UI 改造成本低；
4. 规则分流、订阅、策略组、fake-ip DNS 均为成熟能力。

---

## 4. 目标架构

```text
LAN 客户端（网关/DNS = 192.168.1.1）
        │
        ▼
   br-lan
        │
        ├─ TCP ── iptables nat PREROUTING
        │            └─ 自定义链 CQ10_PROXY
        │                 └─ REDIRECT → 127.0.0.1:7892 (mihomo redir-port)
        │
        ├─ UDP/53 ─ dnsmasq :53
        │            └─ 上游 127.0.0.1#5353 (mihomo DNS, fake-ip)
        │
        └─ UDP 其他 ─ 直连（首期不代理）

mihomo
  ├─ 规则分流：DIRECT / 策略组 → 节点
  ├─ REST 127.0.0.1:9090 ← Lua CGI 反代 ← /app/#/proxy
  └─ 出口 ccmni2 (MTU 1400)
```

数据流要求：

- 只有 `-i br-lan` 的流量进入 `CQ10_PROXY`，CPE 自身流量、厂商 OTA、cricli 不受影响；
- 私网、回环、组播、保留地址直接 RETURN，避免内网访问被劫持；
- DNS 与代理入口都只监听 `127.0.0.1`，不新增对外端口。

---

## 5. 详细设计

### 5.1 文件落点

```text
/data/catq10/proxy/                  # 持久化根目录（/data 空间充足）
├── bin/mihomo                       # 核心二进制，chmod 755
├── config.yaml                      # 主配置，chmod 600
├── rules/                           # 规则集（mrs/yaml），可在线更新
├── providers/                       # 订阅缓存
├── logs/mihomo.log                  # 运行日志（按大小轮转）
└── state.json                       # UI 侧状态（模式、所选节点、订阅信息）

/etc/init.d/catq10proxy              # procd 服务（overlay）
/usr/lib/catq10/proxy.sh             # 启停、规则应用/撤销、健康检查（overlay）
/www_app/js/pages/proxy.js   # 前端页面（overlay）
/www/cgi-bin/api.lua                 # 新增 proxy_* 动作（覆盖部署，需先备份）
```

原则：

- 二进制与规则集放 `/data`，不占 overlay；
- 所有配置含订阅凭据，权限 600；
- 覆盖 `api.lua` 前先备份到 `/data/catq10/backup/<时间戳>/`。

### 5.2 核心版本策略

- 来源：MetaCubeX/mihomo 官方 release，资产 `mihomo-linux-arm64-vX.Y.Z.gz`；
- 固定版本号，写入本文档与 `state.json`，不自动升级；
- 上传流程：本机下载 → `gzip -d` → scp 到 `/data/catq10/proxy/bin/mihomo` → `chmod 755`；
- 校验：`mihomo -v` 与本机 `sha256` 比对，失败不替换旧版本。

### 5.3 配置模板（关键字段）

```yaml
mixed-port: 7890            # 可选，仅本机调试用
redir-port: 7892            # 透明代理入口
allow-lan: false
bind-address: 127.0.0.1
mode: rule
log-level: info
external-controller: 127.0.0.1:9090
secret: "<随机 32 位>"
unified-delay: true

dns:
  enable: true
  listen: 127.0.0.1:5353
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    - "*.lan"
    - "*.local"
    - "localhost.ptlogin2.qq.com"
  default-nameserver:
    - 223.5.5.5
    - 119.29.29.29
  nameserver:
    - 223.5.5.5
    - 119.29.29.29
  fallback:
    - "https://1.1.1.1/dns-query"
    - "https://dns.google/dns-query"

profile:
  store-selected: true
  store-fake-ip: true

proxy-providers:
  main:
    type: http
    url: "<订阅地址，Clash YAML>"
    interval: 86400
    path: ./providers/main.yaml
    health-check:
      enable: true
      url: https://www.gstatic.com/generate_204
      interval: 300

proxy-groups:
  - name: PROXY
    type: select
    use: [main]
  - name: AUTO
    type: url-test
    use: [main]
    url: https://www.gstatic.com/generate_204
    interval: 300

rules:
  - GEOIP,LAN,DIRECT,no-resolve
  - GEOIP,CN,DIRECT
  - MATCH,PROXY
```

说明：

- 订阅仅支持 **Clash YAML**；普通 base64 订阅需先经 subconverter 转换，转换器不放在 CPE 上（P2 提供说明，不做内置转换）。
- 规则集优先用 `.mrs` 格式，内存与空间占用更低。
- `GEOIP,LAN` 与私网 RETURN 双重兜底。

### 5.4 iptables 规则

新增独立链，跳转只针对 `br-lan`：

```bash
iptables -t nat -N CQ10_PROXY
iptables -t nat -A PREROUTING -i br-lan -j CQ10_PROXY

# 私网/保留地址直连
for net in 0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 \
           169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 \
           224.0.0.0/4 240.0.0.0/4; do
  iptables -t nat -A CQ10_PROXY -d "$net" -j RETURN
done

iptables -t nat -A CQ10_PROXY -p tcp -j REDIRECT --to-ports 7892
```

UDP 处理（首期）：

- 其余 UDP 直连；
- 可选策略：丢弃 `udp/443` 强制浏览器/应用回退 TCP。默认**不启用**，避免部分应用无提示超时；改为在 UI 中提供开关。

规则撤销顺序：先 `-D PREROUTING` 跳转，再 `-F CQ10_PROXY`，最后 `-X CQ10_PROXY`，避免短暂空链。

### 5.5 DNS 方案

首选方案（显式、易回滚）：

1. `uci set dhcp.@dnsmasq[0].noresolv='1'`
2. `uci add_list dhcp.@dnsmasq[0].server='127.0.0.1#5353'`
3. 保留 `server=/lan/` 与本地域名规则
4. `uci commit dhcp && /etc/init.d/dnsmasq restart`

回滚：`noresolv=0`，删除该 `server` 条目，重启 dnsmasq。

备选方案（不改 dnsmasq 配置）：在 `CQ10_PROXY` 链中 DNAT `udp/53` 到 `192.168.1.1:5353`。仅在 dnsmasq 改动与厂商脚本冲突时使用。

注意：

- mihomo DNS 必须监听 `127.0.0.1:5353`，避免与 dnsmasq 抢占 53；
- `default-nameserver` 必须为可直连的国内 DNS，防止启动阶段解析失败；
- fake-ip 段 `198.18.0.1/16` 与现有网段无冲突。

### 5.6 服务与启动时序

`/etc/init.d/catq10proxy` 使用 procd：

```sh
start_service() {
  # 1) 等待 ccmni2 默认路由，最多 60s
  # 2) 启动前配置校验：mihomo -t -f config.yaml
  # 3) 启动 mihomo，等待 127.0.0.1:9090/version 健康
  # 4) 健康通过后才应用 iptables 与 DNS 改造
}
```

procd 参数建议：`respawn 3600 5 5`（5 秒内失败 5 次则暂停），避免疯狂重启。

启动失败策略：**不应用拦截规则**，保持直连，UI 显示「核心启动失败」。

### 5.7 fail-open 与看护

- procd 负责进程级重启；
- 独立看护循环每 30 秒检查 `9090/version`：
  - 连续 3 次失败：撤销 iptables 跳转 + 还原 dnsmasq 上游（fail-open）；
  - 核心恢复健康后：重新应用规则；
- 看护日志写 `/data/catq10/proxy/logs/watchdog.log`。

这样避免「核心挂了但 REDIRECT 还在」导致全家 TCP 连接被拒。

### 5.8 UI 设计

入口：`/app/#/proxy`，左侧导航新增「分流」。

| 区块 | 内容 | 数据来源 |
|---|---|---|
| 状态卡 | 核心运行、模式、当前节点、连接数、上下行 | `proxy_status` |
| 模式 | 规则 / 全局 / 直连 | `proxy_mode`（POST） |
| 策略组 | 组列表、当前选中、延迟测试 | mihomo `/proxies`、`/proxies/{name}/delay` |
| 订阅 | 地址、上次更新时间、立即更新 | `proxy_sub_*` + mihomo provider API |
| 规则 | 规则集开关、自定义规则、生效顺序 | 配置生成 + `proxy_rules_*` |
| 连接 | 最近 N 条（主机、规则、链路、流量） | mihomo `/connections` |
| 日志 | 最近 200 行 | `/data/catq10/proxy/logs/mihomo.log` |

约束：

- 所有写接口 POST，CSRF token 放 body `_csrf`（uhttpd 不透传自定义头）；
- 复用现有 `sysauth` 会话，不新增登录；
- mihomo secret 仅后端持有，前端不接触；
- 页面隐藏时暂停轮询，避免无谓请求。

### 5.9 API 契约（新增动作）

| m | 方法 | 参数 | 说明 |
|---|---|---|---|
| `proxy_status` | GET | - | 服务状态、模式、节点、连接数、版本 |
| `proxy_mode` | POST | `mode=rule\|global\|direct` + `_csrf` | 切换模式并持久化 |
| `proxy_select` | POST | `group`、`name` + `_csrf` | 选择策略组节点 |
| `proxy_delay` | POST | `name` + `_csrf` | 单节点延迟测试 |
| `proxy_sub_get` | GET | - | 订阅地址（脱敏）与更新时间 |
| `proxy_sub_set` | POST | `url` + `_csrf` | 保存订阅并校验格式 |
| `proxy_sub_update` | POST | - + `_csrf` | 触发订阅更新 |
| `proxy_rules_get` | GET | - | 规则集与自定义规则 |
| `proxy_rules_set` | POST | `rules` + `_csrf` | 保存自定义规则并热重载 |
| `proxy_conns` | GET | `limit` | 活动连接 |
| `proxy_logs` | GET | `lines` | 最近日志 |
| `proxy_restart` | POST | - + `_csrf` | 重启核心并重新应用规则 |

错误约定沿用现有接口：`{ok:false, error:"中文原因"}`。

### 5.10 审计

以下操作写入 `/data/catq10/audit.log`（沿用现有 JSONL 与 100 条上限）：

- `proxy.start` / `proxy.stop` / `proxy.restart`
- `proxy.mode`（旧值 → 新值）
- `proxy.select`（策略组、节点）
- `proxy.sub_set`（地址脱敏）
- `proxy.rules_set`（规则条数）

### 5.11 资源预算

| 项 | 预估 | 余量 |
|---|---|---|
| 磁盘（/data） | 二进制约 30MB + 规则集 10–40MB | 187MB 可用，充足 |
| 磁盘（overlay） | 脚本 + 前端页面 < 200KB | 57.8MB 可用 |
| 内存 | 核心 RSS 60–120MB，峰值约 150MB | 可用约 390MB + swap |
| CPU | 空闲接近 0，测速/大流量时单核占用上升 | 4×A55，可接受 |

---

## 6. 里程碑

### P0 · 可行性验证（需订阅/节点）

| 项 | 内容 | 验收 |
|---|---|---|
| 手工运行 | 二进制上传 `/data`，最小配置单节点启动 | `mihomo -v` 正常，`9090/version` 可访问 |
| 透明代理 | 手工加 `CQ10_PROXY` 链 | LAN 客户端 `curl ip.sb` 显示节点 IP |
| 分流 | 国内站点直连、国外走节点 | 规则日志与预期一致 |
| DNS | dnsmasq 上游指向 5353 | 域名解析正常，无环路 |
| fail-open | kill 核心 | 10 秒内恢复直连上网 |
| 回滚 | 执行撤销命令 | 设备与验证前一致 |

### P1 · 常驻与运维

- `catq10proxy` procd 服务、启动等待 WAN、健康检查后应用规则
- 看护与 fail-open 自动化
- `deploy.sh` 支持投递核心/配置/服务
- 一键回滚脚本（停服务 + 撤链 + 还原 DNS + 删文件）
- 重启设备后自动恢复并验证

### P2 · 控制台集成

- 「分流」页面与 12 个 API 动作
- 订阅保存/更新、节点切换、延迟测试、连接与日志
- 审计接入
- 浏览器验证无 JS 报错、移动端可用

### P3 · 增强（按需）

- 按设备/IP 白名单分流（ipset `CQ10_PROXY_SRC`）
- 自定义规则编辑与规则集在线更新
- 分流流量统计
- UDP 需求明确后再评估 TUN 模式（含路由排除、防火墙 zone、厂商流量绕行）

---

## 7. 测试计划

| 类型 | 用例 | 期望 |
|---|---|---|
| 功能 | LAN 客户端访问国外站点 | 走节点，出口 IP 为节点 |
| 功能 | 国内站点/局域网设备互访 | 直连，不经过核心 |
| 功能 | DNS 解析国内外域名 | 正常返回，fake-ip 映射正确 |
| 功能 | 切换节点、模式 | 立即生效并持久化 |
| 异常 | kill 核心 / 核心崩溃 | fail-open，自动恢复直连 |
| 异常 | 订阅地址不可达 | 保留旧配置，UI 明确报错 |
| 异常 | dnsmasq 重启 | 客户端短时解析失败后自动恢复 |
| 异常 | 断网（无 5G） | 核心不崩溃，恢复后自动可用 |
| 回归 | Flutter 首页 `/`、LuCI、`/app/` 其他页 | 均正常 |
| 回归 | cricli / 短信 / 测速 | 不受影响 |
| 回滚 | 执行回滚脚本 | 无残留链、无残留进程、DNS 还原 |
| 安全 | 未登录/无 CSRF/跨站 Origin | 401 / 403 |
| 安全 | 外部访问 9090 | 不可达（仅 127.0.0.1） |

---

## 8. 回滚方案

```bash
/etc/init.d/catq10proxy stop
iptables -t nat -D PREROUTING -i br-lan -j CQ10_PROXY 2>/dev/null
iptables -t nat -F CQ10_PROXY 2>/dev/null
iptables -t nat -X CQ10_PROXY 2>/dev/null

uci set dhcp.@dnsmasq[0].noresolv='0'
uci del_list dhcp.@dnsmasq[0].server='127.0.0.1#5353'
uci commit dhcp
/etc/init.d/dnsmasq restart

rm -rf /data/catq10/proxy
rm -f /etc/init.d/catq10proxy /usr/lib/catq10/proxy.sh
rm -f /www_app/js/pages/proxy.js
```

补充：

- `api.lua` 为覆盖部署，部署前备份到 `/data/catq10/backup/<时间戳>/`，回滚时还原；
- 回滚后验证：`iptables -t nat -S | grep CQ10` 为空、`ps | grep mihomo` 为空、`/app/` 其他页面正常。

---

## 9. 风险与对策

| 风险 | 影响 | 对策 |
|---|---|---|
| 核心崩溃但规则仍在 | 全家 TCP 被拒 | 看护检测 + 自动撤规则 + procd 重启 |
| TUN 默认路由影响厂商业务 | OTA/遥测异常 | 首期不用 TUN；P3 使用 `route-exclude-address` 与仅 LAN 策略路由 |
| DNS 改造导致解析异常 | 全网上网异常 | 启动前备份 uci；失败自动还原；保留国内 DNS |
| 订阅格式不兼容 | 无法导入节点 | 仅支持 Clash YAML，文档说明转换方式 |
| overlay 空间耗尽 | 更新失败 | 核心/规则放 `/data`，部署前检查剩余空间 |
| MTU 1400 导致大包异常 | 部分站点卡顿 | 保留 fw3 MSS clamp；TUN 阶段设 mtu 1400/1380 |
| 管理面弱口令 | 未授权操作 | 本次不扩大暴露面；建议尽快改密（既有待办） |
| 订阅凭据泄露 | 节点被盗用 | 配置 600、页面脱敏、日志不打印完整 URL |
| 规则集更新失败 | 分流不准 | 保留本地旧规则，UI 提示失败原因 |

---

## 10. 待确认事项

1. **订阅/节点**：P0 必须有可用出口，请提供 Clash YAML 订阅或单个测试节点。
2. **规则口径**：默认 `GEOIP,CN,DIRECT` + 其余代理；是否需要额外的域名白名单/黑名单。
3. **UDP/QUIC**：首期是否启用「丢弃 udp/443 强制回退 TCP」开关。
4. **设备范围**：是否首期就限定部分设备走代理（ipset 白名单）。
5. **核心版本**：是否固定某个 mihomo 版本，或允许后续手动升级。

---

## 附录 A · 实测证据摘要

```text
uname -a            → Linux Cat_Q10 4.19.205 aarch64
DISTRIB_ARCH        → aarch64_cortex-a55_neon-vfpv4
iptables --version  → 1.8.3 (legacy)
nft                 → not found
lsmod               → ip_set 已加载，xt_set 可用
/lib/modules         → 无 xt_TPROXY.ko、无 xt_socket.ko
iptables TPROXY      → unknown option "--on-port"
ip tuntap add        → 成功
df -h /data          → 195.6M，可用 187.7M
df -h /overlay       → 65.8M，可用 57.8M
free -m              → total 645136KB，available 约 390MB
ip route             → default via 10.23.0.248 dev ccmni2
ip -4 addr           → ccmni2 10.23.0.247/28，br-lan 192.168.1.1/24
ps                   → dnsmasq 2.80、uhttpd 单实例 :80
```

## 附录 B · 相关文档

- 设备与控制台基线：[development-plan.md](./development-plan.md)
- 待办与优化：[backlog.md](./backlog.md)
