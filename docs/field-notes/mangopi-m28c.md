# FM650-CN 现场实测记录（QModem 侧）

本文件只记录 **QModem 自身行为**相关问题：拨号模式、USB 重枚举后的恢复、AT 命令语义。
板级内容（设备树、SQM、风扇、按键、刷机）在 fork 的另一个仓库：
<https://github.com/sassalana/lede> 分支 `m28c-board`。

环境：MangoPi M28C（RK3528）/ LEDE 24.10.5 / kernel 6.12.80 /
Fibocom FM650-CN（unisoc，固件 86600.1000.00.05.17.20，SN MD6JQY007Z）/
中国电信 NR-SA n78 20MHz。QModem 基线 `fix/modem-scand-device-dedup-280` @ 8f48aa9。

## 1. 拨号模式：ECM 优于 NCM

同一晚、同一脚本、交替测量（整形关闭，避免掩盖差异）：

| 指标 | ECM (cdc_ether) | NCM (cdc_ncm) |
| --- | --- | --- |
| 模组网关 RTT | **0.80 ms**（0.58–1.26） | 2.29 ms（2.13–2.55） |
| WAN 空闲 RTT | **36.8 ms** | 58.4 ms |
| 单流 | 169 Mbps | 177 Mbps |
| 多流聚合 | **177 Mbps** | 166 Mbps |
| 满载 RTT | **103.5 ms** | 117.0 ms |

1. NCM 在模组内部固定多约 **1.5–1.9 ms** 延迟，三次测量可复现，**换内核也没有消失**。
2. 吞吐在噪声范围内（单流 NCM +5%，聚合 ECM +6%）。
3. `/sys/class/net/usb0/maxmtu = 1586`，该固件上报的 NTB 很小，NCM 聚合收益有限。
4. **保持 ECM**。`vendor/fibocom.sh` 的 unisoc 映射（ecm=34, ncm=36, rndis=38, mbim=40）正确。

## 2. USB 重枚举导致长时间断网（A1 / A3 / A4）

`AT+CFUN=15` 或切 USB 模式后模组重新枚举：

- `/dev/ttyUSB*` 编号每次不同：`{0,1,2,3}` / `{1,2,3,4}` / `{1,2,3}` 都出现过。
- 根 hub 与无数据网卡的节点（`usb1`/`usb4`/`1-1`）也触发 hotplug add，
  每槽位 5 次 × 8 秒无效重试后 `give up`，**且不再重扫**。
- 典型故障：

  ```text
  00:15:10  modem_scand: disabled slot=4-1.2 section=4_1_2
  00:15:35  added modem section=4_1_2 ... valid=2      <- 段 25 秒就重建好了
  00:18:23  网络才恢复（外部 restart qmodem_network）    <- 白等 2 分 48 秒
  ```

  根因：`at_dial_monitor` 循环**从不重读配置**，一直用启动时的 `at_port`/`driver`
  去拨一个已经不存在的串口。

| 编号 | 改动 |
| --- | --- |
| A1 | AT 连续失败 4 次后轻量重读 `at_port`/`path`/`driver`/`netdev`（**不调** `update_config`，它会发 AT 命令） |
| A3 | 重试从"5 次 × 8 秒"改为**时间窗口 + 指数退避**，默认 300 秒；`add_retry_max` 仅在 `add_retry_window=0` 时生效 |
| A4 | hotplug 过滤根 hub、interface 节点、`bDeviceClass=09` 设备 |

实机验证（`AT+CFUN=15`，无人工干预）：**38 秒恢复**（改动前 2 分 48 秒 + 需人工 restart）。
另一次 NCM→ECM 切换中 A1 在真实场景触发：

```text
[02:07:18] runtime config refreshed: at_port /dev/ttyUSB1 -> /dev/ttyUSB0, driver ncm -> ecm
[02:07:26] ip changed -> 10.144.162.50
```

## 3. AT 命令审计

起因：`AT+GTRNDIS` 参数顺序一直写反——语法合法、不报错，只是静默做错事。
于是把 unisoc 相关命令逐条对硬件过了一遍。

| 命令 | 实测 | 结论 |
| --- | --- | --- |
| `AT+GTRNDIS=?` | `(0,1),(1-6)` | 参数是 **`<nat>,<cid>`** |
| `AT+GTUSBMODE=?` | `(34-45)` | 18/24/30 全部非法 |
| `at_commands_*.json` unisoc 段 | ECM=18、NCM=18（重复）、MBIM=30、RNDIS=24 | **改为 34/36/38/40** |
| `ECM拨号断开 > AT+GTRNDIS=0,1` | = 关 NAT，**不是断开** | **改为 `AT+CGACT=0,1`** |
| `ecm_hang` unisoc 分支 | 用 GTRNDIS=0 当断开，且它返回 OK，旧 ERROR 兜底永不触发 | **改为 CGACT 优先** |
| `AT+CGACT=0,1` | OK，真正去激活 PDP | 采用 |
| `AT+GTDNS=1` / `AT+PSRAT?` / `AT+GTCELLLOCK?` / `AT+GTACT` 锁定值 | 正常 | 无需改动 |

未动 qualcomm 段的 18/30/24：与 `vendor/fibocom.sh` 的 qualcomm 映射一致，无硬件可证伪。

## 4. APN 与 PDP 被覆盖

`qmodem.<section>.apn` 为空时，`at_dial()` 下发 `AT+CGDCONT=<cid>,"<type>"`
（**不带 APN**），等于覆盖模组里预置的 APN。中国电信接受空 APN 所以看不出来，
换到要求 APN 的运营商就拨不上，LuCI 里也看不到 APN。

修复：UCI 没有 APN 时先用 `AT+CGDCONT?` 读出该 cid 的 APN 并落库，再用于拨号；
解析逻辑拆成 `parse_cgdcont_apn()` 以便测试。

## 5. 其它

- 关闭模组 NAPT 不可行：`AT+GTRNDIS=0,<cid>` 能执行，但 DHCP 仍只发私有地址，
  这版固件不支持把运营商 IP 交给主机（双层 NAT 消除不了）。
- `qmodem` 包里带了一个 net hotplug 钩子：网卡出现且**当前没有 cake/fq_codel/htb**
  时重启外部整形服务。它属于 qmodem 的 netdev 生命周期职责，故保留在本仓库。

## 6. 测试

`application/qmodem/tests/test_runtime_recovery.sh`，28 条断言：A1 的触发条件与
"不调 update_config"、AT 口缺失时跳过拨号、APN 解析（有值/空/无该 cid）、A3 的
deadline 与退避、A4 的 hub 过滤、SQM 钩子的 qdisc 判断。

编译机上跑全套（必须用 bash，部分用例依赖 `pipefail`）：

```sh
for t in application/qmodem/tests/*.sh; do bash "$t" || echo "FAIL $t"; done
```
