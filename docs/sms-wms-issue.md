# 短信接收故障：原因与解决方案

适用机型：Compal Cat Q10（HT63 / MT6890 / T750），OpenWrt 19.07-SNAPSHOT
Modem 固件：`MOLY.NR15.R3.MD700.MP.V39.P24, 2024/08/06`
记录时间：2026-12-11

## 1. 现象

- 短信收件箱一开始能收到短信，累计收到若干条（约 5 条）后彻底收不到新短信
- `cricli sms_capacity`、`cricli get_msg_list` 持续返回 `rc: 0, error: 2`，后期出现 `rc: 10`
- SIM 存储始终 `0/50`，`AT+CMGL="ALL"` 读不到任何内容
- 手动刷新短信页报「modem 短信服务未就绪，请稍后重试」
- 重启设备无效；只有重置 modem（`AT+CFUN=1,1`）能短暂恢复
- 发送方向一直正常（`AT+CMGS` 返回 `+CMGS: 25 OK`）

## 2. 结论（两个独立缺陷）

### 缺陷 A：原厂 sms_handler 把 WMS 打挂（主因）

链路是这样的：

```
modem 收到短信
  └─> crid / libcriwms.so 收到 WMS 指示（WMS IND）
        └─> libcriwms 拉起 /sbin/sms_handler
              └─> cricli light_msg_list      ← 该命令在当前固件中不存在，返回 error 2
              └─> cricli read_sms_body ...
              └─> cricli del_sms ...
```

`/sbin/sms_handler` 是原厂脚本，内部使用 `cricli light_msg_list`。但本固件的 `cricli`
只提供 `get_msg_list`（见 `cricli help` 的 WMS 段落），`light_msg_list` 不存在，
每次调用都会返回 `error 2`，并且会破坏 CRI WMS 的内部状态：

- 每次收到短信 → 触发一次 `sms_handler` → WMS 状态被破坏一次
- 破坏累积后 WMS 彻底卡死，之后所有 WMS 调用都 `error 2`，新短信全部丢失
- 该脚本还有一处自身缺陷：`if [ "$lineCnt" -gt 3 ]`，会跳过列表前 3 条

配套的日志证据：

```
daemon.info ril_indicator: cri_wms_ind_register error: 10.
user.err : unable to find ril_wms_get_async_info symbol
user.err : unable to find ril_wms_async_msg_handler symbol
user.err : wms_ind_monitor invalid recv_length = 0, skip it.
user.err : Failed to execute ril_wms_get_msg_list_handler:2097166
```

### 缺陷 B：emoji 短信按 CESU-8 入库，前端显示为空（次要）

带 emoji 的短信（如 `👌🏻`）实际上已经收到并入库，但 `cricli get_msg_list`
把 UCS2 代理对按 **CESU-8** 输出（`ED A0BD EDB18C`），不是合法 UTF-8，
浏览器无法解码，表现为「这条没收到」。

原始内容十六进制：

```
E5A5BD E79A84 EDA0BD EDB18C EDA0BC EDBFBB E38082   →  好的👌🏻。
```

## 3. 排查过程（关键实验）

| 实验 | 结果 | 推论 |
| --- | --- | --- |
| AT 发送短信 | `+CMGS: 25 OK` | SIM、注册、短信中心均正常 |
| 监听 SIM 存储 90 秒 | 一直 `0/50` | 消息没有落到 SIM |
| `AT+CFUN=1,1` 重置 modem | `sms_capacity` 短暂恢复 `Free storage size: 50` | 卡死状态在 modem 侧，可清 |
| 重置后立即发一条短信 | 12 秒内 `sms_capacity` 变回 `error: 2` | 短信到达会触发 WMS 崩溃 |
| 替换 sms_handler 为空操作后重置 modem | 连续收 7 条正常入库，WMS 保持健康 | 确认元凶是原厂脚本 |
| 检查 overlay | `libcriwms.so`、`crid`、`cricli` 与 `/rom` 完全一致 | 不是文件损坏，是该固件自身缺陷 |

补充：`cricli set_pref_rat`、LTE/SGs、关闭 IMS 短信等网络侧尝试均无效，
说明与无线制式（5G SA / LTE）无关。

## 4. 解决方案

### 4.1 替换原厂 sms_handler（核心）

仓库文件：[device/sbin/sms_handler](../device/sbin/sms_handler)，部署到 `/sbin/sms_handler`：

```sh
#!/bin/sh
echo "[sms_handler] disabled (catq10 patch, see docs/sms-wms-issue.md)" > /dev/kmsg
exit 0
```

短信改由 `/usr/lib/catq10/sms_sync.lua` 用 `cricli get_msg_list` 统一读取、
写入 `smsDB.db`、再 `cricli del_sms` 清理 SIM。

原版备份：`/data/catq10/sms_handler.orig`
回滚：`cp -a /rom/sbin/sms_handler /sbin/sms_handler`

### 4.2 短信同步与页面轮询解耦

- `m=sms`（收件箱）只读本地库，不再在页面轮询里访问 modem
- `m=sms_sync` 手动触发一次同步（20 秒限频），刷新按钮先同步再读库
- 背景服务 `catq10sms` 每 20 秒同步一次

### 4.3 就绪判断不再依赖 WMS 容量接口

`m=sms_sync` 判断就绪时使用 `atcli 'AT+CPMS?'`，而不是 `cricli sms_capacity`，
避免出现「同步成功但报未就绪」的误报。

### 4.4 emoji（CESU-8）转码

[device/api.lua](../device/api.lua) 中 `fix_surrogates()` 在读取短信内容时把
CESU-8 代理对转成标准 4 字节 UTF-8：

```
IN  = E5A5BD E79A84 EDA0BD EDB18C EDA0BC EDBFBB E38082
OUT = E5A5BD E79A84 F09F918C F09F8FBB E38082   →  好的👌🏻。
```

## 5. 部署

```sh
./deploy.sh
```

`tools/deploy.py` 会把 `device/sbin/sms_handler` 上传到 `/sbin/sms_handler`，
并纳入部署前备份与回滚清单。回滚时若无备份，会从 `/rom/sbin/sms_handler`
还原原厂脚本。

## 6. 验证方法

```sh
# 1. WMS 健康
cricli sms_capacity            # 期望：Free storage size: 50（或剩余数量）
cricli get_msg_list            # 期望：rc: 0, error: 0

# 2. 收短信
# 用手机发一条到 SIM 号码，20 秒内应入库
sqlite3 /data/misc/smsDB.db 'select ID,PHONE,DATETIME,CONTENT from sms order by ID desc limit 5;'
atcli 'AT+CPMS?'               # 期望：SM 计数回到 0

# 3. 补丁生效
head -3 /sbin/sms_handler      # 期望：包含 catq10 patch
logread | grep sms_handler     # 期望：只有 disabled 标记
```

连续收发 5 条以上是重点用例（原故障就在这个量级触发）。

## 7. 已知限制

- 若 WMS 已经卡死（`error: 2` / `rc: 10`），需要先 `atcli 'AT+CFUN=1,1'`
  重置一次 modem 才会恢复；此后补丁可防止再次卡死
- `cricli del_sms` 的索引语义与 `get_msg_list` 的 ID 存在偏移，删除失败时
  SIM 会短暂堆积，但不影响入库
- 该补丁覆盖的是固件文件，OTA 升级固件后需要重新部署
