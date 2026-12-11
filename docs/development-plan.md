# Cat Q10（Compal HT63）WebUI 管理后台 · 开发计划

> 版本：v1.0
> 设备：Compal Cat_Q10 / 项目号 HT63 / SoC MT6890（Dimensity 700）
> 固件：OpenWrt 19.07-SNAPSHOT `r0+11075-7943205`，软件版本 `RMLN1.00.01.043_0000`
> 前端组件库：Tabler（Bootstrap 5.3，dark 主题，自托管）
> 文档状态：方案定稿，M0–M4 已交付，M5 与 P5 功能移植已完成

---

## 0. M0 实施状态（2026-12-09）

M0（骨架 + 登录 + 仪表盘数据打通）已完成并部署到设备：

| 项 | 结果 |
|---|---|
| 访问地址 | `http://192.168.1.1/app/` |
| LuCI 入口 | 系统菜单新增「Cat Q10 控制台」，点击跳转 `/app/` |
| 登录 | 使用 `admin / admin`，与 LuCI 共用 ubus session |
| 前端 | Tabler `1.0.0-beta24` + Tabler Icons `3.19.0`，全部自托管于 `/www_app/vendor/` |
| 后端 | `/www/cgi-bin/api.lua`，实测 `whoami / login / logout / status` 正常 |
| 验证 | 未登录 401、登录成功、状态数据正确、LuCI 入口 200、回滚后 404 |
| 回滚 | `./rollback.sh` 已实测成功，不影响 Flutter 首页与 LuCI |
| 已知性能 | `status` 单次约 0.64s（9 次 cricli/atcli 进程调用）；M1 将合并数据源并加 2s 服务端缓存 |

### 0.1 M1 实施状态（2026-12-09）

| 能力 | 状态 |
|---|---|
| 邻区列表 | 已接入 `AT+ECELL`，返回服务小区 + 全部邻区的 PCI/ARFCN/RSRP/SINR |
| 网络模式 | 仅 4G（16）/ 仅 5G（64）/ 4G+5G（80），走 `cricli set_pref_rat` |
| 90 秒自动回滚 | 已实现：切换前记录原值，后台任务 90s 后自动还原；页面提供倒计时、「保持」「立即还原」 |
| 解除小区锁 | `cricli cell_band_whitelist "0" "0"`，带确认弹窗 |
| AT 终端 | `atcli` 执行，仅允许 `AT` 开头指令，带快捷命令按钮 |
| 验收 | API 全链路测试通过；浏览器验证邻区表、ATI 输出、解除锁弹窗均正常 |

> 说明：uhttpd 不把自定义请求头传给 CGI，因此 CSRF token 改为放在 POST body 的 `_csrf` 字段，不再使用 `X-CSRF-Token`。

### 0.2 M2 实施状态（2026-12-09）

| 能力 | 状态 |
|---|---|
| 频段锁定页 | 已接入 `cricli get_band_mode` / `band_cap` / `set_band_mode`；LTE 24 个、NR 19 个可选频段复选框，默认勾选当前启用项 |
| 恢复全部频段 | 按 `band_cap` 全量下发；实测恢复后 NR 19 个、LTE 24 个全部启用 |
| 小区锁定 | 邻区表每行「锁定」按钮，按 `<pci,arfcn,band>` 生成 `cell_band_whitelist`；支持解除 |
| 通用 90 秒回滚 | pending 文件改为 `id / 回滚命令 / 过期时间` 三段式，RAT、频段、小区锁定共用同一套机制 |
| 状态持久化 | `/data/catq10/radio_state.json` 记录 RAT、频段、小区锁；`status` 返回 `lock` 与 `pending`，刷新页面可恢复倒计时 |
| 验收 | API 实测：锁 NR78 → 确认 → 仅 n78；恢复全部 → 19/24；锁服务小区 → 确认 → 解除；浏览器验证两个新页面与弹窗 |

> 注意：`band_unlock` 的语义是"启用设备支持的全部频段"（`band_cap`），不是恢复到锁定前的列表；如需精确回滚，90 秒自动回滚会使用锁定前的列表。

### 0.3 M3 实施状态（2026-12-09）

| 能力 | 状态 |
|---|---|
| 双频段读取 | `wifi` 接口合并 UCI 配置与 `iw dev <iface> info`，返回配置值及实际 SSID / 信道 / 带宽 |
| 在线客户端 | `iw dev <iface> station dump` 解析 MAC、信号、空闲时间；当前 MTK WEX 驱动不提供流量与主机名 |
| 开关与参数 | `wifi_set` 支持 2.4G / 5G 启停、SSID、密码、信道（含自动）、HT/VHT 频宽、隐藏 SSID |
| 后台重载 | `uci commit wireless` 后后台执行 `/sbin/wifi reload`，接口立即返回；前端轮询实际 SSID 确认生效 |
| 输入校验 | SSID 1–32 字节、密码 8–63 位、信道/频宽白名单、band 白名单；非法参数返回中文错误 |
| MAC 过滤 | **未实现**：厂商 hostapd 无 `hostapd_cli`，且 `/lib/wifi/wireless_set_profile.sh` 不读取 maclist；页面已标注只读说明 |
| 验收 | API：读取双频段、客户端列表、四类非法参数均正确拒绝；2.4G 同值保存触发 reload 后 SSID/密码/信道保持不变、客户端自动重连并确认；浏览器验收 WiFi 页无 JS 报错 |

> 5G 启用时 `/sbin/wifi reload` 内部含 180 秒 CAC 等待，必须后台执行；前端以实际 SSID 出现为生效标志，不等待命令结束。

### 0.4 M4 实施状态（2026-12-09）

| 能力 | 状态 |
|---|---|
| 短信收件箱 | `sms` 接口先调用 `/sbin/sms_handler` 把 SIM 短信导入 `/data/misc/smsDB.db`，再查询 SQLite；返回号码/时间/未读/内容 |
| 短信操作 | `sms_send` 走 `cricli send_sms <号码> <内容>`；`sms_read` / `sms_delete` 更新本地库；前端含发送表单、未读标记、删除确认 |
| 短信限制 | **固件级阻塞**：crid 日志为 `ril_wms_send_sms_handler() message queue not open` 和 `unable to find ril_wms_get_async_info symbol`，开机即有 `cri_wms_ind_register error: 10`；重启后依旧。发送失败返回 error 2，页面已显示固件 WMS 说明；收件箱依赖同一 WMS，当前为空 |
| 收件链路验收 | 通过向 `smsDB.db` 注入一条测试记录，验证 `sms` 列表、未读数、`sms_read`、`sms_delete` 全链路，测试后已删除，数据库恢复为空 |
| 系统信息 | `system` 返回型号、固件、内核、架构、运行时长、负载、内存、`/data` 与 `/tmp`、WAN IP/DNS/流量、WiFi 流量、IMSI/ICCID |
| 日志与重启 | `logs` 返回最近 150 行 `logread`；`reboot` 经 API 实测两次，设备约 60 秒恢复、运行时长归零；前端二次确认弹窗已验证（取消不重启） |
| 测速 | `speed_start` / `speed_status` 支持 HTTP 与 iperf3 两种模式：HTTP 下载走清华镜像、上传走 Cloudflare；iperf3 支持内置公共节点与自定义服务器 |
| 测速实测 | HTTP 下载 105.7 Mbps、上传 1.4 Mbps（当前网络）；公共 iperf3 节点普遍返回 “server busy”，页面提示改用 HTTP 或自建服务器 |
| 验收 | API 全部接口返回正确；系统信息/日志字段与设备一致；浏览器验证短信、测速、系统三页正常且无 JS 报错 |

> 失败排查记录：初次 `system`/测速接口 502 是 Lua 把 `j.end` 当作字段名（`end` 为关键字），改为 `j["end"]`；HTTP 测速结果解析需支持小数速度（`%d+%.?%d*`）。测试期间曾临时开启 `cricli ims_set_config 1 1` 排查短信，已恢复为 `0 0`。短信发送尝试过 `cricli` 与直接 AT 通道，均受固件 WMS 阻塞，不再通过写原始 AT 口绕过（会导致 atcid 卡在 `>` 输入态，重启可恢复）。

### 0.5 M5 实施状态（移动端 + 审计，2026-12-09）

| 能力 | 状态 |
|---|---|
| 登录页 PC 尺寸 | 移除 `container` 与 `container-tight` 的类冲突，并对 `#login-view .container-tight` 显式设置 `max-width: 400px`；PC 端卡片不再满屏，移动端仍为全宽 |
| 移动端适配 | 767px 断点：卡片单列、按钮换行、频段网格缩列、短信条目纵向、AT 终端与信号环图缩小、表格横向滚动、顶栏品牌字号收敛 |
| 审计日志 | JSONL 写入 `/data/catq10/audit.log`，记录 RAT 切换、频段锁定/恢复、小区锁定/解除、保持/还原、WiFi 修改、短信发送/失败、重启；仅保留最近 100 条，每次写入时裁剪 |
| 审计查询 | `audit` 返回最近 100 条（新→旧）；系统信息页新增「审计日志」表格，含时间、用户、操作、详情与刷新，10 条/页分页显示 |
| IMEI | 系统信息显示 `AT+CGSN` 读取的 IMEI；「修改 IMEI」弹窗校验 15 位数字与 Luhn 校验位，经 `AT+EGMR=1,7` 写入，重启后生效，成功/失败均记入审计 |
| 菜单图标 | 「测速」改用图标集中存在的 `ti-rocket`（`ti-speedometer` 在 Tabler Icons 3.19 中不存在） |
| 验收 | API 触发短信失败后审计写入并可查询；浏览器确认系统页审计行可见；桌面登录页截图确认已收窄；移动端断点样式已按规则核对 |

> 说明：本阶段只完成 M5 中的移动端与审计；LED、省电、IMEI 工程页、设备历史/电量曲线尚未开始。

### 0.6 短信转发（2026-12-09）

| 能力 | 实现 |
|---|---|
| 触发方式 | `catq10forward` procd 服务每 30 秒执行 `/usr/lib/catq10/forward.lua`，读取 `/data/misc/smsDB.db` 中 `ID` 大于游标的新短信 |
| 渠道 | 钉钉机器人（支持加签）、飞书机器人（支持签名）、SMTP 邮件（SSL / STARTTLS / 不加密，AUTH LOGIN） |
| 配置 | `/data/catq10/forward.json`，权限 600；游标与时间写入 `/data/catq10/forward_state.json`；日志 `/data/catq10/forward.log`（200KB 轮转） |
| 接口 | `forward` 读取配置/游标/日志；`forward_set` 校验并保存；`forward_test` 向启用渠道发送测试消息 |
| 页面 | 短信页新增「短信转发」卡片：总开关、三渠道配置、保存、测试发送、最近转发状态 |
| 审计 | `forward.set`、`forward.test` 记入审计日志 |
| 验收 | 本地模拟钉钉/飞书 HTTP 与 SMTP（明文 + 自签 TLS）验证三渠道发送成功；注入新短信后 30 秒内自动转发，游标前进；测试数据已清理 |

> 说明：默认只为启用后的新短信转发，历史短信不补发；首次轮询会写入基线游标。邮件 SSL 已实测，STARTTLS 未实机验证。短信到达仍依赖 modem 正常写入 `smsDB.db`，当前固件收信异常时不会产生转发。

### 0.7 P5 功能移植（2026-12-09）

从 `luci-app-t750-webui` 移植前 5 项能力：

| 能力 | 实现与验证 |
|---|---|
| 流量统计 + 月度限额 | 新增 `catq10.traffic` 库、`catq10traffic` 采样守护、流量页；统计 `ccmni*`，支持额度、账单日、采样间隔、超限 iptables 断网（独立链 `CQ10_QUOTA`）。已实测本月/今日/累计与设置保存 |
| 短信中心（SMSC） | `smsc` / `smsc_set`，读取 `AT+CSCA?`，写入后回读校验；实测可正确读取与写入（具体号码已隐去） |
| SMS AT 发送 | `sms_send` 优先走 AT 文本模式（自动 GSM/UCS2），失败再回退厂商接口；已实测 `AT+CMGS` 仍返回 ERROR，当前固件发送仍受 WMS 限制 |
| USSD | `ussd` 接口，GSM7 编码/解码；`AT+CUSD` 可用，但实测 `*100#` 无网络响应，属当前 SIM/网络限制 |
| QoS / PDP | `qos` 接口 + 系统信息页表格；读取 `AT+CGCONTRDP`，已显示 2 条 `ctnet` 会话（网关/DNS，IP 字段固件不上报） |
| 签约速率（AMBR） | 状态接口内用 `AT+C5GQOSRDP=1` 读取 5G QoS flow 的 `DL_AMBR`/`UL_AMBR`（kbps）与 5QI，首页在上下行实时速率旁展示「下行 512 Mbps / 上行 102 Mbps」；4G 的 `AT+CGEQOSRDP` 与移远私有命令在本固件均不可用 |
| 多节点测速 | HTTP 下载节点扩为清华/中科大/阿里/华为，新增 `speed_latency`（ping 平均/抖动/丢包）；已实测延迟结果返回 |

> 说明：流量守护默认启用（限额关闭）；短信转发服务仍保持停用。USSD 与短信发送受当前网络/固件限制，接口与页面已就绪。

### 0.8 短信收发故障修复（2026-12-10）

**现象**：短信收不到，发送返回 ERROR；短信中心正常、SIM 存储为空。

**定位**：
- `cricli ims_get_config` 为 `0, 0`，`ims_get_status` 为 `State: 0`；
- `AT+CIREG?` 返回 `2,0,0`，IMS 未注册；
- `AT+CPMS?` 为 `SM 0/40`，`AT+CMGL=4` 为空；
- 日志存在 `cri_wms_ind_register error: 10` 及 `ril_wms_*` 符号缺失。

**修复**：
- 执行 `cricli ims_set_config 1 1` 开启 VoLTE + IMS SMS，IMS 状态变为 `1`；
- 新增 `/etc/init.d/catq10ims`，开机延时 12 秒后自动应用该配置；
- 短信页读取前调用 `/sbin/sms_handler` 同步 SIM 短信到 `smsDB.db`；数据库为空时回退解析 `cricli get_msg_list`。

**页面不显示补充修复**：
- `sms` 接口曾重复调用 `out()`，响应体变成 JSON+HTTP 头+JSON，浏览器 JSON 解析失败；已改为单次输出。
- 新增 `catq10sms` 同步服务，每 20 秒用 `sms_sync.lua` 调 `cricli get_msg_list` 读取 SIM 新短信并导入 `smsDB.db`；短信页每 20 秒自动刷新（只读本地库）。
- 原厂 `/sbin/sms_handler` 会调用固件中不存在的 `cricli light_msg_list` 并破坏 WMS，已用补丁版替换，详见 [sms-wms-issue.md](sms-wms-issue.md)。
- 已实测页面显示「可以」「测你」两条短信，未读数正确，无 JS 报错。

**中文短信发送修复**：
- 现象：中文短信 `AT+CMGS` 返回 `+CME ERROR: 500`，ASCII 短信正常；
- 根因：`AT+CSCS="UCS2"` 模式下代码把目标号码也做了 UCS2 编码，modem 只接受 ASCII 号码；同时未设置 UCS2 的 DCS；
- 修复：UCS2 分支只对正文做 `to_ucs2_hex`，号码保持 ASCII 原样；并设置 `AT+CSMP=17,167,0,8`（GSM7 用 DCS 0），发送后 `26` 结尾；
- 结论：属于 AT 编码参数问题，不涉及 NV 权限，无需固件/IMEI 式补丁，AT 路径可直接绕过厂商 WMS 发送。

**验证**：
- 中文「最终中文测试」经 AT 通道发送返回 `ok:true`，未再出现 500；
- 开启后 IMS 注册成功，数据业务不受影响；
- 发送自测短信成功，随后收到两条入库短信（含用户此前发送的测试短信）；
- 控制台收件箱正常显示、删除成功；测试短信已删除，用户短信保留。

> 说明：厂商 WMS 指示注册仍报错，但 `sms_handler` 可从 SIM 存储同步，短信收发已恢复正常。恢复原状可执行 `cricli ims_set_config 0 0` 并停用 `catq10ims`。

### 0.9 UI 重构：亮色主题 + 布局调整（2026-12-10）

参考 `luci-app-t750-webui` 的设计规范重做控制台视觉：

- 设计 token：`theme.css` 改为语义变量（背景/表面/边框/文本/主色），亮色默认、`[data-bs-theme="dark"]` 覆盖深色；
- 配色对齐插件：底 `#f4f6fa`、卡片 `#fff`、边框 `#e4e8ef`、主色 `#2563eb`；去除深蓝渐变、霓虹描边与重投影；
- 布局：白色侧栏 244px、吸顶顶栏、卡片 14px 圆角 + 1px 边框 + `0 1px 2px` 轻阴影；卡片标题恢复正常大小写；
- 主题切换：顶栏与登录页均提供亮/暗切换，写入 `localStorage`，首页内联脚本防闪烁；
- 统一 `.cq-kv` 两种用法（`.cq-kv-tile` 用于仪表盘方块，行样式用于系统/流量列表）；
- 移动端：改为左侧抽屉式导航（汉堡按钮在顶栏、遮罩点击/Esc/选中菜单后关闭），修复横向溢出；
- 修复邻区列表“操作”列残留 `M2` 占位，移除该列。

> 验证：亮色/深色登录页与仪表盘均通过浏览器实测，主题切换往返正常；390px 宽度下无横向溢出。

项目文件：`web/`（前端）、`device/api.lua`（后端）、`device/usr/lib/catq10/forward.lua`（转发脚本）、`device/etc/init.d/catq10forward`（服务）、`device/menu.d/` + `device/luci-static/`（LuCI 入口）、`tools/deploy.py`、`deploy.sh`、`rollback.sh`。

---

## 1. 目标与范围

### 1.1 目标

在设备现有 Web 服务（uhttpd:80）上增加一套独立的现代化管理控制台，参考提供的 C10 CPE 后台截图风格，覆盖：

- 设备总览：运营商、制式、频段、小区、RSRP/SNR、温度、电量、在线时长
- 网络控制：RAT 锁定（仅 4G / 仅 5G / 4G+5G）、频段锁定、小区锁定与解除
- WiFi 管理：2.4G/5G 开关、SSID/密码/信道/带宽、在线客户端、MAC 过滤
- 短信：列表、发送、删除、未读标记
- 测速：iperf3 / iperf2
- 系统：设备信息、日志、流量统计、重启、LED、省电、IMEI 工程页
- AT 终端：底层调试

### 1.2 边界（明确不做）

| 项目 | 原因 |
|---|---|
| 替换 Flutter 首页 `/` | 厂商 UI 40MB，替换收益低、风险高；新控制台挂在 `/app/` 并存 |
| 链路聚合 | 本机只有单 5G WAN（`ccmni2`），`eth1` 无物理链路；无双 WAN 硬件条件 |
| 改造 FOTA | 保留原厂 `fotaclient`，仅做信息展示与入口链接 |
| 双卡切换 | 本机单卡（`card_status` 仅 Card0） |
| 引入 Node/Python 后端 | 设备无运行时，且官方 opkg 源已 503 失效 |

---

## 2. 参考界面拆解（截图 → Tabler 映射）

| 截图元素 | 视觉特征 | Tabler 组件 |
|---|---|---|
| 左侧固定导航（深色） | 宽约 220px，顶部 Logo + 产品名，底部版本信息 | `navbar navbar-vertical navbar-expand-lg` + `navbar-brand` + `navbar-nav` |
| 顶部标题区 | 大标题 + 灰色副标题，右侧状态徽标与按钮 | `page-header` + `page-title` / `page-subtitle` / `page-actions` |
| 设备主卡片 | 设备名 + 绿色"在线"徽标，运营商/制式/频段/PCI/ARFCN 键值对，右侧圆形 RSRP 仪表 | `card` + `badge bg-green-lt` + 自定义 `conic-gradient` 圆环 |
| 四宫格指标卡 | 信号强度、SNR、运行时长、系统版本 | `row row-cards` + `col-sm-6 col-lg-3` + `card` + `h1` |
| 频段配置卡 | LTE/NR 频段块状标签，右上刷新 | `badge bg-blue-lt` 列表 + `btn` |
| 快速操作卡 | 仅 4G / 仅 5G / 4G+5G / 解除小区锁 | `btn-group` 或 `btn-grid` + `modal` 二次确认 |
| 邻区/列表区 | 紧凑表格 | `table table-sm table-vcenter` |
| 底部浮动按钮 | 右下角圆形按钮 | 改为 `btn btn-primary btn-icon` 固定定位（上传功能不需要，改为"返回顶部"或 AT 快捷入口） |
| 配色 | 近黑深蓝背景、卡片略浅、蓝色主色、绿色在线、红色危险 | Tabler dark 主题变量覆写 |

### 2.1 设计令牌（CSS 变量）

```css
:root[data-bs-theme="dark"] {
  --cq-bg:        #070b14;
  --cq-bg-soft:   #0b1220;
  --cq-card:      #101827;
  --cq-border:    rgba(59, 130, 246, 0.16);
  --cq-text:      #e6edf7;
  --cq-muted:     #7d8aa5;
  --cq-primary:   #2f80ed;
  --cq-success:   #2fbf71;
  --cq-warning:   #f5a623;
  --cq-danger:    #e5484d;
  --cq-info:      #33d6c6;
}
```

Tabler 侧覆写 `--tblr-body-bg`、`--tblr-card-bg`、`--tblr-primary` 等变量，尽量不写组件级 !important。

---

## 3. 设备能力基线（实测结论）

### 3.1 硬件

| 项 | 值 |
|---|---|
| SoC | MT6890，4 核 A55（0-3），500MHz–2.0GHz |
| 内存 | 630MB + swap 226MB |
| 存储 | `/rom` 47MB（只读 squashfs）、`/overlay` 65.8MB（剩 61.6MB）、`/data` 195MB（剩 190MB） |
| 基带 | 内置 MTK，`ATI` = `MTK2` / `MOLY.NR15.R3.MD700.MP.V39.P24` |
| SIM | 运营商实测为 46011，IMSI / ICCID 等标识已在公开版本中隐去 |
| 蜂窝 | 5G SA，NR Band 78，100MHz，PCI 708，ARFCN 627264，RSRP -78 ~ -79 |
| 电源 | RT9467，电量 100%（Full），电池温度约 70 原始值（驱动上报口径特殊，需换算验证） |
| 温度 | 24 个 thermal zone，`soc_max` 约 55°C，`md_5g` 约 54°C |
| WiFi | 2.4G `muap0`（ARSN1-24，ch6）、5G `uap0`（默认禁用） |

### 3.2 软件与接口

| 能力 | 结论 |
|---|---|
| Web 服务 | uhttpd 单实例 `:80`，docroot `/www_phoneapp`，CGI 前缀 `/cgi-bin` |
| 首页 | Flutter Web（40MB，PWA + canvaskit） |
| LuCI | 23.317 + Material，`/cgi-bin/luci`，账号 `admin/admin` 实测可登录 |
| Lua CGI | **实测可执行**（`#!/usr/bin/lua`，返回 200） |
| 会话机制 | LuCI 23.x 使用 **ubus session**（`session get/access`），**没有 `luci.sauth` 模块** |
| 结构化基带接口 | **`cricli`（Compal Radio Interface CLI）**，能力覆盖 RAT/频段/小区/信号/SIM/APN/流量 |
| AT 通道 | `atcli 'AT+XXX'` 可直接取完整响应；`127.0.0.1:17171`（atcid）亦可 |
| 无线客户端 | `iwinfo assoclist` 返回空（MTK WEXT 不兼容），需用 `iw dev <if> station dump` |
| 测速 | `iperf3 3.7`、`iperf 2.0.13` 已安装 |
| 诊断 | `ping`、`traceroute`、`nslookup`、`curl`、`wget` |
| 数据库 | `sqlite3` 可用；厂商短信库 `/data/misc/smsDB.db`（表 `sms`，当前 0 条） |
| 统计 | `collectd` + rrd，但数据目录为 `/tmp/rrd`（重启丢失） |
| 软件源 | `downloads.openwrt.org` 对应 19.07-SNAPSHOT 路径返回 **503**，不能在线装包 |
| 已知坑 | `/bin/sample_nw` **不存在**，现有 `dashboard.html` 的"锁小区"实际是空操作；`cricli set_nr_pref_option help` 会段错误 |

### 3.3 cricli 能力清单（本次实测）

| 命令 | 返回/用途 | 结果 |
|---|---|---|
| `cricli signal` | RSRP/SNR/RSRQ | 可用 |
| `cricli band` | 当前 RAT/Band/带宽 | 可用（NR5G n78 100MHz） |
| `cricli operator` | 运营商名称 + MCCMNC | 可用（中国电信 46011） |
| `cricli cell_location` | 服务小区 MCC/MNC/TAC/PCI/ARFCN/RSRP/RSRQ | 可用 |
| `cricli ca` | 载波聚合 | 可用（当前无 CA） |
| `cricli attach_state` | CS/PS 附着状态 | 可用 |
| `cricli rat` / `get_pref_rat` | 当前/首选 RAT | 可用 |
| `cricli get_band_mode` | 已启用频段 | 可用 |
| `cricli band_cap` / `rat_cap` | 频段/RAT 能力 | 可用 |
| `cricli imei` / `imsi` / `iccid` / `card_status` | 设备与 SIM 信息 | 可用 |
| `cricli wwan_stats` / `wwan_config` | 流量统计 / IP+DNS | 可用 |
| `cricli get_default_apns` / `get_profile` | APN 列表/档案 | 可用 |
| `cricli set_pref_rat <16/64/80/88>` | 仅 LTE / 仅 NR / LTE+NR / UMTS+LTE+NR | 待实机验证（命令格式已确认） |
| `cricli set_band_mode "<umts>" "<lte>" "<nr>"` | 频段锁定 | 待实机验证 |
| `cricli cell_band_whitelist "<lte>" "<nr>"` | 小区/频点锁定 | 待实机验证 |
| `cricli sms_capacity` / `get_msg_list` | 短信 | **error 2，不可用**，改用 AT |
| `cricli set_nr_pref_option` | NR 偏好 | 存在段错误，**禁用** |

---

## 4. 差距分析（截图 vs 本机）

| 截图功能 | 本机可行性 | 实现方式 | 结论 |
|---|---|---|---|
| 设备主卡（运营商/制式/频段/PCI/ARFCN/RSRP 仪表） | 可行 | `cricli operator/rat/band/cell_location` + `AT+ECELL` | 做 |
| 信号/SNR/运行时长/系统版本 | 可行 | `cricli signal`、`/proc/uptime`、`/etc/openwrt_release` | 做 |
| 当前频段配置（LTE/NR 标签） | 可行 | `cricli get_band_mode` + `band_cap` | 做 |
| 快速操作（仅 4G/仅 5G/4G+5G/解除小区锁） | 可行 | `cricli set_pref_rat`、`cell_band_whitelist "0" "0"` | 做 |
| 锁频锁定页 | 可行 | `cricli set_band_mode` | 做（带自动回滚） |
| 小区锁定页 | 可行 | `cricli cell_band_whitelist` | 做（替换失效的 `sample_nw` 方案） |
| 短信 | 部分可行 | `atcli` + `AT+CMGF/CMGL/CMGS` | 做，不依赖 cricli WMS |
| 测速 | 可行 | `iperf3 -c` / `iperf -c` | 做 |
| 系统信息 | 可行 | `/proc/cei_*`、`uname`、`df`、`free` | 做 |
| 链路聚合 | **不可行** | 无第二 WAN | 不做，界面不出现 |
| 返回 LuCI | 可行 | 链接 `/cgi-bin/luci` | 做 |
| 在线/注册徽标 | 可行 | `attach_state` + `operator` | 做 |
| **WiFi 管理（截图没有）** | 可行 | `uci wireless` + `wifi reload` + `iw station dump` | **新增** |
| **流量日/月统计** | 可行 | `/proc/net/dev` + `wwan_stats` + 本地持久化 | **新增** |
| **AT 终端** | 可行 | `atcli` | **新增** |
| **设备历史/电量曲线** | 可行 | `/data/misc/device_history.txt`、`battery_log.txt` | **新增** |
| **LED/省电/定时重启** | 可行 | `/sys/class/leds`、`cron`、`/etc/config/powersavings` | **新增（P2）** |
| **IMEI 工程页** | 可行（已打补丁设备） | AT+EGMR | **新增（P2）** |

---

## 5. 技术架构

```mermaid
flowchart LR
  subgraph Browser["浏览器（LAN）"]
    UI["Tabler 静态 SPA<br/>/app/"]
  end
  subgraph Device["Cat Q10（OpenWrt 19.07）"]
    UH["uhttpd :80<br/>docroot /www_phoneapp"]
    API["Lua CGI<br/>/www/cgi-bin/api.lua"]
    AUTH["ubus session<br/>（复用 LuCI 会话）"]
    MOD["cricli"]
    AT["atcli / atcid"]
    UCI["uci / ubus"]
    SYS["sysfs / proc / sqlite3<br/>iperf3 / iw / logread"]
    DATA["/data/catq10<br/>持久化数据"]
  end
  UI -- "fetch JSON + Cookie" --> UH
  UH --> API
  API --> AUTH
  API --> MOD
  API --> AT
  API --> UCI
  API --> SYS
  API --> DATA
```

### 5.1 关键决策

| 决策 | 选择 | 理由 |
|---|---|---|
| 前端形态 | 独立 SPA（原生 JS + Tabler，无构建链） | 设备无 Node；Tabler 提供完整组件与暗色主题 |
| 后端 | 单文件 Lua CGI（`api.lua`） | 实测可运行；直接复用 `luci.util.ubus`、`luci.jsonc` |
| 鉴权 | 复用 ubus session + `sysauth` Cookie | 与 LuCI 共用登录态，无需第二套密码 |
| CSRF | 会话内 `token` + 自定义头 `X-CSRF-Token` | 与 LuCI 的 `token` 机制一致 |
| 静态托管 | `/www_app/`（写入 overlay） | 零 uhttpd 改配置、零端口变更 |
| 持久化 | `/data/catq10/` | overlay 仅 61MB；`/data` 剩 190MB |
| 数据源优先级 | `cricli` > `atcli` > `ubus/uci` > sysfs | `cricli` 结构化、稳定，AT 仅补邻区/短信 |

### 5.2 目录结构

```
catq10-console/
├── docs/development-plan.md          # 本文档
├── web/                              # 前端源码（直接 scp）
│   ├── index.html
│   ├── css/theme.css
│   ├── js/api.js                     # fetch 封装 + 401 处理 + CSRF
│   ├── js/core.js                    # 会话、导航、轮询、主题、通用 UI
│   ├── js/views/*.js                 # 各页面模块（注册到 CQ.views）
│   ├── views/*.html                  # 各页面 HTML 片段，运行时加载并注入
│   └── vendor/tabler/                # Tabler CSS/JS/Icons（自托管，固定版本）
├── device/
│   ├── api.lua                       # 后端单入口
│   ├── menu.d/60_catq10.json         # LuCI 菜单项
│   └── luci-static/view/catq10/console.js   # 菜单点击后跳转 /app/
├── deploy.sh                         # 部署/更新（scp + 清缓存）
├── rollback.sh                       # 一键回滚
└── tests/smoke.sh                    # API 冒烟测试
```

设备端最终落点：

```
/www_app/            # 前端静态（约 1.9MB）
/www/cgi-bin/api.lua              # 后端（单文件）
/usr/share/luci/menu.d/60_catq10.json              # LuCI 菜单项
/www/luci-static/resources/view/catq10/console.js  # 菜单跳转视图
/data/catq10/                     # 配置/统计/短信/任务状态
```

### 5.3 鉴权流程

1. 浏览器访问 `/app/`，前端调 `GET /cgi-bin/api.lua?m=whoami`
2. 后端用 `luci.util.ubus("session","get",{ubus_rpc_session=sid})` 校验
3. 未登录：返回 `401 {"need_login":true}`，前端显示控制台内置登录页
4. 登录：`POST ?m=login`（内部调用 ubus `session login`），服务端下发 `sysauth` Cookie 与 CSRF token；该会话与 LuCI 完全通用，登录一边另一边即生效
5. 所有写操作携带 `X-CSRF-Token`，后端与会话内 `values.token` 比对
6. 同时校验 `Origin/Referer` 与 Host 一致

> 说明：LuCI 登录页与 API 共用同一个 `sysauth`，登录一次两边通用。

### 5.4 部署与安装到其他设备

本机部署：

```bash
# 部署（本机执行，首次需 asyncssh，项目内已带 .venv）
./deploy.sh            # 上传 web/ → /www_app/（通过 /www_phoneapp/app 软链暴露为 /app/）
                       # 上传 api.lua → /www/cgi-bin/api.lua（chmod 755）
                       # 上传菜单 JSON 与跳转视图 → LuCI
                       # 清理 /tmp/luci-indexcache* 与 /tmp/luci-modulecache
                       # 自动执行 5 项验证
# 回滚
./rollback.sh          # 只删除新增文件，保留 Flutter 首页、LuCI 与第三方 webui 插件
```

不重启 uhttpd、不改 `/etc/config/uhttpd`、不触碰任何 mtd 分区。

#### 安装到其他设备

仅适用于同平台的 Cat Q10（MT6890 / OpenWrt 19.07，具备 `/www_phoneapp`、`cricli`、`atcli`、LuCI 与 `smsDB.db`）。其他型号需先适配路径与后端接口。

1. 目标设备开启 SSH，确认本机可登录：

```bash
ssh root@<设备IP>
```

2. 本机准备依赖（仓库已带 `.venv` 时跳过）：

```bash
cd catq10-console
python3 -m venv .venv
.venv/bin/pip install asyncssh
```

3. 一键部署，按设备实际情况替换参数：

```bash
.venv/bin/python tools/deploy.py \
  --host <设备IP> \
  --user root \
  --password <SSH密码> \
  --web-password <WebUI密码>
```

`--web-password` 仅用于部署后的登录验证，默认 `admin`。

4. 访问方式：

- 控制台：`http://<设备IP>/app/`
- LuCI 左侧菜单「Cat Q10 控制台」
- 根路径 `/` 是厂商 Flutter 页面，不是本控制台

5. 部署内容：`/www_app`、`/www/cgi-bin/api.lua`、LuCI 菜单与入口页、`/usr/lib/catq10/*`、`/etc/init.d/catq10{forward,traffic,ims,sms}`，并启用相关服务。

6. 回滚：

```bash
.venv/bin/python tools/deploy.py --host <设备IP> --rollback
```

回滚会删除前端、菜单和自启服务，但**不会恢复被覆盖的 `api.lua`**。部署前建议备份：

```bash
ssh root@<设备IP> 'cp /www/cgi-bin/api.lua /data/catq10/api.lua.bak'
```

注意事项：

- `catq10ims` 开机 12 秒会执行 `cricli ims_set_config 1 1`，不同运营商/SIM 建议部署后先确认 IMS 行为
- `catq10sms` 依赖 `/data/misc/smsDB.db`；同步走 `cricli get_msg_list`，已不再依赖原厂 `sms_handler`（该脚本会被补丁版覆盖）
- 部署为覆盖写，设备恢复出厂或固件升级后需要重新执行

---

## 6. API 契约

统一入口：`/cgi-bin/api.lua?m=<method>`，返回 `application/json`。

### 6.1 只读接口

| m | 说明 | 主要数据源 |
|---|---|---|
| `whoami` | 会话校验 + CSRF token | ubus session |
| `status` | 总览聚合（含载波聚合 `ca`、签约速率 `qos`） | `cricli signal/operator/rat/band/cell_location/attach_state/get_ca_meas/get_cell_info` + `AT+ECELL` + `AT+C5GQOSRDP` + sysfs + `/proc/uptime` |
| `cells` | 服务小区 + 邻区列表 | `AT+ECELL`（复用已验证解析逻辑） |
| `bands` | 已启用/支持频段 | `cricli get_band_mode` / `band_cap` |
| `net` | WAN 状态、IP、DNS、流量 | `ubus network.interface.wan status` + `cricli wwan_config/wwan_stats` |
| `wifi` | 无线配置 + 客户端 | `uci show wireless` + `iw dev <if> station dump` |
| `sms` | 短信列表（只读本地库） | 本地 sqlite |
| `sms_sync` | 手动同步 SIM 短信（20 秒限频） | `atcli AT+CPMS?` 就绪判断 + `cricli get_msg_list` |
| `traffic` | 日/月流量 | `/proc/net/dev` + 持久化快照 |
| `sysinfo` | 设备/固件/存储/温度/电量 | `/proc/cei_*`、`uname`、`df`、`free` |
| `log` | 系统/内核日志 | `logread` / `dmesg` |
| `jobs` | 异步任务（测速）状态 | `/tmp/cq10_jobs/*.json` |

`status` 示例：

```json
{
  "ok": true,
  "device": {"model": "Cat_Q10", "project": "HT63", "sw": "RMLN1.00.01.043_0000"},
  "sim": {"state": "READY", "operator": "中国电信", "mccmnc": "46011"},
  "signal": {"rat": "NR5G", "rsrp": -79, "snr": 3, "rsrq": -6},
  "cell": {"pci": 708, "arfcn": 627264, "band": 78, "bw": "100MHz"},
  "attach": {"ps": "Attached", "cs": "Attached"},
  "uptime": 1234,
  "temp": {"soc": 55.5, "md5g": 54.0},
  "battery": {"capacity": 100, "status": "Full"},
  "traffic": {"tx": 882501903, "rx": 822754213}
}
```

### 6.2 写接口（POST + CSRF）

| m | 参数 | 实现 | 安全措施 |
|---|---|---|---|
| `login` | username, password | `ubus session login` | 失败延迟 1s，连续失败锁定 |
| `logout` | - | `ubus session destroy` + 清 Cookie | - |
| `rat` | `mode=lte\|nr\|both` | `cricli set_pref_rat 16/64/80` | 确认弹窗；60s 内无"保持"自动恢复原值 |
| `band_lock` | `lte=1,3,7`、`nr=41,78` | `cricli set_band_mode` | 同上 + 记录原值 |
| `band_unlock` | - | 恢复锁定前值 | 从 `/data/catq10/radio_state.json` 读取 |
| `cell_lock` | `lte`、`nr` 白名单串 | `cricli cell_band_whitelist` | 同上；参数格式严格校验 |
| `cell_unlock` | - | `cricli cell_band_whitelist "0" "0"` | 确认弹窗 |
| `wifi_set` | ssid/key/channel/htmode/hidden/disabled | `uci set` + `commit` + `wifi reload` | 二次确认；失败自动回滚 uci |
| `wifi_client_block` | mac, add/del | hostapd 黑名单（P2） | 输入校验 |
| `sms_send` | phone, content | `AT+CMGS` 交互序列 | 长度/号码校验；失败重试 1 次 |
| `sms_read` / `sms_del` | id | 本地 sqlite | - |
| `at` | cmd | `atcli "<cmd>"` | 白名单前缀 `AT`；禁止 `;` `|` `$` |
| `speed_start` | type=iperf3/iperf2, server, duration | 后台任务 | 单任务互斥；超时 60s |
| `reboot` / `poweroff` | - | `reboot` | 二次确认 + 倒计时 |
| `led` / `powersave` | - | sysfs / uci（P2） | - |

> 所有锁操作统一实现"**变更前快照 → 应用 → 90 秒确认窗口 → 未确认自动还原**"，避免锁错频段导致失联。

---

## 7. 数据采集映射

| 页面字段 | 数据源 | 备注 |
|---|---|---|
| 运营商/制式 | `cricli operator` / `cricli rat` | 结构化文本，稳定性好 |
| RSRP/SNR/RSRQ | `cricli signal` 与 `AT+ECELL` 双源 | 两者口径不同（实测 SNR 3 vs 17.5），UI 固定用 `AT+ECELL`，`cricli` 仅做交叉校验 |
| PCI/ARFCN | `AT+ECELL` | 已在 `modem_info.sh` 验证过偏移 |
| 频段/带宽 | `cricli band` | NR5G n78 100MHz |
| 已启用频段 | `cricli get_band_mode` | 解析 WCDMA/LTE/NR 三段 |
| 邻区 | `AT+ECELL` | 前 15 字段为服务小区，后续每 15 字段一个邻区 |
| 温度 | `/sys/class/thermal/thermal_zone*/type` | 取 `soc_max`、`md_5g`、`ltepa_ntc` 等关键区 |
| 电量 | `/sys/class/power_supply/rt9467-charger/*` | capacity/status/temp 口径需二次校准 |
| 流量 | `/proc/net/dev`（ccmni2）+ `cricli wwan_stats` | 5 分钟快照写 `/data/catq10/traffic.json` |
| WiFi 客户端 | `iw dev muap0|uap0 station dump` | 解析 MAC、signal、rx/tx bytes、connected time |
| 短信 | `atcli` AT 通道 | `cricli` WMS 返回 error 2，不使用 |
| 设备历史 | `/data/misc/device_history.txt` | 按行解析时间+事件 |
| 电量曲线 | `/data/misc/battery_log.txt` | 取最近 24h 采样降采样 |

### 7.1 性能与并发

- 前端轮询：总览 3s、邻区 10s、WiFi 客户端 15s；页面隐藏时暂停
- 后端对 `status` 做 2s 文件缓存（`/tmp/cq10_status.json`），避免多客户端重复拉起 `cricli`
- 所有外部命令统一 5s 超时（Lua 侧用 `timeout` 或 `cricli` 自带超时）
- 单次 API 只拉取页面所需字段，避免"大而全"

---

## 8. 页面规划

### 8.1 导航结构

| 菜单 | 路由 | 内容 |
|---|---|---|
| 仪表盘 | `/app/#/` | 设备主卡、四指标卡、频段卡、快速操作、邻区表、链路状态 |
| 锁频 | `/app/#/band` | 当前频段、LTE/NR 频段多选、应用/恢复 |
| 小区锁定 | `/app/#/cell` | 服务小区、邻区列表、按 PCI/ARFCN 锁定、解除 |
| WiFi | `/app/#/wifi` | 2.4G/5G 配置、客户端表、MAC 过滤 |
| 短信 | `/app/#/sms` | 会话列表、详情、发送框 |
| 测速 | `/app/#/speed` | iperf3 服务器输入、实时进度、历史结果 |
| 系统信息 | `/app/#/system` | 固件/硬件/存储/SIM/温度/电量、日志、重启 |
| AT 终端 | `/app/#/at` | 命令输入、响应输出、常用命令快捷按钮 |

顶部固定：设备名、在线徽标、`已注册 5G` 徽标、`返回 LuCI` 按钮。

### 8.2 页面线框（仪表盘）

```
+----------------------+-------------------------------------------------------+
| Logo / Cat Q10 控制台 | 仪表盘        [已注册 5G] [在线]        [返回 LuCI]   |
+----------------------+-------------------------------------------------------+
| 仪表盘                | +---------------------------------------------------+ |
| 锁频                  | | Cat Q10  [在线]                     ( RSRP 圆环 )  | |
| 小区锁定              | | 中国电信 46011 · 5G SA · n78 · PCI 708 · ARFCN ...| |
| WiFi                 | +---------------------------------------------------+ |
| 短信                  | +-----------+ +-----------+ +-----------+ +---------+ |
| 测速                  | | 信号强度   | | SNR       | | 运行时长   | | 系统版本 | |
| 系统信息              | +-----------+ +-----------+ +-----------+ +---------+ |
| AT 终端               | +---------------------------+ +---------------------+ |
|                      | | 当前频段配置        [刷新] | | 快速操作            | |
|                      | | LTE: 1 3 7 8 20 ...        | | [仅4G][仅5G][4G+5G] | |
|                      | | NR : n1 n3 n28 n41 n78 ... | | [解除小区锁]        | |
|                      | +---------------------------+ +---------------------+ |
| 版本/内核/在线         | +---------------------------------------------------+ |
|                      | | 邻区列表（PCI / ARFCN / RSRP / 锁定）             | |
+----------------------+-------------------------------------------------------+
```

---

## 9. 里程碑与验收

| 里程碑 | 交付物 | 验收标准 |
|---|---|---|
| **M0 骨架** | 项目结构、Tabler 自托管、`api.lua`（whoami/status/login）、`deploy.sh`/`rollback.sh`、LuCI 菜单入口 | 未登录跳 LuCI；登录后 `/app/` 显示实时 RSRP/运营商/制式；`rollback.sh` 后设备恢复原状 |
| **M1 仪表盘** | 主卡、四指标卡、频段卡、邻区表、快速操作（RAT）、AT 终端 | 切换仅 4G/仅 5G 后 `cricli rat` 与界面一致；未确认 90s 自动还原；AT 终端可执行 `AT+ERAT?` |
| **M2 锁频/小区锁** | 频段多选、小区锁定/解除、状态持久化 | 锁定后 modem 重注册仍生效；解除后恢复；重启后状态可查 |
| **M3 WiFi** | 2.4G/5G 配置、客户端列表、MAC 过滤 | 改 SSID 后客户端可搜到；客户端列表与实际在线设备一致；重启后配置保留 |
| **M4 短信/测速/系统** | 短信收发、iperf3 测速、系统信息、日志、重启、流量统计 | 收一条短信并在列表可见；iperf3 出结果；重启按钮生效；流量统计跨重启累计正确 |
| **M5 打磨（可选）** | LED、省电、IMEI 页、设备历史/电量曲线、移动端适配、审计日志 | 移动端可用；危险操作均有二次确认与审计记录 |

> 不给出时间估算；按里程碑逐个交付与验收。

---

## 10. 测试计划

| 类型 | 内容 |
|---|---|
| 接口契约 | `tests/smoke.sh` 覆盖全部 `m` 的 200/401/400 分支；写接口缺 CSRF 必须 403 |
| 功能回归 | 每次部署后验证：LuCI `/cgi-bin/luci` 200、Flutter 首页 `/` 200、SSH 可用、WiFi 不掉线 |
| 异常注入 | 拔卡、飞行模式、断网、`cricli` 超时、iperf 服务器不可达；界面必须有错误提示而非白屏 |
| 浏览器验证 | 使用浏览器自动化在 `http://192.168.1.1/app/` 验证登录、各页渲染、按钮交互 |
| 回滚演练 | `rollback.sh` 后确认新增文件全部清除、原有页面无变化、无残留进程 |
| 安全 | 未登录/错误 token/跨站 Origin/超长参数/命令注入字符（`;|&$()`）全部拒绝 |

---

## 11. 风险与应对

| 风险 | 影响 | 应对 |
|---|---|---|
| 锁频/锁小区参数错误导致失联 | 高 | 快照原值 + 90s 自动回滚 + 双重确认；SSH 兜底 |
| `set_band_mode` 语法/频段编号不匹配 | 中 | M2 先在实验室验证合法组合，再开放 UI |
| `cricli` 命令阻塞或段错误（已知 `set_nr_pref_option`） | 中 | 全部命令带超时；禁用问题命令 |
| 短信 AT 交互（`>` 提示符）无法用 atcli 完成 | 中 | 使用 `nc` + 延时写入 `\x1a`；M4 前先做可行性验证 |
| WiFi reload 导致客户端断开 | 中 | 二次确认；避开用户正在使用的频段；失败自动回滚 |
| overlay 空间耗尽（61MB） | 中 | 前端资源控制在 2MB 内；运行数据全部放 `/data`；部署前检查剩余空间 |
| 多客户端轮询拉高 CPU/进程数 | 低 | 2s 服务端缓存 + 前端节流 + 单请求合并 |
| 默认弱口令 `admin/admin` | 高 | 首次进入提示修改；文档明确要求改密；API 登录失败限速 |
| 设备升级/重刷后改动丢失 | 中 | 提供 `deploy.sh` 一键恢复；文档记录全部落点 |
| 无 HTTPS | 中 | 仅限 LAN 使用；如需远程，建议走 VPN 而非端口映射 |

---

## 12. 待确认事项

1. 测速默认服务器：使用用户自建 iperf3 服务器，还是内置几个公共节点并允许手动输入？
2. 短信是否要求与厂商 App 共用 `smsDB.db`（有冲突风险），还是新建独立库（推荐）？
3. WiFi MAC 过滤是否需要首期上线（MTK 驱动对 hostapd 黑名单支持需实机验证）？
4. 是否需要多语言（当前计划仅简体中文）？
5. IMEI 工程页是否首期提供（仅对已打补丁设备开放写入）？

---

## 附录 A：cricli 常用命令速查

```text
cricli signal                         # RSRP/SNR/RSRQ
cricli band                           # 当前 RAT/Band/带宽
cricli operator                       # 运营商
cricli rat                            # 当前 RAT
cricli attach_state                   # CS/PS 附着
cricli cell_location                  # 服务小区
cricli ca                             # 载波聚合
cricli get_band_mode                  # 已启用频段
cricli band_cap                       # 频段能力
cricli get_pref_rat                   # 首选 RAT
cricli set_pref_rat 16                # 仅 LTE（64=仅NR，80=LTE+NR，88=UMTS+LTE+NR）
cricli set_band_mode "" "1,3,7,8" "41,78"
cricli cell_band_whitelist "1,65535,300" "1,708,627264,78"
cricli cell_band_whitelist "0" "0"    # 解除全部小区锁
cricli imei / imsi / iccid / card_status
cricli wwan_stats / wwan_config
cricli get_default_apns / get_profile
```

## 附录 B：关键 AT 命令

```text
ATI                       # 模组型号
AT+ERAT?                  # RAT 配置
AT+ECELL                  # 服务小区 + 邻区（UI 主用）
AT+CGSN                   # IMEI
AT+CPIN?                  # SIM 状态
AT+COPS?                  # 运营商
AT+CMGF=1                 # 短信文本模式
AT+CMGL="ALL"             # 短信列表
AT+CMGS="<号码>"           # 发送短信（需 \x1a 结束）
```

## 附录 C：本次实测踩坑记录

| 现象 | 结论 |
|---|---|
| 现有 `dashboard.html` 点"锁小区"提示成功但无效 | `/bin/sample_nw` 不存在，脚本静默失败；新方案改用 `cricli cell_band_whitelist` |
| `luci.sauth` 无法 require | LuCI 23.x 已改用 ubus session，鉴权走 `session get/access` |
| `iwinfo assoclist` 为空 | MTK WEX 驱动不实现；改用 `iw dev ... station dump` |
| `cricli nas signal` 报 Unknown request | cricli 命令是扁平命名：`cricli signal`，不带命名空间前缀 |
| `cricli set_nr_pref_option help` 段错误 | 该命令禁用 |
| `downloads.openwrt.org` 19.07-SNAPSHOT 返回 503 | 不能在线安装新包，只能用现有组件 |
| collectd 数据在 `/tmp/rrd` | 重启丢失，UI 统计需自建持久化 |
| uhttpd 不向 CGI 透传自定义请求头 | 实测 `HTTP_X_CSRF_TOKEN` 为空，CSRF token 改放 POST body 的 `_csrf` |
| `cricli set_pref_rat` 后立即查询可能仍是旧值 | modem 重注册需要 10–30 秒，UI 延迟刷新并显示等待状态 |
| `set_band_mode` 必须传 3 个参数 | 顺序为 `umts / lte / nr`，空串表示该制式不修改 |
| `cell_band_whitelist` 的 NR 格式 | `"<count>,<pci>,<arfcn>,<band>"`；`pci=65535` 表示只锁频点、不锁 PCI |
| 恢复全部频段会启用 band_cap 全集 | 若要精确还原，使用 90 秒自动回滚或记录锁定前列表 |
| `/sbin/wifi reload` 在 5G 启用时阻塞约 180 秒 | 内部有 CAC 等待；必须后台执行，前端轮询 `iw` 实际状态确认生效 |
| `/sbin/wifi reload` 不处理 maclist/macfilter | `/lib/wifi/wireless_set_profile.sh` 只生成 ssid/hidden/htmode/channel，且无 `hostapd_cli`，MAC 过滤无法经 UCI 实现 |
| Lua 模式不支持 `|` 分支 | 解析 `uci show wireless` 时先捕获 `=类型` 再与 `wifi-device`/`wifi-iface` 比较 |
| `iw dev <iface> info` 在频段关闭时无 ssid/channel | 展示以 UCI `enabled` 为准，实际值仅作运行状态参考 |
| `cricli send_sms` 返回 `error: 2` | 固件 WMS 异常：`message queue not open`、`unable to find ril_wms_get_async_info symbol`、`cri_wms_ind_register error: 10`；重启不恢复，需厂商固件修复 |
| 公共 iperf3 节点全部 “server busy” | 国际公共节点负载高，测速改用 HTTP 内置节点（清华镜像下载 / Cloudflare 上传），iperf3 保留自定义服务器 |
| Cloudflare `__down` 大文件不稳定 | 100MB 请求常返回 1 字节；改用清华镜像 `ls-lR.gz` 作为下载源，实测稳定 |
```
