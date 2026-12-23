# IP 间流量监控 — 完整方案

## 目标

统计一台主机（当前是 10.7.1.31）和所有对端 IP 之间的流量：每个对端的
发送 / 接收速度，以及一段时间内用了多少流量（数据量）。

## 架构

```
流量经过本机
  → iptables mangle 计数规则（内核，每字节都数）
  → ip-traffic-all.sh（cron 每分钟跑：发现对端、建规则、读计数）
  → /var/lib/node_exporter/textfile/ip_traffic.prom
  → node-exporter textfile 采集器（读 .prom 文件）
  → Prometheus（北京 10.7.1.146:9091，Node job）
  → Grafana 仪表盘（ip-traffic-dashboard.json）
```

为什么是这个架构：

- iptables 的计数是按规则来的，不会自动按 IP 拆分，所以要动态建规则。
- 内核计数器每字节都数，准确；脚本只负责读数和发现对端，不自己抓包，
  不新增服务和端口。
- 复用已有的 node-exporter + Prometheus，不用再装 exporter。

## 文件清单（~/workspace/ip-traffic-monitor/）

| 文件 | 说明 |
|---|---|
| `ip-traffic-all.sh` | 主脚本（动态版，推荐） |
| `ip-traffic-monitor.sh` | 固定 2 个 IP 的旧版，已被动态版替代，二选一，不要同时跑 |
| `ip-traffic-dashboard.json` | Grafana 仪表盘（6 个面板） |
| `ip-traffic.md` | 技术说明（原理、部署、注意事项） |
| `IP间流量监控.md` | 本文件（完整方案总结） |

## 工作原理

1. **发现对端**：每分钟从 `ss`（TCP/UDP 连接）和 `conntrack`（能抓到
   一分钟轮询可能错过的短连接和 UDP）里找出本机正在通话的对端 IP，
   再加上 `SEED_PEERS` 里写死的对端。回环、链路本地、组播、本机 IP
   会过滤掉。
2. **计数规则**：每个对端两条 iptables mangle 规则：
   - `POSTROUTING -d <对端>`：本机发往对端的字节（tx）
   - `PREROUTING -s <对端>`：本机从对端收到的字节（rx）
   规则一旦建好就一直在内核里计数，连接断了也不丢；数的是线上
   的实际字节（含 IP/TCP 包头）。
3. **清理**：超过 `PRUNE_DAYS`（默认 7 天）没再见到的对端删规则；
   `EXCLUDE_PEERS` 里的 IP 永远不建规则、之前建过的删掉；
   `MAX_PEERS`（默认 200）限制对端数量，防规则和指标爆炸。
4. **读数**：每分钟读全部计数，原子写入 `.prom` 文件，node-exporter
   暴露，Prometheus 采走。

脚本顶部的可调参数：`SEED_PEERS`、`EXCLUDE_PEERS`、`PRUNE_DAYS`、
`MAX_PEERS`。改完跑一次 `sync` 就生效（或等 cron）。

## 指标与读法

指标：`ip_traffic_bytes_total{direction="tx"|"rx", peer="<对端IP>"}`

| 想看的 | PromQL |
|---|---|
| 发送速度（本机 → 对端） | `rate(ip_traffic_bytes_total{direction="tx"}[5m])` |
| 接收速度（对端 → 本机） | `rate(ip_traffic_bytes_total{direction="rx"}[5m])` |
| 周期内发送量 | `increase(ip_traffic_bytes_total{direction="tx"}[$__range])` |
| 周期内接收量 | `increase(ip_traffic_bytes_total{direction="rx"}[$__range])` |
| 累计发送 / 接收量 | `ip_traffic_bytes_total{direction="tx"/"rx"}` |

注意：

- 速度是每分钟的平均值，1 分钟内的尖峰会被抹平；总量是准的。
- 数的是线上字节（含包头），比应用层传的文件本身大约多 3%（大包时）。
- 计数从规则建好那一刻开始，之前的流量不算。
- `rate()` / `increase()` 至少要 2 个采样点，刚部署时等几分钟才有图。

## 部署（已在 10.7.1.31 上完成，2026-12-09）

1. node-exporter 开 textfile 采集：compose 里加
   `--collector.textfile.directory=/var/lib/node_exporter/textfile`，
   再挂一个只读卷
   `/var/lib/node_exporter/textfile:/var/lib/node_exporter/textfile:ro`，
   用 `docker compose up -d node-exporter` 重建（`restart` 不会应用
   compose 改动）。
2. 脚本放 `/usr/local/bin/ip-traffic-all.sh`，root 的 crontab 加一行：
   `* * * * * /usr/local/bin/ip-traffic-all.sh sync`。
3. Grafana 导入 `ip-traffic-dashboard.json`，选北京的 Prometheus 数据源。
4. 验证链路：`cat` 那个 `.prom` 有数 → `curl 10.7.1.31:9100/metrics`
   能 grep 到 `ip_traffic_bytes_total` → Prometheus API 查到 4 条序列
   → 仪表盘出图。

## 换 IP

### 换对端 IP（peer）

只改脚本顶部的两个变量，改完跑一次 `sync`（或等 cron）：

- **加一个对端**：把 IP 加到 `SEED_PEERS`。下次 sync 自动建规则开始
  计数。注意计数从建规则那一刻开始，之前的流量不算。
- **减一个对端**：把 IP 从 `SEED_PEERS` 里删掉，**并加到
  `EXCLUDE_PEERS`**，再跑一次 sync，规则会自动删除、退出 state
  和 `.prom`。只从 `SEED_PEERS` 里删是不够的——如果它还在通话，
  `ss` / `conntrack` 会重新发现它并加回来，所以必须进
  `EXCLUDE_PEERS`。
- **换对端（A 换成 B）**：B 加到 `SEED_PEERS`，A 从 `SEED_PEERS`
  删掉并加到 `EXCLUDE_PEERS`，跑一次 sync。
- **只在仪表盘上换着看**：不用改脚本，仪表盘 `peer` 变量里选就行；
  想一次看几个对端就多选几个。

### 换主机（把这套搬到另一台机器）

脚本和仪表盘里都没有写死主机 IP（HELP 文本和标题都用的是通用写法 /
`$instance` 变量），所以直接搬：

1. 脚本拷到新机器，`SEED_PEERS` 改成新机器要盯的对端（不改也行，
   发现机制会自动找；`EXCLUDE_PEERS` 按需）。
2. 新机器的 node-exporter 同样开 textfile（参数 + 挂载，
   `docker compose up -d node-exporter` 重建）。
3. Prometheus 要能抓到新机器的 node-exporter（Node job 里有这个目标；
   没有就加一个 static_config）。
4. 仪表盘不用改：`instance` 变量会自动列出新主机，标题里的
   `$instance` 也会跟着变；`peer` 变量列出新主机的对端。
5. 注意：新机器的计数从部署那一刻开始，历史数据没有；旧机器的
   序列保留在 Prometheus 里（按 retention），不会丢。

## 资源占用

- 不建立任何 TCP 连接（`ss` / `conntrack` / `iptables` 都是只读的
  本地查询），不造成连接数累加。
- 不是常驻进程，每分钟跑一次、跑完退出；内核规则每条一百多字节，
  最多 200 对端 × 2 条，几十 KB；state 文件和 `.prom` 每次重写，
  大小固定。
- 每分钟只写两个几 KB 的小文件；每分钟 CPU 几十到一两百毫秒。
- Prometheus 里每个对端 2 条序列，最多 400 条活跃序列。

## 常见问题

- **仪表盘 No data**：先确认 Prometheus 里有数
  （API 查 `ip_traffic_bytes_total`）；刚部署时 `rate()` /
  `increase()` 要 2 个以上采样点，等几分钟再刷新；`peer` 变量
  的查询必须用 `=~`（2026-12-09 修过一个 `=` 的 bug）。
- **计数一直是 0**：检查 iptables 规则计数
  `iptables -t mangle -L POSTROUTING -v -n -x | grep ip-traffic`，
  确认规则建好后有流量经过；计数从建规则后才开始。
- **规则重启后丢失**：iptables 规则不持久，重启后跑一次 `sync`
  就按 state 文件把规则重建回来；也可以用 `iptables-persistent` 保存。
- **对端太多**：调小 `MAX_PEERS`，或只监控内网段。
