# IP 间流量监控（10.7.1.31 ↔ 对端）

目标：监控 10.7.1.31 和对端 IP 之间传输的流量，不管是哪个服务、哪个端口。

## 思路：直接数两个 IP 之间走的全部流量

不在 Gitea、MinIO 这些应用层面量，改在 .31 本机用 iptables 计数：

- `POSTROUTING` 链 `-d <对端>`：本机发往对端的字节（tx）
- `PREROUTING` 链 `-s <对端>`：本机从对端收到的字节（rx）

mangle 表的这两条链能看到所有进出流量（本机进程和容器转发都算），
不用管服务是 host 网络还是桥接网络。计数写进 node-exporter textfile，
北京的 Prometheus（已经在采 .31 的 node-exporter）直接采走。

默认监控两个对端（都在 10.7.1.31 上跑，改脚本顶部的 `PEERS` 一行就能增减）：

| 对端 | 方向含义 |
|---|---|
| 10.12.7.251 | tx 是 .31 发过去的 Gitea 代码，rx 是 .251 发来的 fetch 请求 |
| 10.12.7.235 | tx 是 .31→.235 的复制，rx 是 .235→.31 的复制（双向都在这里） |

注意：数的是两个 IP 之间的**全部**流量。如果 .31 和对端之间除了同步
还有别的流量（比如有人在浏览器里访问对端的页面），也会算进来。
一般同步流量占大头，看趋势和量级是够的。

## 和之前那个 Gitea 方案的关系

之前那个 `gitea-mirror-monitor.sh` 只数 80 端口的流量，专盯 Gitea 的
fetch。这个新脚本把它替代了：不分端口，两个 IP 之间所有流量都数，
Gitea 和 MinIO 的同步都在里面。旧脚本可以不用了。

## 部署步骤（都在 10.7.1.31 上，root）

### 1. 前置：node-exporter 开 textfile 采集

检查 .31 的 node-exporter 有没有开：

```bash
docker ps | grep -i node-exporter
docker inspect <容器名> --format '{{.Args}}' | grep -o 'textfile[^ ]*'
```

没有的话，在它的 compose 里加（按你实际的 service 写法改）：

```yaml
command:
  - '--collector.textfile.directory=/var/lib/node_exporter/textfile'
volumes:
  - /var/lib/node_exporter/textfile:/var/lib/node_exporter/textfile:ro
```

改完只重建这一个服务（`restart` 不会应用 compose 的改动，要用 `up -d` 重建）：`docker compose up -d node-exporter`。

### 2. 放脚本，建计数规则

```bash
cp ip-traffic-monitor.sh /usr/local/bin/
chmod +x /usr/local/bin/ip-traffic-monitor.sh
/usr/local/bin/ip-traffic-monitor.sh setup
```

`setup` 是幂等的，重复跑不会重复加规则。

### 3. 每分钟采集一次

root 的 crontab 加一行：

```
* * * * * /usr/local/bin/ip-traffic-monitor.sh collect
```

### 4. 验证

```bash
# 计数器在涨（bytes 列）
iptables -t mangle -L POSTROUTING -v -n -x | grep ip-traffic-to
iptables -t mangle -L PREROUTING -v -n -x | grep ip-traffic-from
# textfile 已生成
cat /var/lib/node_exporter/textfile/ip_traffic.prom
# Prometheus 里有数
curl -s 'http://10.7.1.146:9091/api/v1/query?query=ip_traffic_bytes_total'
```

然后在北京的 Grafana 里导入 `ip-traffic-dashboard.json`（选北京的
Prometheus 数据源），仪表盘上有 `peer` 变量可以切对端。

## 怎么读数

| 想看的 | PromQL |
|---|---|
| 发送速度（.31 → 对端） | `rate(ip_traffic_bytes_total{direction="tx"}[5m])` |
| 接收速度（对端 → .31） | `rate(ip_traffic_bytes_total{direction="rx"}[5m])` |
| 周期内发送量 | `increase(ip_traffic_bytes_total{direction="tx"}[$__range])` |
| 周期内接收量 | `increase(ip_traffic_bytes_total{direction="rx"}[$__range])` |
| 累计发送 / 接收量 | `ip_traffic_bytes_total{direction="tx"/"rx"}` |

按 `peer` 分组就是每个对端一条线；想看某一个对端，在仪表盘上选它，
或在查询里加 `peer="10.12.7.251"`。

## 注意事项

- 计的是线上的实际字节（含 IP/TCP 包头），就是带宽上跑的量。
- iptables 规则重启后会丢失，用 `iptables-persistent` 保存，
  或把 `setup` 放进开机启动。计数器清零后 Prometheus 的 `rate()` /
  `increase()` 会自动按 counter 重置处理，不用手动干预。
- 如果以后想加对端（比如再监控 .31 和另一台机器），改脚本顶部
  `PEERS`，重新跑一遍 `setup` 即可。

## 和所有 IP 之间的流量（ip-traffic-all.sh）

### 为什么不能直接“数所有 IP”

iptables 的计数是按规则来的：一条规则数它匹配到的流量，不会自动
按 IP 拆分。要统计“本机和所有 IP 之间”的流量，只有两条路：

1. **动态建规则**：发现一个对端就给它建两条计数规则（就是上面
   那个思路的扩展）。这是 `ip-traffic-all.sh` 做的事。
2. **抓包聚合**：在网卡上抓包，按源/目的 IP 聚合再暴露给
   Prometheus。这是 promacct / pmacct / ntopng 的路子，要多跑
   一个抓包进程，比动态规则重。

### 方案一（推荐）：动态规则脚本

`ip-traffic-all.sh`，一个命令 `sync`，放 cron 每分钟跑：

```bash
cp ip-traffic-all.sh /usr/local/bin/
chmod +x /usr/local/bin/ip-traffic-all.sh
# root 的 crontab 加一行：
* * * * * /usr/local/bin/ip-traffic-all.sh sync
```

每分钟它做三件事：

1. **发现对端**：从 `ss`（TCP/UDP 连接）和 `conntrack`（能抓到
   ss 一分钟轮询可能错过的短连接和 UDP）里找出本机正在通话的
   对端 IP，加上脚本顶部 `SEED_PEERS` 里写死的（默认就是
   10.12.7.251 和 10.12.7.235，即使一时没连接也保留规则）。
   回环、链路本地、组播、本机自己的 IP 会过滤掉。
2. **给每个对端建两条计数规则**（和固定版一样的 `POSTROUTING -d`
   / `PREROUTING -s`，comment 格式也一样，所以固定版建过的规则
   不会重复建）。规则一旦建好就一直在内核里计数，连接断了也不丢。
3. **清理**：超过 `PRUNE_DAYS`（默认 7 天）没再见到的对端删规则；
   读全部计数写进 textfile，指标名和固定版一样
   （`ip_traffic_bytes_total{direction,peer}`），同一份仪表盘
   不用改，`peer` 变量里会自动列出所有对端。

可调的三个参数都在脚本顶部：`SEED_PEERS`（固定对端）、
`PRUNE_DAYS`（默认 7 天）、`MAX_PEERS`（默认 200 个对端上限，
防规则和指标爆炸）。stub 测试过：发现（ss + conntrack，含 IPv6
和短连接）、建规则、写 .prom、未过期保留、过期清理都正常。

**注意：固定版和动态版二选一，不要同时跑**，它们写同一个
`.prom` 文件。动态版的对端集合是固定版的超集，选动态版就够了。

一个提醒：一个对端 = 2 条 Prometheus 序列（tx/rx）。如果这台机器
对外暴露、会和成千上万个随机 IP 通话，序列数会涨得很厉害；
那时把 `MAX_PEERS` 调小，或者只监控内网段。内网服务器一般对端
就几十个，不用担心。

### 方案二：现成项目 promacct

[kumina/promacct](https://github.com/kumina/promacct)：2016 年 Kumina
为 Prometheus 写的抓包统计工具，libpcap 抓包、按源/目的 IPv4 聚合、
9112 端口暴露指标，思路上就是为“和所有 IP 的流量”做的。但它只有
27 stars、9 年没更新了，指标是 histogram 形式（`promacct_packet_size_bytes_*`），
还要自己用 C++ 编译。不如动态规则脚本省事，知道有这个项目就行。

其他搜到的都不合适：`dnetexporter` 要事先在 JSON 里写死要监控的
IP 对，不是“所有 IP”；`nfprom` 也是按规则出数，同样要先有
per-IP 的规则；ntopng / pmacct 是全套流量分析，太重了。

## 换 IP

完整说明见 `IP间流量监控.md`，这里只写操作：

### 换对端 IP（peer）

只改 `ip-traffic-all.sh` 顶部的两个变量，改完跑一次 `sync`：

- **加一个对端**：IP 加到 `SEED_PEERS`。
- **减一个对端**：IP 从 `SEED_PEERS` 删掉，**并加到
  `EXCLUDE_PEERS`**，再跑一次 `sync`，规则自动删除。只从
  `SEED_PEERS` 里删是不够的——它还在通话的话会被重新发现加回来。
- **换对端（A 换成 B）**：B 加到 `SEED_PEERS`，A 从 `SEED_PEERS`
  删掉并加到 `EXCLUDE_PEERS`，跑一次 `sync`。
- **只在仪表盘上换着看**：不用改脚本，`peer` 变量里选就行。

### 换主机（把这套搬到另一台机器）

脚本和仪表盘里都没有写死主机 IP，直接搬：

1. 脚本拷到新机器，`SEED_PEERS` 改成新机器要盯的对端（不改也行，
   发现机制会自动找）。
2. 新机器的 node-exporter 同样开 textfile（参数 + 挂载，
   `docker compose up -d node-exporter` 重建）。
3. Prometheus 要能抓到新机器的 node-exporter（Node job 里有这个目标）。
4. 仪表盘不用改：`instance` 变量会自动列出新主机，`peer` 变量列出
   新主机的对端。计数从部署那一刻开始，旧机器的历史数据保留在
   Prometheus 里。
