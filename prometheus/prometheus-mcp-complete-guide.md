# Prometheus MCP Server 完整指南：Linux 部署 + 接入 pi + 使用案例

> 本文档由三份文件合并而成：部署指南（`prometheus-mcp-linux-deploy.md`）、Docker Compose 文件（`docker-compose.prometheus-mcp.yml`，内容见第 3.2 节代码块，与独立文件一致）、使用案例（`prometheus-mcp-usage-cases.md`）。三份独立文件原样保留，改动时以本合并文档为准、同步更新独立文件。
> 版本：v0.19.0-rc.0（2026-12-04 核实）。依据上游仓库 [prometheus/prometheus-mcp](https://github.com/prometheus/prometheus-mcp)（README + Releases）。

## 第一部分：Linux 部署 + 接入 pi
> 依据上游仓库 [prometheus/prometheus-mcp](https://github.com/prometheus/prometheus-mcp)（README + Releases，2026-12-04 核实）。
> 版本：**v0.19.0-rc.0**（2026-12-04 核实：v0.19.0 正式版尚未发布，当前最新是这个 RC；最新稳定版是 v0.19.0 之前的 v0.18.0，但那是旧命名 `prometheus-mcp-server`，不用）。v0.19.0 是 Prometheus 官方组织下的第一个 release；二进制由 `prometheus-mcp-server` 改名 `prometheus-mcp`，环境变量前缀由 `PROMETHEUS_MCP_SERVER_` 改为 `PROMETHEUS_MCP_`，旧变量会被静默忽略。
> 有新版时去 [Releases 页](https://github.com/prometheus/prometheus-mcp/releases)确认，把下面命令里的 `0.19.0-rc.0` 换成新版本号即可。

### 0. 架构：MCP server 不用跑在 pi 那台机器上

```
pi（Windows，agent）
  │  Streamable HTTP
  ├─→ http://10.12.7.207:8280/mcp ──→ Prometheus 老栈 10.12.7.207:9091
  └─→ http://10.7.1.146:8280/mcp  ──→ Prometheus 北京 10.7.1.146:9091
```

- MCP server 有两种传输模式：`stdio`（本地进程，pi 启动它）和 `http`（跑成一个网络服务，pi 通过 URL 连过去）。放 Linux 监控主机上用的是 **HTTP 模式**，MCP 端点在 `/mcp`。
- **一个 MCP server 只连一个 Prometheus 地址**。两个栈要在两台主机上各部署一个，pi 里注册两个名字。
- 部署位置就选 Prometheus 本机（207 和 146），MCP 到 Prometheus 走 `127.0.0.1:9091`，不经过外网。

### 1. 准备工作（每台主机）

```bash
uname -m                          # 确认架构：x86_64 用 linux-amd64，aarch64 用 linux-arm64
curl -s http://127.0.0.1:9091/-/healthy   # 确认本机 Prometheus 在跑，应返回 200
```

- 207：Prometheus 是 `10.12.7.207:9091`；146：Prometheus 是 `10.7.1.146:9091`。
- pi 所在的 Windows 机器要能访问 `10.12.7.207:8280`（先在 Windows 上 `curl http://10.12.7.207:8280/-/healthy` 试一下，部署完再测）。

### 2. 方式一：systemd 二进制部署（推荐）

tar 包里自带 systemd 文件，装完默认就是 **HTTP 模式跑在 `:8080`**，不用再加 `--mcp.transport`；但本机 8080 已被占用，下面用 override 把监听端口改成 `:8280`。以下命令在目标主机（207 或 146）上以 root 执行：

```bash
cd /tmp
wget https://github.com/prometheus/prometheus-mcp/releases/download/v0.19.0-rc.0/prometheus-mcp-0.19.0-rc.0.linux-amd64.tar.gz
tar -xzf prometheus-mcp-0.19.0-rc.0.linux-amd64.tar.gz
cd prometheus-mcp-0.19.0-rc.0.linux-amd64
install -m 0755 prometheus-mcp /usr/bin/prometheus-mcp
install -m 0644 prometheus-mcp.service /etc/systemd/system/
```

> 如果 wget 返回 404，去 Releases 页确认该版本的实际包名（RC 版的包名以 `-rc.0` 结尾）。

unit 默认连的是 `http://127.0.0.1:9090`，而两台主机的 Prometheus 都是 **9091**，必须改；同时把监听端口从默认的 8080 改成 8280，并把工具白名单加上（只开查询类，不注册 `reload`/`quit`）：

```bash
systemctl edit prometheus-mcp.service
```

在编辑器里写入：

```ini
[Service]
Environment=PROMETHEUS_MCP_PROMETHEUS_URL=http://127.0.0.1:9091
Environment=PROMETHEUS_MCP_WEB_LISTEN_ADDRESS=:8280
Environment=PROMETHEUS_MCP_MCP_TOOLS=list_alerts,list_rules,list_targets
```

> 说明：`--mcp.tools` 的语义是“核心工具（query、range_query、查指标/标签、读文档、runbook）常驻，再追加白名单里的工具”。上面这样配，最终注册的是核心 11 个 + `list_alerts`、`list_rules`、`list_targets`，`reload`/`quit` 不会出现。想只留核心工具就写 `PROMETHEUS_MCP_MCP_TOOLS=core`。

启动并验证：

```bash
systemctl enable --now prometheus-mcp.service
systemctl status prometheus-mcp.service --no-pager
curl -s http://127.0.0.1:8280/-/healthy        # 应返回 200
curl -s http://127.0.0.1:8280/-/ready          # 就绪后返回 200
ss -tlnp | grep 8280
```

看日志：`journalctl -u prometheus-mcp.service -f`。

### 3. 方式二：Docker 部署（可选）

官方镜像是 `docker.io/prom/prometheus-mcp`（另有 `quay.io/prometheus/prometheus-mcp` 和 `ghcr.io/prometheus/prometheus-mcp`）。注意 README 里的 Docker 一节还写着旧镜像 `ghcr.io/tjhop/prometheus-mcp-server`，那个已经不再发新版，**不要用**。

#### 3.1 docker run

```bash
docker run -d --name prometheus-mcp --restart unless-stopped \
  -p 8280:8080 \
  docker.io/prom/prometheus-mcp:v0.19.0-rc.0 \
  --prometheus.url http://10.12.7.207:9091 \
  --mcp.transport http \
  --web.listen-address :8080 \
  --mcp.tools=list_alerts \
  --mcp.tools=list_rules \
  --mcp.tools=list_targets
```

- `--prometheus.url` 写宿主机 IP，因为容器内 `127.0.0.1` 指的是容器自己。
- 容器内部保持默认的 8080 不用改，只把宿主机侧映射成 8280（端口冲突只发生在宿主机上）。
- 同样用 `curl -s http://127.0.0.1:8280/-/healthy` 验证。

#### 3.2 docker compose（推荐，完整文件内容见下文代码块）

把文件拷到主机上（例如 `/opt/acoinfo/swfactory/prometheus-mcp/docker-compose.yml`），然后：

```bash
cd /opt/acoinfo/swfactory/prometheus-mcp
docker compose up -d
docker compose ps
curl -s http://127.0.0.1:8280/-/healthy   # 应返回 200
```

文件内容（207 老栈；146 上部署时把 `10.12.7.207` 改成 `10.7.1.146`）：

```yaml
services:
  prometheus-mcp:
    image: docker.io/prom/prometheus-mcp:v0.19.0-rc.0
    container_name: prometheus-mcp
    restart: unless-stopped
    ports:
      - "8280:8080"
    command:
      - --prometheus.url=http://10.12.7.207:9091
      - --mcp.transport=http
      - --web.listen-address=:8080
      - --mcp.tools=list_alerts
      - --mcp.tools=list_rules
      - --mcp.tools=list_targets
```

- 这是独立的 compose 文件，和监控栈分开管理；升级只改 `image` 的 tag 然后 `docker compose up -d`。
- 如果想并进监控栈已有的 compose 文件里当一个 service，直接把上面 `prometheus-mcp:` 这一段贴进去，`--prometheus.url` 换成 compose 内服务名即可（例如 `http://prometheus:9091`，前提是同一个 network）。
- 停止/删除：`docker compose down`（只停这个服务，不动监控栈）。

### 4. pi 侧配置

pi 的 MCP 配置在 `~/.pi/agent/mcp.json`，Windows 上是 `C:\Users\<用户名>\.pi\agent\mcp.json`。两个栈都部署完后写成这样（146 没部署完之前，先只留 `prometheus-207` 这一段）：

```json
{
  "mcpServers": {
    "prometheus-207": {
      "url": "http://10.12.7.207:8280/mcp"
    },
    "prometheus-bj": {
      "url": "http://10.7.1.146:8280/mcp"
    }
  }
}
```

也可以让 pi 自己写进去：

```
pi mcp add prometheus-207 --url http://10.12.7.207:8280/mcp
pi mcp add prometheus-bj --url http://10.7.1.146:8280/mcp
```

验证：重启 pi（或在 pi 里跑 `/reload`），然后跑 `pi mcp list`——它会连上每个 server，打印状态、工具列表和错误。工具列表里应该有 `query`、`range_query`、`list_alerts`、`list_rules`，**没有** `reload`、`quit`。

> 如果 MCP 和 pi 在同一台 Linux 机器上，也可以用 stdio 形式（pi 启动本地进程），配置换成 `command` + `args`：
>
> ```json
> { "mcpServers": { "prometheus-207": {
>   "command": "/usr/bin/prometheus-mcp",
>   "args": ["--prometheus.url", "http://127.0.0.1:9091", "--mcp.tools=list_alerts", "--mcp.tools=list_rules", "--mcp.tools=list_targets"]
> } } }
> ```
>
> 但你的 pi 在 Windows 机器上，所以 HTTP 远程方式才是对的。

### 5. 双栈部署清单

| 主机 | Prometheus | MCP server 地址（pi 里填的 URL） | pi 里的名字 |
|---|---|---|---|
| 10.12.7.207（老栈） | http://127.0.0.1:9091 | http://10.12.7.207:8280/mcp | prometheus-207 |
| 10.7.1.146（北京） | http://127.0.0.1:9091 | http://10.7.1.146:8280/mcp | prometheus-bj |

### 6. 安全

- **HTTP 端点默认没有鉴权**，谁能访问到就能查 Prometheus。只放内网用，不要往公网映射 8280；pi 如果在家里，就走 Tailscale 连内网地址，不要直接暴露端口。
- 工具白名单只开查询类（上面第 2 节的做法）；**绝对不要加 `--dangerous.enable-tsdb-admin-tools`**，那会开 `delete_series` / `clean_tombstones` / `snapshot`，agent 可能删数据。
- 想加鉴权的话，MCP server 支持 `--web.config.file`（exporter-toolkit 的 web 配置，可配 basic auth / TLS）。
- 风险提示：你们的 Prometheus 本身也没有鉴权，MCP 8280 端口的暴露面和 Prometheus 的 9091 相同——管好 8280 就等于管好 9091。

### 7. 验证与排错

| 现象 | 查哪里 |
|---|---|
| 服务起不来 | `systemctl status prometheus-mcp`、`journalctl -u prometheus-mcp -e`（最常见是 `--prometheus.url` 还是默认的 9090，或 tar 包架构下错了） |
| 本机 curl 8280 不通 | `ss -tlnp \| grep 8280`，确认进程在监听；`curl -s http://127.0.0.1:8280/-/healthy` 应返回 200 |
| pi 机器上 curl 207:8280 不通 | 两台机器不在同一网段 / 防火墙挡了 8280；先在 207 本机验证，再查网络 |
| `pi mcp list` 显示错误 | 按它打印的错误排查：connection refused 是 MCP server 没起来或地址错；404 是 URL 末尾少了 `/mcp` |
| `curl http://10.12.7.207:8280/mcp` 返回 405 | **正常**。HTTP 模式只接受 POST，GET 返回 405 说明端点是通的 |
| 工具列表里出现 `reload` / `quit` | `PROMETHEUS_MCP_MCP_TOOLS` 白名单没生效，检查 override 文件：`systemctl cat prometheus-mcp.service`，改完 `systemctl restart prometheus-mcp.service` |

### 8. 接好之后能问 pi 什么

- “现在北京站有哪些告警在 firing？”→ `list_alerts`
- “10.7.1.31 过去一小时的 TCP 连接数曲线”→ `range_query`（`node_netstat_Tcp_CurrEstab`）
- “NodeDiskUsageWarning 为什么在 AH250 上没触发？”→ `list_rules` 看规则 + `query` 查 `node_filesystem_avail_bytes`
- “帮我写个新规则，磁盘 %util 超过 85% 告警”→ 先 `docs_search` 查 PromQL 写法，再 `query` 验证表达式能出数
- “这个指标名是什么意思？”→ `metric_metadata`

### 附：关键链接

- 仓库：https://github.com/prometheus/prometheus-mcp
- Releases（含 tar 包、镜像 tag）：https://github.com/prometheus/prometheus-mcp/releases
- MCP 注册表：`io.github.prometheus/prometheus-mcp`（指向 `docker.io/prom/prometheus-mcp`）

## 第二部分：接入 pi 之后怎么用（最佳实践案例）
> 前提：pi 的 `mcp.json` 里已注册 `prometheus-207`（10.12.7.207:8280/mcp）和 `prometheus-bj`（10.7.1.146:8280/mcp），工具白名单是核心查询工具 + `list_alerts`、`list_rules`、`list_targets`（没有 `reload`/`quit`，改不了配置，只能查）。
>
> 每个案例都给了能直接复制给 pi 的原话。**每次提问先指明用哪个栈**，两个栈的指标名一样，查错栈结论全错。

### 案例 1：双栈每日巡检（最常用）

**场景**：早上看一眼两个栈的健康状况：哪些告警在响、哪些 target 挂了。

**直接复制给 pi**：

```
用 prometheus-207 和 prometheus-bj 分别查一下：现在 firing 的告警有哪些，
down 的 target 有哪些，按严重程度汇总成一张表告诉我。
```

**背后用的工具**：`list_alerts`、`list_targets`。

**注意**：让 pi 两个栈都查，不要只查一个；告警按 firing / pending 分开列，pending 的先不用管。

### 案例 2：告警没触发，定位规则本身的问题

**场景**：AH250 根分区用了 85%，但 `NodeDiskUsageWarning` 从没触发过——到底是规则不存在、表达式算出来没超阈值，还是规则在另一个栈的文件里？

**直接复制给 pi**：

```
AH250（10.12.7.250）根分区用了 85%，但 NodeDiskUsageWarning 从没触发。
用 prometheus-207 查：这个规则在不在、表达式是什么、现在算出来的值是多少、
规则状态是 firing 还是 inactive，再告诉我为什么没触发。
```

**背后用的工具**：`list_rules`（看规则在不在、状态如何）、`query`（现场算表达式的值）。

**注意**：这是 `list_rules` 最有用的地方——它读的是 Prometheus 实际加载的规则，不是你以为写进文件里的规则。规则在北京文件里、没进老栈文件，这种问题一眼就能看出来。

### 案例 3：黑盒探测告警，判断是服务挂了还是探测有问题

**场景**：`ECMP_test`（10.12.7.250:19010）的 `ProbeFailed` 一直在响。

**直接复制给 pi**：

```
ECMP_test（10.12.7.250:19010）的 ProbeFailed 一直在告警。
用 prometheus-207 查过去 24 小时 probe_success 和 probe_http_status_code 的曲线，
判断是目标服务挂了，还是探测本身有问题。
```

**背后用的工具**：`range_query`。

**注意**：`probe_http_status_code` 只有在有 HTTP 响应时才有数据——如果连状态码的序列都没有，说明目标根本没响应（服务挂了或端口不通），不是返回了 500。

### 案例 4：写新规则之前，先验证表达式能出数

**场景**：想加一条磁盘 %util 告警规则，但不确定表达式写得对不对、指标存不存在。先验证，再写进文件。

**直接复制给 pi**：

```
我想加一条规则：磁盘 %util 超过 85% 持续 5 分钟告警。
先帮我确认 node_exporter 有没有 node_disk_io_time_seconds_total 这个指标，
再用过去 1 小时的数据验证表达式
(avg(rate(node_disk_io_time_seconds_total[5m])) by (device, instance) * 100) > 85
能不能出数。出数了再把完整的规则写出来。
```

**背后用的工具**：`metric_metadata` / `series`（确认指标存在）、`range_query`（验证表达式）。

**注意**：先验证再落盘，顺序别反。表达式验证通过不等于规则能触发——还要确认阈值和持续时间（`for: 5m`）合理。

### 案例 5：容量趋势——磁盘按这个速度多少天会满

**场景**：10.7.1.31 磁盘一直在涨，想知道按当前速度多久会满，提前规划清理。

**直接复制给 pi**：

```
用 prometheus-bj 查 10.7.1.31 根分区过去 7 天的剩余空间趋势，
用 predict_linear 算一下按这个速度多少天会满。
```

**背后用的工具**：`range_query`（`predict_linear(node_filesystem_avail_bytes{mountpoint="/"}[7d], 7*24*3600)`）。

**注意**：线性预测只适用于匀速增长；如果磁盘是突然暴涨（比如某个服务开始写大日志），预测会失真，先看曲线形状再信数字。

### 案例 6：容器 CPU 超限额排查

**场景**：按限额算，哪些容器 CPU 已经超过限额的 80%？

**直接复制给 pi**：

```
用 prometheus-bj 查 10.7.1.31 上所有容器的 CPU 占用相对各自限额的比例，
把超过 80% 的按占用率从高到低列出来。
```

**背后用的工具**：`query`（用量 / `container_spec_cpu_quota` / `container_spec_cpu_period` 算相对值）。

**注意**：没有设置 CPU limit 的容器算不出相对值，会直接漏掉——问 pi 的时候让它同时列出“没有 limit 的容器”，免得以为它们都没问题。

### 案例 7：指标和 PromQL 现查现用

**场景**：不知道某个指标是干嘛的、有没有这个指标、PromQL 某个函数怎么写。

**直接复制给 pi**：

```
node_filesystem_avail_bytes 这个指标是干嘛的，有哪些 label？
```

```
帮我找个能查容器 CPU 占用相对限额的表达式，并解释一下每个部分。
```

**背后用的工具**：`metric_metadata`、`label_names`、`label_values`、`docs_search`、`docs_read`。

**注意**：让 pi 查文档比让它凭记忆编 PromQL 靠谱；`docs_search` 读的是内嵌的官方文档快照。

### 红线：这些事不要让 pi 做

- **pi 只能查，不能改**。白名单里没有 `reload`/`quit`，它改不了 Prometheus 配置、重启不了服务、也删不了数据。规则文件还是你手动改 + `promtool check` + reload，别让 pi“顺手”去动服务器文件。
- **不要把查到的数据往外发**。MCP 端口只放内网，pi 查出来的指标、告警、主机信息不要贴到公开的地方。
- **别让 pi 猜指标名和规则名**。让它用 `metric_metadata` / `list_rules` 现查——比如 `NodeDiskUsageWarning` 到底在哪个栈、叫什么名字，以现查结果为准。
- **时间范围说清楚**。不说时间，pi 默认只查瞬时值；要曲线、要趋势就明说“过去 24 小时”“过去 7 天”。

### 小技巧

- **提问模板**：`用 <prometheus-207 / prometheus-bj> 查 <过去多久> 的 <指标/告警/规则>，<要什么结论>`。按这个格式问，pi 很少查错。
- **让 pi 落盘**：巡检结果、排查结论让 pi 写成文件发你，比只在对话里看一遍方便留档——“把结果写成一份巡检报告发我”。
- **先问有没有，再问是多少**：新指标先让 pi 确认存在（`metric_metadata`），再查值，能少走很多弯路。
