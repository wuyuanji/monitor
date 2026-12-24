# 监控栈部署说明 (Prometheus + Grafana + Loki + Alloy + 飞书卡片告警)

> 单机 Docker Compose 通用监控与日志部署模板

---

## 一、目录结构

```text
prometheus/
├── .env.example                 # 环境变量模板（密码、飞书 Webhook、公开访问 URL）
├── .gitattributes               # 强制 Linux 脚本与配置文件使用 LF 换行符
├── deployprometheus.sh          # 一键部署脚本（自动识别在线/离线部署 + 替换 AUTHIP + 建桶 + 启动）
├── add-monitor-targets.sh       # 交互式管理被监控节点脚本（增/删/查，同步维护 Node、Containers、MinIO 与告警规则）
├── init-loki-bucket.sh          # 独立幂等脚本：在 MinIO 中初始化 loki 存储桶（供一键脚本或手动分步调用）
├── docker-compose.yml           # 编排文件（12 个服务：监控栈 + 日志栈 + 飞书告警 + MCP）
├── prometheus.yml               # Prometheus 抓取配置（含主机磁盘挂载点过滤与黑盒模板）
├── alert-rules.yml              # Prometheus 告警规则（含主机、容器、MySQL、Redis、ES、MinIO、Nginx、Blackbox）
├── alertmanager.yml             # Alertmanager 路由与多级告警抑制规则
├── blackbox.yml                 # Blackbox Exporter HTTP/TCP/ICMP 探活模块配置
├── process-exporter.yml         # 进程监控配置模板
├── feishu-webhook/              # Alertmanager -> 飞书交互式卡片中转服务（自定义构建镜像）
│   ├── Dockerfile
│   ├── app.py
│   └── requirements.txt
├── acohub-log/                  # 日志与可视化配置
│   └── config/
│       ├── grafana/provisioning/
│       │   ├── datasources/     # 自动配置数据源（Prometheus + Loki，走 Docker 服务名直连）
│       │   └── dashboards/      # 自动加载看板 JSON（默认主页：Docker monitoring）
│       ├── loki/
│       │   ├── local-config.yaml
│       │   └── rules/fake/redis-aof.yml
│       └── alloy/config.alloy   # Docker 容器日志采集 -> Loki
├── iptraffic/                   # 进阶 1：主机对端 IP 双向流量统计脚本与说明
└── remote-receiver/             # 进阶 2：跨环境零中断热迁移与 remote_write 轻量接收端编排
```

---

## 二、部署方式（支持 GitHub 在线部署 & 内网离线包部署）

> **重要说明**：
> - 由于 GitHub 单文件大小限制，仓库中**不包含**离线镜像包（`amd_prometheus.tar.gz` / `arm_prometheus.tar.gz`）。
> - 编排中的 11 个公共组件镜像（Prometheus、Grafana、Loki 等）可直接从官方镜像仓库 `docker pull` 拉取；但 **`wyj/feishu-webhook` 是本地自定义镜像，公共仓库中不存在**，从 GitHub 拉取代码部署时必须在 `feishu-webhook` 目录下执行 `docker build` 本地构建。

### 方式 A：从 GitHub 拉取代码在线部署（无离线镜像包）

#### 1. 使用一键脚本（推荐，自动构建 `feishu-webhook`）

```bash
git clone <仓库地址>
cd monitor/prometheus

# 准备环境变量（设置 Grafana 密码、MinIO 密码、飞书机器人 Webhook 地址）
cp .env.example .env
vim .env

# 一键部署：脚本检测到没有 *.tar.gz 离线包时，会自动执行
#   docker build -t wyj/feishu-webhook ./feishu-webhook
# 并在线拉取其余公共镜像、替换 AUTHIP、创建目录权限及初始化 MinIO loki 存储桶
bash deployprometheus.sh
```

#### 2. 手动分步部署（不跑脚本时参考）

如果不想使用脚本、希望手动逐步执行，请务必先构建 `feishu-webhook` 镜像：

```bash
cd monitor/prometheus
cp .env.example .env
# 1) 将配置中的 AUTHIP 替换为服务器本机内网 IP，并填好 .env 中的密码和飞书地址
HOSTIP=<你的服务器IP>
sed -i "s/AUTHIP/${HOSTIP}/g" docker-compose.yml prometheus.yml alert-rules.yml .env

# 2) 创建持久化目录并拷贝配置
mkdir -p /opt/prometheus-data/{data,conf,alertmanager} /data/minio/{data1,data2,data3}
chown -R 65534:65534 /opt/prometheus-data/data /opt/prometheus-data/alertmanager
cp prometheus.yml alert-rules.yml alertmanager.yml blackbox.yml /opt/prometheus-data/conf/

# 3) 先本地构建自定义飞书告警镜像
docker build -t wyj/feishu-webhook ./feishu-webhook

# 4) 先启动 MinIO 与 feishu-webhook，创建 Loki 所需的 loki 存储桶（防首次启动报 NoSuchBucket）
docker compose up -d minio feishu-webhook
bash init-loki-bucket.sh

# 5) 拉取其余公共镜像并启动全部剩余服务
docker compose up -d
```

---

### 方式 B：内网离线部署（本地带有镜像包）

如果目标机器无法访问外网，只需根据服务器 CPU 架构将离线镜像包放到 `prometheus/` 根目录下：
- `x86_64` / `amd64` 架构放置：`amd_prometheus.tar.gz`
- `aarch64` / `arm64` 架构放置：`arm_prometheus.tar.gz`

然后执行：

```bash
cd prometheus
cp .env.example .env
vim .env   # 填入密码与飞书 Webhook 地址

# 脚本会自动根据 uname -m 识别架构并执行 docker load -i 导入对应镜像包，无需联网拉取
bash deployprometheus.sh
```

---

## 三、接入新的被监控节点（推荐交互式自动扫描 / 也可手动配置）

### 方式 A：使用交互式节点管理脚本（推荐，支持增加 / 更新 / 去除 / 查看）

在源端监控服务器上直接运行：

```bash
bash add-monitor-targets.sh
# 也支持快捷参数：
#   bash add-monitor-targets.sh list     # 查看当前已接入节点
#   bash add-monitor-targets.sh add      # 增加/更新节点
#   bash add-monitor-targets.sh remove   # 去除/下线节点
```

- **同步维护 Node 与容器监控**：增加或去除节点时，同步更新 `prometheus.yml` 中的 `Node(:9100)`、`Containers(:8080)`、`minio-job(:9000)` 以及 `alert-rules.yml` 中的 `expected_container_info` 常驻守护规则；
- **支持逗号分隔多台 IP**：例如输入 `10.12.1.170,10.12.5.208`；
- **智能免密判断**：若目标机已配置 SSH 免密，**不提示输入任何账号密码**，直接静默扫描并打印容器列表；若未免密，自动建立复用连接，每台机器仅需输入 1 次密码；
- **防遗漏深度扫描**：同时结合 `docker ps -a` 与 `docker inspect` 反查所有容器关联的 `docker-compose.yml` 编排文件，将**编排中定义了但尚未启动/未创建的容器**一并列出；
- **交互确认与自由增删**：逐台展示所有容器的状态与来源，支持回车全选、`-序号/-容器名` 剔除、`+容器名` 追加、`=列表` 重置或按 `e` 打开编辑器修改；去除节点时支持按序号/IP 批量移除并可选清理 TSDB 历史序列。

### 方式 B：手动修改配置文件（以 `10.12.7.250` 为例）

1. **在被监控节点 (`10.12.7.250`) 部署采集器**：
   - 启动 `node-exporter`（端口 `9100`）与 `cadvisor`（端口 `8080`）。
   - **容器日志采集与多主机区分**：
     - **架构一（多节点推送到同一个中心 Loki）**：在被监控节点启动 `alloy`，将其 `config.alloy` 中的 `labels` 设为 `{"group" = "acohub", "instance" = "10.12.7.250"}`，`url` 指向 `http://<监控机IP>:3100/loki/api/v1/push`；之后在 Grafana 中通过 `{instance="10.12.7.250", app="容器名"}` 即可按主机 IP 精确查询。
     - **架构二（不同主机各自独立运行 Loki，由一个 Grafana 统一查）**：在 Grafana 的 `acohub-log/config/grafana/provisioning/datasources/loki-datasource.yaml`（或 Web 界面 `Connections -> Data sources`）中登记多个 Loki 数据源（如 `Loki-10.12.7.208`、`Loki-10.12.7.250`）；在 Explore 左上角切换数据源，或在看板中新建 `Type = Datasource (Plugin = Loki)` 的下拉变量即可按不同 IP 动态切换不同机器上的 Loki。
2. **在监控机 `prometheus.yml` 中添加抓取目标**：
   - 在 `job_name: Node` 的 `targets` 下追加 `- 10.12.7.250:9100`
   - 在 `job_name: Containers` 的 `targets` 下追加 `- 10.12.7.250:8080`
3. **（可选）为关键业务容器开启停止告警**：
   - `node-exporter` 和 `cadvisor` 已对所有接入主机自动守护；如需守护该节点上的业务容器，在 `alert-rules.yml` 的 `containers-down` 组追加一条记录即可：
     ```yaml
     - record: expected_container_info
       expr: vector(1)
       labels: { instance: "10.12.7.250", container: "你的业务容器名" }
     ```
4. **同步配置并热重载 Prometheus**：
   ```bash
   cp prometheus.yml alert-rules.yml /opt/prometheus-data/conf/
   curl -X POST http://localhost:9091/-/reload
   ```

---

## 四、服务端口说明

| 服务 | 宿主机绑定范围 | 端口 | 说明 |
|------|----------------|------|------|
| Grafana | `0.0.0.0` | `3300` | 可视化面板（账号密码见 `.env`） |
| Prometheus | `0.0.0.0` | `9091` | 时序数据库与规则引擎 |
| Alertmanager | `0.0.0.0` | `9093` | 告警分组、抑制与静默管理 |
| Loki | `0.0.0.0` | `3100` | 日志存储与远程节点 Alloy 日志接收 |
| MinIO | `0.0.0.0` | `9000` / `9001` | S3 API / Web 控制台（账号密码见 `.env`） |
| Prometheus MCP | `0.0.0.0` | `8280` | MCP HTTP 接口 (`/mcp`) |
| Node Exporter | `0.0.0.0` | `9100` | 本机指标采集 |
| cAdvisor | `0.0.0.0` | `8080` | 本机容器指标采集 |
| Alloy | `0.0.0.0` | `12345` | Alloy 调试面板 |
| Feishu Webhook | `127.0.0.1` | `8081` | 仅限本机与 Docker 内网调用 |
| Blackbox Exporter | `127.0.0.1` | `9115` | 仅限本机与 Docker 内网调用 |
| SSL Exporter | `127.0.0.1` | `9219` | 仅限本机与 Docker 内网调用 |

---

## 五、进阶方案

| 进阶模块 | 目录与文档 | 适用场景 |
|----------|------------|----------|
| **1. 跨环境零中断热迁移 & `remote_write` 实时汇聚** | [remote-receiver/README.md](remote-receiver/README.md) | 读写分离防大查询拖垮告警机、跨 `x86`/`ARM` 零停机平滑换机、多机房边缘采集+中心汇聚、冷热分层长期归档（含轻量接收端 `docker-compose.yml`，内存仅占 ~230MB） |
| **2. 主机对端 IP 间双向流量监控** | [iptraffic/IP间流量监控.md](iptraffic/IP%E9%97%B4%E6%B5%81%E9%87%8F%E7%9B%91%E6%8E%A7.md) | 无需额外部署抓包服务，利用内核 `iptables mangle` 纯计数规则 + `node-exporter` textfile 自动发现并统计本机与所有外部对端 IP 的实时速率与累计流量 |
| **3. 多主机 / 跨地域 Loki 日志采集与查询架构** | [acohub-log/README.md](acohub-log/README.md) | 对比“中心化 Loki（省节点存储）”与“分布式多 Loki 数据源（省跨地域带宽）”两种架构，含完整配置与 Grafana 按 IP 切换查询步骤 |

---

## 附录：制作离线镜像包（更新代码或镜像后打包用）

在联网机器上构建完最新的 `wyj/feishu-webhook` 并拉齐全部 12 个镜像后，可按架构导出离线包：

```bash
# 1. 先确保本地构建了最新版飞书卡片服务
docker build -t wyj/feishu-webhook ./feishu-webhook

# 2. 导出编排所需的全部 12 个镜像（AMD64 机器保存为 amd_prometheus.tar.gz，ARM64 保存为 arm_prometheus.tar.gz）
docker save \
  prom/prometheus:v3.5.0 \
  prom/alertmanager:v0.28.0 \
  minio/minio:latest \
  grafana/loki:3.3.2 \
  grafana/grafana:11.6.5 \
  grafana/alloy:v1.9.0 \
  prom/node-exporter:v1.9.1 \
  ghcr.io/google/cadvisor:0.55.1 \
  wyj/feishu-webhook \
  prom/blackbox-exporter:v0.27.0 \
  ribbybibby/ssl-exporter:2.4.3 \
  docker.io/prom/prometheus-mcp:v0.19.0-rc.0 \
  | gzip > amd_prometheus.tar.gz
```
