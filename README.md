# Cat Q10 控制台

> **免责声明**：本项目为个人开发的第三方管理后台，与 Compal（仁宝）、MediaTek 及相关产品的厂商无关，未获得其授权、支持或认可。所有固件接口、AT 命令均来自对自有设备的逆向与实测，刷机、改机存在变砖与失去保修的风险，请自行评估并承担后果。

面向 **Compal Cat Q10（HT63 / MT6890 / T750）** 5G CPE 的自建 WebUI 管理后台。

设备原生界面是 Flutter 编译的 `main.dart.js`，二次开发成本高。本项目在 `/app/` 下提供一套独立的纯前端页面（Bootstrap + 原生 JS）与单文件 Lua 后端，**不替换原厂首页与 LuCI**，两者可共存。

## 功能

| 模块 | 说明 |
|---|---|
| 仪表盘 | 信号质量、载波聚合（PCC/SCC）、签约速率（AMBR）、上下行实时速率、温度 / CPU / 内存 / 运行时长 |
| 频段与小区 | LTE / NR 频段锁定、小区锁定、90 秒未确认自动回退 |
| 网络 | 网络模式（仅 4G / 仅 5G / 4G+5G）、载波聚合详情、RAT 切换 |
| WiFi | SSID / 密码 / 信道 / 带宽配置、客户端列表（IP + MAC） |
| 短信 | 收件箱、发送（AT 通道，自动 GSM/UCS2）、转发（钉钉 / 飞书 / SMTP） |
| 流量 | 日 / 月统计、月度限额、超限断网 |
| 系统 | 设备信息、WAN IPv4/IPv6、局域网 DHCP 设置、AT 终端、日志、重启 |

## 目录结构

```
device/                    部署到设备的文件
  api.lua                  单文件后端，入口 /cgi-bin/api.lua?m=<method>
  etc/init.d/              procd 服务：短信同步、流量采样、短信转发、IMS
  usr/lib/catq10/          同步 / 转发 / 流量采样脚本
  sbin/sms_handler         替换原厂脚本的补丁版（见 docs/sms-wms-issue.md）
  luci-static/、menu.d/    LuCI 入口（可选）
web/                       前端
  index.html               外壳
  views/*.html             各页面片段
  js/core.js               路由、渲染、轮询
  js/views/*.js            各页面逻辑
tools/
  deploy.py                部署 / 回滚（asyncssh）
  verify.py                部署后回归检查
docs/                      开发计划、代理分流方案、短信故障分析、待办
```

## 环境要求

- 设备：OpenWrt 19.07-SNAPSHOT，具备 `cricli`、`atcli`、LuCI（ubus session）
- 部署机：Python 3.8+，依赖见 `tools/requirements.txt`（仅 `asyncssh`）

## 部署

```sh
python3 -m venv .venv
.venv/bin/pip install -r tools/requirements.txt

./deploy.sh --host 192.168.1.1 --user root --password <SSH密码> --web-password <WebUI密码>
```

脚本会：

1. 备份将被覆盖的文件到 `/data/catq10/backup/last`
2. 上传前端到 `/www_app`，后端到 `/www/cgi-bin/api.lua`
3. 建立 `/www_phoneapp/app -> /www_app` 软链并重启相关服务
4. 执行部署校验（HTTP 状态码、关键文件大小、接口连通性）

访问 `http://<设备IP>/app/`。

### 版本号与发版

侧边栏底部显示的 `WebUI V1.0.0-r33` 就是当前部署的代码版本：

- `V1.0.0` 来自 [tools/deploy.py](tools/deploy.py) 里的 `WEBUI_BASE_VERSION`，改动它表示大版本发布
- `-r33` 是构建号，自动取「自 `v1.0.0` tag 以来的提交数 + 1」，无需手工维护
- 末尾 `+` 表示部署时工作区有未提交改动；正常发版不应出现 `+`

发版步骤：

```sh
# 1. 打 tag（版本号与 tag 必须一致：v + WEBUI_BASE_VERSION）
git tag v1.0.0

# 2. 提交并推送
git push origin main && git push github main
git push origin v1.0.0 && git push github v1.0.0

# 3. 部署（构建号会自动从 r1 重新计数）
./deploy.sh --host 192.168.1.1 --user root --password <SSH密码> --web-password <WebUI密码>
```

大版本升级示例：把 `WEBUI_BASE_VERSION` 改成 `1.1.0`，提交后打 `v1.1.0` tag，再部署，侧边栏会显示 `V1.1.0-r1`。

回滚：

```sh
./rollback.sh --host 192.168.1.1 --user root --password <SSH密码>
```

## 验证

```sh
.venv/bin/python tools/verify.py --host 192.168.1.1 --user root \
  --password <SSH密码> --web-password <WebUI密码>
```

## 安全说明

本项目定位是**内网自用管理后台**，上线前请知悉：

- 部署脚本默认账号为 `root` / `admin`，**请先修改设备密码**
- 管理面为明文 HTTP，密码与内容不加密；不要暴露到公网
- AT 终端页面可执行高危命令（如 `AT+EGMR` 改 IMEI、`AT+CFUN` 断网）
- 写接口均校验 LuCI 会话与 `_csrf`，但会话本身依赖设备 LuCI 的鉴权强度
- 频段 / 小区锁定、网络模式切换均有 90 秒自动回退保护

## 已知问题

- **短信接收依赖固件补丁**：原厂 `sms_handler` 会破坏 WMS 服务，详见 [docs/sms-wms-issue.md](docs/sms-wms-issue.md)
- **签约速率仅在 5G NSA/SA 场景可用**：走 `AT+C5GQOSRDP`，4G 的 `AT+CGEQOSRDP` 与移远私有命令 `^DSAMBR`/`^DHCP` 在该固件均返回 `CME ERROR: 100`
- 原厂 Flutter 首页（`/`）保持不动，本项目的页面位于 `/app/`

## 文档

- [开发计划](docs/development-plan.md)
- [代理分流方案](docs/proxy-split-plan.md)
- [短信接收故障分析与修复](docs/sms-wms-issue.md)
- [WAN IPv6 间歇性丢失分析](docs/ipv6-loss-issue.md)
- [待办与优化清单](docs/backlog.md)

## 许可证

本项目采用 [MIT](LICENSE)。

`web/vendor/` 下的第三方资源保持各自许可：Tabler（MIT）、Tabler Icons（MIT）。

