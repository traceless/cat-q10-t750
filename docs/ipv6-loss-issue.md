# WAN IPv6 间歇性丢失：诊断与解决方案（2026-12-22/23）

> 状态：**已实施并验证（2026-12-23）**。自动守护、手动重置、WebUI 开关和部署清理均已上线。
> 旧的 `30-catq10-ipv6` 方案已删除（它会打掉共享 `ccmni`，反而导致 WAN 断网）。

## 本次解决方案摘要

- **问题**：WAN 偶发只拿到 `fe80::`，没有公网 IPv6；该链路没有 RA/DHCPv6，客户端无法自行补齐。
- **结论**：拨号瞬间 modem 只交出 `fe80`，mipc 仍判定拨号成功，并把 `fe80::/64` 当作 WAN 前缀下发。
  重新拨号是实测唯一有效的恢复手段。
- **方案**：守护每 120 秒检查 WAN 是否有非 deprecated 全局 IPv6；连续 2 次缺失自动 `ifup wan`；
  限频 3 次/小时；与 WebUI 手动重置共用拨号锁；WebUI 可随时关闭自动守护。
- **预期恢复时间**：约 2–4 分钟；每次重拨 IPv4 中断约 2–5 秒，IPv6 前缀会变化。
- **代码改动**：新增 `ipv6_guard.lua` / `catq10ipv6`；扩展 `ipv6.lua` / `util.lua` / `api.lua` /
  `api.js` / `network.html` / `network.js` / `deploy.py`；删除 `30-catq10-ipv6`。
- **不解决**：WAN `pending`/down 的 mipc 重试风暴、LAN 前缀单独缺失、运营商长期不下发 IPv6。
- **配置提醒**：`network.wan.iptype` 必须保持 `3`（IPv4/IPv6）；改成 `1` 会直接关闭 IPv6。

## 现象

同一块板子（192.168.8.1，OpenWrt 19.07 / mipc 拨号 / 联通 3gnet）：

- 有时拨号后 WAN 拿到 `2408:8459:xxxx:xxxx::/64`，LAN 分到公网前缀，IPv6 正常
- 有时 WAN 只有 `fe80::...`，LAN 只剩 ULA，**整板没有公网 IPv6**
- 重启/重新拨号后可能恢复，也可能依旧没有
- 已出现过「原本有 IPv6，运行中自己消失，期间没有任何重拨」的情况

## 关键事实（实测）

1. 这条链路**没有 RA，也没有 DHCPv6 服务器**
   - `tcpdump 'icmp6 and (ip6[40]==133 or ip6[40]==134)'` 抓 18 秒：0 个包
   - `odhcp6c` 手动发 SOLICIT 4 次，0 个 ADVERTISE
   - 结论：**客户端侧无法通过 RS/RA 或 DHCPv6 自行获取前缀**，只能依赖 modem 交付
2. modem 上报的 IPv6 地址不可信
   - `mipc_wan_cli --data_call_get` 在 IPv6 正常时**依然**返回 `v6_addr: fe80::...`
   - 同一时刻内核接口上有可用的公网地址，且 `ping6 2400:3200::1` 通
3. `mipc` 协议只在 PDP 激活时读一次 modem 上报值
   - `/lib/netifd/proto/mipc.sh`：`proto_add_ipv6_address "$v6_addr" 128` + `proto_add_ipv6_prefix`
   - 读到全局地址 → 装上；读到 `fe80::` → 什么都不装（且 LAN 也分不到前缀）
   - 脚本内注释也承认：*"Because of PDN may be activated & deactivated soon by modem during IPv6 global address checking"*
4. 固件内还有一条会改 IPv6 的路径（**最可疑**）
   - `crid`（`/usr/bin/crid`，通过 `/usr/lib/libcriwds.so`）会周期性调用 `mipc_wan_cli`
   - 2026-12-22 17:07 的日志里，`mipc_cli` 对**已存在的 ccmni2** 反复执行：
     ```
     set_ipv6_default_route: accept_ra_defrtr → 0
     dump_route: IPv6 gateway found
     main: command: t（这是 crid 的健康检查调用，不是重拨）
     ```
   - `mipc_wan_cli` 二进制内含 `check_global_ipv6_addr` / `get_global_ipv6_addr` / `"No global IPv6 addr"`
   - 同一窗口还有个动态 netifd 接口 `_4` 每 3 秒 up/down 抖动（不在任何 UCI 配置中）
   - 时间线：17:05 查询时 ccmni2 仍有公网地址 → 17:07 这一轮 crid/mipc_cli 之后 → 17:16 首次检查已是「无 IPv6」，**期间没有 `data_call_deact`（无重拨）**

## 运行中消失的推论（暂定）

IPv6 丢失**不是**重拨造成的，也不是运营商断线，而是固件自身的
`crid → mipc_wan_cli → check_global_ipv6_addr` 这条同步路径：当 modem 上报 `fe80::` 时，
它判定「没有全局 IPv6」，不再维持/清掉 WAN 上的全局地址，于是板子失去 IPv6。
由于该链路没有 RA/DHCPv6，内核与客户端都无法自行恢复，只能重新拨号让 modem 重新交付。

## 复现记录（2026-12-22 20:45）

**方法**：停掉 `catq10ipv6` 守护，连续 `ifup wan`，每次等 WAN up 后 8 秒检查 `l3_device` 上是否有非 deprecated 全局 IPv6。

**结果**：第 3 次命中（本轮 1/3；加上此前的守护记录，累计约 2/12）。

命中时现场：

- `ifstatus wan`：`"up": true`、`"pending": false`、`l3_device: ccmni2`、`uptime: 8`
- 接口上只有 `fe80::.../128 scope link`，没有任何全局地址
- `ifstatus` 的 `ipv6-prefix` 是 `fe80::/64`，并且已经 `assigned.lan = fe80::/64`
- `mipc_wan_cli --data_call_get`：`v6_count:1`、`v6_addr: fe80::...`、`v6_gw: fe80::1`
- 日志：
  - `mipc_cli: epoll_event_handle:Timeout to wait for IPv6 event`
  - `netagent: isIpv6Global: not global`
  - `netagent: isNeedNotifyIPv6RemovedToModem: can not found PdnSrcInfo`
  - `netifd: wan: Connect OK`（仍然判定拨号成功）
- 下一次 `ifup wan` 即恢复公网 IPv6（`2408:8459:3810:8441:.../128`）

**结论**：这次复现的是「拨号瞬间 modem 只交 `fe80`，mipc 把 `fe80` 当 WAN 前缀并下发给 LAN」的分支，
与关键事实 3 一致。它和「运行中 IPv6 自己消失」是两个不同入口，后者仍缺直接证据。

## 缺的证据（运行中消失）

拨号瞬间的竞态已经复现（见上节）。仍缺的是「原本有 IPv6，运行中自己消失」这个入口的直接证据：
没有抓到「地址被删除」这个动作本身（`mipc_cli` 日志里没有对应行，只有二进制字符串）。
要定案需要：在地址消失瞬间记录 **谁调用了 mipc_wan_cli / netifd 做了什么 / 地址前后对比**。

建议的下一步（尚未实施）：

1. 装只读监控（log + `ip -6 monitor address` 或 5 秒采样），写 `/data/catq10/ipv6-watch.log`
2. 复现一次，确认是 `crid` 的定时检查触发，还是 `_4` 接口抖动触发
3. 如果确认是 `crid`：评估能否禁用该 IPv6 同步（风险：影响原厂 Flutter 首页的 IPv6 展示）
4. 备选缓解：让守护在「重拨后仍无 v6」时做 30 秒级快速重试（当前要等 2 个 120 秒周期）

## 已尝试的修复手段与实测结果

`ifup wan`（等价于重新激活 PDP）是唯一有效的恢复动作：

| 场景 | 结果 |
|---|---|
| 手动重拨 4 次 | 4/4 拿到新公网 IPv6 |
| 守护自动重拨 1 次（17:18:44） | ❌ 落在竞态窗口，装不上 |
| 连续 5 次重拨压测 | 5/5 成功，耗时 1–12 秒，IPv4 中断约 2 秒 |
| 2026-12-22 20:45 受控压测 | 3 次中 1 次缺失，下一次重拨恢复 |

合计 **10/12 成功**；失败的都是「modem 在拨号瞬间还没交出 IPv6」的竞态。

副作用：每次重拨都会换前缀，`br-lan` 上会累积若干 `deprecated` 旧前缀（约 2 小时后自动过期）。

## 解决方案

目标：**在不影响 IPv4 的前提下，让偶发缺失公网 IPv6 的 WAN 自动恢复**，同时避免任何“清理客户端”式操作碰到共享的 `ccmni` 设备。

### 设计原则

1. 只触发重拨，不直接操作 `ccmni` / `odhcp6c`。`ifup wan` 是实测唯一有效的恢复动作（10/12 成功）。
2. 只在 WAN 真正 `up` 时判定缺失；WAN 自己在重试时守护不插手，避免和 netifd 叠加重拨。
3. 守护、WebUI 手动重置、未来自动化共用一把拨号锁，任何时刻只允许一个 `ifup wan`。
4. 有明确的重拨预算：连续 2 次缺失才动作、45 秒冷却、3 次/小时、限频后逐步退避。
5. 可关闭、可观测：WebUI 开关 + 状态文件 + `logger -t catq10-ipv6` 日志。

### 代码改动清单

| 文件 | 类型 | 改动 |
|---|---|---|
| `device/usr/lib/catq10/ipv6_guard.lua` | 新增 | 守护主逻辑：检测、限频、退避、加锁、重拨 |
| `device/etc/init.d/catq10ipv6` | 新增 | procd 服务，开机启动、异常拉起 |
| `device/usr/lib/lua/catq10/ipv6.lua` | 修改 | 状态查询、手动重置、守护开关；排除 deprecated |
| `device/usr/lib/lua/catq10/util.lua` | 修改 | 新增 `lock_dir` / `unlock_dir` 目录锁 |
| `device/api.lua` | 修改 | 注册 `ipv6_guard_set` |
| `web/js/api.js` | 修改 | 新增 `ipv6GuardSet()` |
| `web/views/network.html` | 修改 | WAN IPv6 卡片 + 自动守护开关 |
| `web/js/views/network.js` | 修改 | 状态回填与开关交互 |
| `tools/deploy.py` | 修改 | 部署/回滚清理旧 hotplug；回滚停止守护；新增 `--port` |
| `device/etc/hotplug.d/iface/30-catq10-ipv6` | 删除 | 移除 `killall odhcp6c` 触发源 |

### 判定流程

```
每 120 秒：
  守护关闭                    → 只上报状态，不动作
  WAN 不是 up                 → 跳过，交给 netifd 自己的重试
  l3_device 有非 deprecated
  的全局 IPv6                 → miss 清零
  否则                        → miss + 1
  miss >= 2 且距上次重拨 >= 30 秒 且 1 小时内 < 3 次：
      拿锁 → 再确认守护开启且 WAN up → ifup wan → 冷却 45 秒
  超过 3 次/小时              → 限频，检查间隔逐步拉长到最长 600 秒
```

### 自动修复时间线

| 时间 | 动作 |
|---|---|
| T+0 | 发现 WAN up 但没有非 deprecated 全局 IPv6，`miss=1` |
| T+120s | 仍然缺失，`miss=2`，拿锁后执行一次 `ifup wan` |
| T+165s | 冷却 45 秒后复查 |
| 成功 | 公网 IPv6 恢复，`miss` 清零，回到 120 秒巡检 |
| 仍失败 | 再等 2 个周期重试；最多 3 次/小时，之后退避到最长 600 秒 |

### 组件与职责

| 组件 | 职责 | 关键安全点 |
|---|---|---|
| `ipv6_guard.lua` | 周期检测 + 自动重拨 | 只在 WAN up 时判定；排除 deprecated；限频/退避；拿锁后再确认一次 |
| `catq10ipv6` | procd 服务 | 开机启动、异常拉起；支持 `enable/disable/stop` |
| `ipv6.lua` | WebUI 后端接口 | 状态查询、手动重置、守护开关；手动重置同样走锁 |
| `util.lock_dir` | 共享目录锁 | `mkdir` 原子锁 + 180 秒过期，避免并发拨号 |
| WebUI「WAN IPv6」卡片 | 状态展示 + 操作 | 显示 WAN 地址、LAN 前缀、守护状态、近 1 小时重拨次数；开关即时生效 |
| `deploy.py` | 部署/回滚 | 部署和回滚都清理旧 hotplug；回滚停止并删除守护 |

### 状态文件

| 路径 | 内容 |
|---|---|
| `/tmp/cq10_ipv6.state` | `enabled` / `miss` / `redials_1h` / `last_redial` / `fail_streak` |
| `/data/catq10/ipv6.json` | 守护开关，`{"guard":true/false}`，重启后保留 |
| `/var/lock/cq10_wan_redial.lock` | 守护与手动重置共用的拨号锁 |
| `/tmp/cq10_ipv6.manual` | 最近一次手动重置时间戳 |

### 手动操作

- WebUI：网络 → WAN IPv6 → 「重置 IPv6」或「自动守护」开关。
- 命令行单次重拨：

```sh
ifup wan
```

- 如果 WAN 卡在 `pending`（mipc 重试风暴），按顺序执行：

```sh
ifdown wan
killall mipc_wan_cli
mipc_wan_cli --data_call_deact_apn 3gnet
ifup wan
```

注意：不要 `killall odhcp6c`，也不要直接 `ip link set ccmniX down`。

### 验收标准

- 部署后 `catq10ipv6` 为 enabled 且进程在运行
- WAN 有非 deprecated 公网 IPv6 时 `miss=0`，守护不触发重拨
- 缺失连续 2 个周期后自动执行一次 `ifup wan`，恢复后 `miss` 清零
- WebUI 关闭守护后只上报状态，不再自动重拨
- 守护和手动重置不会并发执行 `ifup wan`
- 设备上不存在旧 hotplug，且没有残留 `odhcp6c`

### 配置提醒：iptype 与 mode

| 选项 | 值 | 含义 |
|---|---|---|
| `network.wan.iptype` | 3 | IPv4/IPv6（当前值，正确） |
| | 1 | 仅 IPv4（会关闭 IPv6） |
| | 2 | 仅 IPv6（会关闭 IPv4） |
| `network.wan.mode` | 1 / 未设置 | Routing（默认） |
| | 2 | Bridge |

LuCI 的「IP Type」就是 `iptype`。不要把它改成 `1` 来修 IPv6；`mode` 是路由/桥模式，与 IPv6 获取无关。

### 本次验证结果

- 2026-12-22 20:45 受控压测：连续重拨 3 次，1 次命中「WAN up 但只有 `fe80`」；下一次 `ifup` 恢复公网 IPv6。
- 守护重启后 `miss=0`；开关写入/读取正常。
- 部署验证：前端、API 登录、状态数据、LuCI 菜单全部通过。
- 旧故障复现：手动 kill 旧 hotplug 留下的 `odhcp6c`，WAN 立即进入 `ccmniX is down & re-connect`，
  证明删除 `30-catq10-ipv6` 是必要的。
- 恢复后：WAN IPv4 + IPv6 都有，默认路由正常，无残留 `odhcp6c`。
- 部署版本：`V1.0.0-r36`。

### 边界与未解决项

- 如果运营商长时间不下发 IPv6，重拨也无效；守护会限频，避免无限打断 IPv4。
- 守护**不处理** mipc 重试风暴：那种场景 WAN 是 `pending`，按设计守护不会插手，需要人工/运维执行
  “停 wan → killall mipc_wan_cli → `data_call_deact` → 单次 `ifup`”。本次是通过移除触发源来避免。
- 没有修改固件 `mipc.sh`。它的缺陷是：接口被置 DOWN 后，对已激活 PDP 再次 `data_call_act`
  不会触发 netagent 重新打开接口；彻底修复需要改固件，风险更高。
- 每次重拨会换前缀，`br-lan` 会累积 deprecated 旧前缀（约 2 小时过期）；守护和状态展示都已排除。

### 本次部署内容

- 部署版本：`V1.0.0-r36`（2026-12-22/23）
- 代码提交：`270787a`（`修复 WAN 偶发无公网 IPv6 并移除会打挂 WAN 的 hotplug`）
- `device/usr/lib/catq10/ipv6_guard.lua` + `device/etc/init.d/catq10ipv6`
  每 120 秒检查 WAN 是否有全局 IPv6；连续 2 次缺失则 `ifup wan`；限频 3 次/小时；状态写 `/tmp/cq10_ipv6.state`
  - 只在 `wan up` 且拿到 `l3_device` 时判定缺失；wan 自己在重试时不插手，避免叠加 ifup
  - 与 WebUI 手动重置共用 `/var/lock/cq10_wan_redial.lock`，防止并发拨号
  - 排除 `deprecated` 地址，避免旧前缀被误判为正常
  - WebUI「网络」页可关闭自动守护；关闭后只上报状态，不自动重拨
- WebUI「网络」页新增「WAN IPv6」卡片：状态、LAN 前缀、守护状态、近 1 小时重拨次数 + 「重置 IPv6」按钮
- 相关接口：`api.lua` 的 `ipv6_status` / `ipv6_reset` / `ipv6_guard_set`，前端 `CQAPI.ipv6Status()` / `ipv6Reset()` / `ipv6GuardSet()`

## 已移除的旧方案

- `device/etc/hotplug.d/iface/30-catq10-ipv6` 已删除。它假设“发 RS 能拿到 RA 前缀”，但本链路
  没有 RA、也没有 DHCPv6 服务器（见上方关键事实 1），脚本没有收益；同时它的 `killall odhcp6c`
  会误杀 netifd 为 `wan6` 或其他接口启动的客户端，可能把共享的 `ccmni` 设备置为 DOWN，
  触发 mipc 的 `ccmniX is down & re-connect` 重试风暴。
- `tools/deploy.py` 在部署和回滚时都会清理设备上遗留的 `/etc/hotplug.d/iface/30-catq10-ipv6`。
- 复现验证：在板子上手动 kill 掉旧 hotplug 留下的 `odhcp6c` 后，WAN 立即出现 `ccmniX is down & re-connect` 重试循环，
  说明 `killall odhcp6c` 会连带打掉共享 `ccmni` 设备，是本次断网的触发点。

## 相关历史事实（避免重复排查）

- `network.wan6`（`proto dhcpv6` + `ifname 'ccmni'`）是原厂遗留配置，`ifstatus wan6` 报 `NO_DEVICE`，
  从未运行过，也没有可用设备可指（数据口是动态的 ccmniN）。**删掉它不影响任何功能。**
- 数据口序号每次重拨都会变（ccmni1/2/3 轮换），任何写死设备名的方案都会失效。
- 手动给 `ccmni` 加 `fe80::/128` 不会触发 RA（该链路无 RA），无法用来骗出前缀。
- 板子上的临时 IPv4 看护 `/tmp/cq10_guard.sh`（IPv4 连续 3 次探测失败 → `ifup wan`，6 次 → reboot）
  只在 `/tmp`，重启即消失；确认不需要时可 `kill $(cat /tmp/cq10_guard.pid)`。
