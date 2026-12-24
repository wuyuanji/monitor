# 多主机 / 跨地域 Loki 日志采集与查询架构方案

本文档对比两种支持“在**一个 Grafana** 中按不同主机 IP 查询日志”的架构方案，说明各自适用背景、优缺点以及完整落地步骤。

---

## 一、 两种架构对比与选型建议

| 对比维度 | 架构一：中心化 Loki（多节点 Alloy 统一推送） | 架构二：分布式独立 Loki（一个 Grafana 配多数据源） |
|----------|----------------------------------------------|------------------------------------------------------|
| **拓扑结构** | 每台被监控节点仅跑轻量 `Alloy` → 统一推送到中心 `Loki`（按 `instance="<节点IP>"` 标签区分） | 每个地区 / 独立环境各跑一套 `Loki + MinIO + Alloy` → 中心 `Grafana` 添加多个 Loki 数据源按 IP 切换 |
| **被监控节点存储占用** | **极低**（不存日志索引与 S3 对象，只占几十 MB 内存与少量 WAL 缓冲） | **较高**（每个 Loki 站点都要维护 MinIO / 磁盘空间与保留策略） |
| **跨地域网络带宽** | **开销大**（所有容器的全量原始日志都要跨公网/专线实时上传到中心 Loki） | **极省带宽**（日志就近本地落盘，只有运维在 Grafana 打开查询时才拉取那一小段检索结果） |
| **中心端存储与写入压力** | 随节点数线性增长，需关注 Loki `ingestion_rate_mb` 与 MinIO 容量 | 分散在各站点，单点压力小 |
| **单点故障影响** | 中心 Loki 宕机或网络中断期间，依赖各节点 Alloy 本地缓冲 | 各站点相互隔离，一个机房断网不影响其他站点查本地日志 |
| **运维复杂度** | **低**（只需维护 1 套 Loki + 1 个 MinIO + 1 份保留策略） | **中**（每个站点都要维护一套 Loki 存储与清理，Grafana 需配置多数据源） |
| **典型适用背景** | **同机房 / 同内网、节点规模适中（几台～几十台）、被监控节点磁盘紧张**（例如当前 `10.12.7.250` 根分区已用 85%，不适合再堆日志存储） | **跨地域 / 多机房 / 跨公网专线、日志量极大、或不同环境已有各自独立的 Loki**（避免全量日志跨城传输浪费带宽） |

> **选型结论**：
> - **同内网优先选【架构一】**：管理最简单、省被监控节点磁盘、一个 LogQL 就能跨机器联合查日志（例如 `{app="acocloud-server"} |= "ERROR"` 一眼看遍所有机器）。
> - **跨地域 / 跨公网 / 大日志量优先选【架构二】**：日志“写本地、查按需”，彻底解决跨地域带宽浪费；或者采用 **“机房内架构一 + 机房间架构二”的混合模式**（每个地域部署 1 个区域中心 Loki，总部的 Grafana 挂多个区域 Loki 数据源）。

---

## 二、 架构一实施方案：中心化 Loki + 按 `instance` IP 标签区分

### 1. 架构示意图

```text
节点 A (10.12.7.208): Alloy (instance="10.12.7.208") ──┐
                                                       ├──▶ 中心 Loki (10.12.7.208:3100) + MinIO ──▶ Grafana
节点 B (10.12.7.250): Alloy (instance="10.12.7.250") ──┘
```

### 2. 被监控节点部署 Alloy（以 `10.12.7.250` 推向 `10.12.7.208:3100` 为例）

在被监控节点创建 `/opt/alloy/config.alloy`：

```hcl
discovery.docker "linux" {
    host             = "unix:///var/run/docker.sock"
    refresh_interval = "1m"
}

discovery.relabel "logs_integrations_docker" {
    targets = []

    rule {
        source_labels = ["__meta_docker_container_name"]
        regex         = "/(.*)"
        target_label  = "app"
    }
}

loki.source.docker "default" {
    host          = "unix:///var/run/docker.sock"
    targets       = discovery.docker.linux.targets
    // 关键：为每台主机打上唯一的 instance 标签（替换为本机实际 IP）
    labels        = {"group" = "acohub", "instance" = "10.12.7.250"}
    relabel_rules = discovery.relabel.logs_integrations_docker.rules
    forward_to    = [loki.write.central_loki.receiver]
}

loki.write "central_loki" {
    endpoint {
        url        = "http://10.12.7.208:3100/loki/api/v1/push"
        batch_size = "128KiB"
        batch_wait = "3s"
    }
}
```

在被监控节点创建 `/opt/alloy/docker-compose.yml` 并启动：

```yaml
services:
  alloy:
    image: grafana/alloy:v1.9.0
    container_name: alloy
    restart: always
    user: root
    mem_limit: 256m
    ports:
      - "12345:12345"
    environment:
      - TZ=Asia/Shanghai
    volumes:
      - alloy-volume:/var/lib/alloy/data
      - ./config.alloy:/etc/alloy/config.alloy:ro
      - /var/run/docker.sock:/var/run/docker.sock:ro
      - /var/lib/docker/containers:/var/lib/docker/containers:ro
    command: run --server.http.listen-addr=0.0.0.0:12345 --storage.path=/var/lib/alloy/data /etc/alloy/config.alloy
    logging:
      driver: "json-file"
      options:
        max-size: "50m"
        max-file: "3"

volumes:
  alloy-volume:
    name: alloy-volume
```

```bash
cd /opt/alloy && docker compose up -d
```

### 3. 中心端与 Grafana 验证 / 查询

1. **检查 Loki 是否已收到各 IP 标签**：
   ```bash
   curl -s http://10.12.7.208:3100/loki/api/v1/label/instance/values
   # 返回示例：{"status":"success","data":["10.12.7.208","10.12.7.250"]}
   ```
2. **在 Grafana `Explore` 中按 IP 查询**：
   - 查 `10.12.7.250` 全部容器日志：`{instance="10.12.7.250"}`
   - 查指定主机指定容器日志：`{instance="10.12.7.250", app="acohub-system"}`
   - 跨主机同时查所有节点的 Redis 报错：`{app=~".*redis.*"} |= "error"`

> **提示**：如日志量较大触发中心 Loki 限流（`429 Too Many Requests`），在中心 Loki 的 `local-config.yaml` 中适当调大 `limits_config.ingestion_rate_mb` 与 `ingestion_burst_size_mb` 并重启 `loki` 即可。

---

## 三、 架构二实施方案：分布式独立 Loki + 单一 Grafana 多数据源切换

### 1. 架构示意图

```text
北京机房: Alloy ──▶ 北京 Loki (10.7.1.146:3100)  ─┐
                                                  ├──▶ 统一 Grafana（按数据源下拉切换 IP）
上海机房: Alloy ──▶ 上海 Loki (10.12.7.208:3100) ─┘
```

### 2. 配置方式 A：通过 Provisioning YAML 自动注入多台 Loki（推荐）

编辑 `acohub-log/config/grafana/provisioning/datasources/loki-datasource.yaml`，按 IP 添加多个独立 Loki 数据源（**注意每个 `name` 和 `uid` 必须唯一**）：

```yaml
apiVersion: 1

datasources:
  - name: Loki-10.12.7.208
    type: loki
    uid: P8E80F9AEF21F6940     # 保留默认主 Loki 的 UID，兼容现有看板
    access: proxy
    orgId: 1
    url: http://loki:3100
    basicAuth: false
    isDefault: true
    version: 1
    editable: true

  - name: Loki-10.12.7.250
    type: loki
    uid: loki-10-12-7-250
    access: proxy
    orgId: 1
    url: http://10.12.7.250:3100
    basicAuth: false
    isDefault: false
    version: 1
    editable: true

  - name: Loki-10.7.1.146
    type: loki
    uid: loki-10-7-1-146
    access: proxy
    orgId: 1
    url: http://10.7.1.146:3100
    basicAuth: false
    isDefault: false
    version: 1
    editable: true
```

保存后重启 Grafana（或等待自动加载）：`docker compose restart grafana`。

### 3. 配置方式 B：在 Grafana 网页 UI 中直接添加

进入 `Connections -> Data sources -> Add data source -> Loki`：
- Name 填 `Loki-<站点IP>`（如 `Loki-10.12.7.250`）
- URL 填 `http://<站点IP>:3100`
- 点击 `Save & test` 即可。

### 4. 在 Grafana 中按 IP 切换查询

1. **Explore 页面**：点击左上角数据源下拉框，选择 `Loki-10.12.7.208`、`Loki-10.12.7.250` 或 `Loki-10.7.1.146`，即可按需直连对应地域的 Loki 检索日志。
2. **统一日志看板**：在看板设置（`Dashboard settings -> Variables -> Add variable`）中新建变量：
   - **Name**: `loki_ds`
   - **Type**: `Data source`
   - **Instance name filter**: `Loki-.*`（或直接留空，Type 选 `Loki`）
   - 将面板的 Data source 改为 `${loki_ds}`，看板顶部即会出现按 IP 区分的 Loki 下拉框，秒切不同地域/主机的日志。
