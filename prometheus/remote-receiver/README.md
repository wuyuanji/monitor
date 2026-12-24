# 进阶方案：Prometheus 跨环境零中断热迁移与 `remote_write` 实时汇聚

本目录提供一套开箱即用的**轻量级接收端编排（`Prometheus Receiver` + `Grafana`）**，总内存占用仅约 **230 MB**，支持跨 CPU 架构（如 `x86_64` ↔ `ARM64`）在线迁移历史监控曲线并实时同步增量数据。

---

## 一、 这种架构在什么场景下使用？

1. **读写分离与防大查询打挂告警机（高可用保护）**
   - 生产环境中，如果在主监控机上频繁查询“过去 30 天所有容器/主机”的大跨度面板或跑 AI/MCP 聚合查询，容易瞬间拉高 Prometheus 内存甚至触发 OOM，导致核心采集和飞书告警中断。
   - 拆分后：**源端 Prometheus** 专职内网采集与告警计算（不对外开放重查询）；**接收端（本方案）** 专职承载 Grafana 看板浏览、大范围报表查询与长期异地热备，两边互不干扰。
2. **监控服务器平滑换机 / 跨架构迁移（零停机搬家）**
   - 老监控机磁盘告急、硬件淘汰，或从 `x86_64` 迁移至国产化 `ARM64` 服务器时，先通过“热快照 + `remote_write`”让新机器完整拥有历史数据并保持实时同步；待业务切流验证无误后，再将抓取配置切到新机器、下线旧机器，全程**零监控盲区**。
3. **多机房 / 隔离网段“边缘采集 + 中心汇聚”**
   - 多个独立机房或不同网段各自部署一台采集端就近抓取（断网期间本地 WAL 自动缓存数小时，网络恢复自动补发），同时全部通过 `remote_write` 汇聚到总部的一台中心接收端，实现**一个 Grafana 查看所有机房**。
4. **冷热分层（边缘短留存 + 中心长归档）**
   - 边缘采集机磁盘小，只保留 7 天高频数据；中心接收端挂载大容量磁盘保留 90 天～1 年，用于长期容量趋势回溯。

---

## 二、 如何实现真正的“0 秒中断、0 丢点”？（核心原理）

很多人担心：**“先复制文件再重启，复制期间和重启那几秒的数据不就断了吗？”**

要做到**发送端 0 秒重启、时间轴 100% 连续无断点**，关键在于利用好 Prometheus 的 **3 个原生机制**并按正确顺序操作：

```text
时间轴：  ───────── T1 (热重载开启 remote_write) ───────── T2 (在线打硬链接热快照) ───────── T3 (接收端上线) ───────▶
快照覆盖范围：      [==================== 历史全量数据块 (<= T2) ====================]
WAL 双写队列范围：                   [================== WAL 本地持久缓存并在 T3 自动冲刷 (>= T1) ==================▶
接收端合并结果：    [============================= [T1, T2] 自动幂等去重 + 乱序窗口无缝拼接 =========================▶
```

1. **发送端为什么能 0 秒不重启？**
   - **配置热重载（`POST /-/reload`）**：在 `prometheus.yml` 中新增 `remote_write` 后，调用 `/-/reload` 是进程内热更新，采集协程不断、内存不断，**0 毫秒停机**。
   - **在线硬链接快照（`POST /api/v1/admin/tsdb/snapshot`）**：只要源端提前开启了 `--web.enable-admin-api`（建议仅对本机 `127.0.0.1` 调用，不要暴露到公网），打快照是通过文件系统硬链接 + 内存 Head 刷块在线完成的，**不需要 `stop` 或 `restart` 容器**。
2. **拷贝快照这几分钟的新数据为什么不会丢？**
   - **操作顺序是“先开 `remote_write`（$T_1$），后打快照（$T_2$）”**！
   - 在 $T_1$ 开启 `remote_write` 时，即使接收端还没启动、端口不通，发送端也会从 $T_1$ 起把所有新采集的样本写入本地 **WAL 发送缓冲队列**并在后台自动重试。
   - 随后在 $T_2$ 打出的快照已经包含了截止 $T_2$ 的所有历史数据。
   - 当接收端在 $T_3$ 带着快照数据启动后，发送端会把 $\ge T_1$ 缓存的数据全部冲刷过来；其中 $[T_1, T_2]$ 重叠的几十秒数据，接收端依靠 `out_of_order_time_window: 30m`（见 `prometheus-receiver.yml`）自动做**相同时间戳幂等去重与乱序插入**，最终曲线连 1 个采样点都不会缺。

---

## 三、 实操步骤（提供“交互式一键脚本”与“手动分步”两种方式）

### 方式 A：在接收端运行交互式部署脚本（推荐，自动建立同步关系）

将仓库拉取或拷贝到**目标接收端服务器**后，直接运行 `deploy-receiver.sh`：

```bash
cd monitor/prometheus/remote-receiver
bash deploy-receiver.sh
```

脚本会交互式完成以下工作：
1. 自动探测并让你确认**接收端本机 IP** 与 **Grafana 登录密码**，写入 `.env`；
2. 提示你输入**源端 Prometheus IP**（支持填单台或多台），并**自动写出到两份 YAML 文件以保持长期同步关系**：
   - 写入本机 `prometheus-receiver.yml` 的 `source-prometheus-sync-link` 任务（仅抓取源端的 `up` 与 `prometheus_remote_storage_*` 同步队列健康指标，不重复抓取业务指标，随时可在接收端查看同步链路是否存活）；
   - 生成 `source-remote-write.yml`（供源端使用的 `remote_write` 标准配置片段）；
3. 询问是否通过 SSH 自动登录源端完成 **`[T1] 写入源端 prometheus.yml 的 remote_write 并热重载` $\rightarrow$ `[T2] 调用快照 API 在线打热快照并拉回本机解压` $\rightarrow$ `[T3] 启动接收端 Prometheus + Grafana`** 全套零中断流程。

---

### 方式 B：手动分步执行（含热快照底层执行细节与两侧新增 YAML）

如果不走 SSH 自动脚本，按以下 4 步手动执行即可：

#### 第一步：查看两侧需要增加/使用的 YAML 配置

1. **源端（采集端）`prometheus.yml` 顶层新增 2 行**（与 `global:`、`scrape_configs:` 平级，用于保持后续实时推送关系）：
   ```yaml
   remote_write:
     - url: "http://<接收端IP>:9091/api/v1/write"
   ```
2. **目标节点（接收端）使用的 `prometheus-receiver.yml`**：
   ```yaml
   global:
     scrape_interval: 30s
     evaluation_interval: 30s

   storage:
     tsdb:
       # 允许 30 分钟乱序/重叠样本合并，确保热快照与 remote_write 缓冲无缝拼接
       out_of_order_time_window: 30m

   scrape_configs:
     # 记录源端 IP 同步关系，仅采集源端 remote_write 发送队列健康指标
     - job_name: 'source-prometheus-sync-link'
       static_configs:
         - targets: ["<源端IP>:9091"]
       metric_relabel_configs:
         - source_labels: [__name__]
           regex: 'up|prometheus_remote_storage_samples_(total|failed_total|pending|retried_total)'
           action: keep
   ```
   *(接收端 `docker-compose.yml` 中的 Prometheus 同时开启了 `--web.enable-remote-write-receiver` 参数以允许接收推送。)*

#### 第二步：在源端热重载开启 `remote_write`（$T_1$ 时刻，0 中断）

```bash
cp prometheus.yml /opt/prometheus-data/conf/prometheus.yml
curl -X POST http://127.0.0.1:9091/-/reload
```

#### 第三步：在源端在线执行 TSDB 热快照并传给接收端（$T_2$ 时刻）

**热快照具体是如何执行的：**
- **前置条件**：源端 Prometheus 容器启动参数需包含 `--web.enable-admin-api`（管理接口开关）。
- **执行原理**：向源端发送 `POST /api/v1/admin/tsdb/snapshot` 请求，Prometheus 会将磁盘上已归档的所有 `01XXXX...` 历史数据块通过**文件系统硬链接（Hard Link，瞬间完成且不占双倍磁盘）**映射到 `snapshots/<快照名>/` 目录，同时将内存中尚未满 2 小时的最新 `Head` 内存数据刷写为一个新的数据块一并放入快照目录。
- **执行命令**：
  ```bash
  # 1. 调用 Admin API 生成热快照，提取返回的快照目录名（如 20261224T035125Z-3df2caf7269e72c9）
  SNAP=$(curl -s -X POST http://127.0.0.1:9091/api/v1/admin/tsdb/snapshot | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["name"])')
  echo "生成快照目录: $SNAP"

  # 2. 将快照目录下的全部 01* 数据块打包传至接收端（宿主机挂载在 /opt/prometheus-data/data，容器内默认子目录为 data/）
  tar -czf /tmp/tsdb_snap.tar.gz -C "/opt/prometheus-data/data/data/snapshots/${SNAP}" .
  scp /tmp/tsdb_snap.tar.gz root@<接收端IP>:/tmp/

  # 3. 传完立即清理源端快照硬链接目录与临时压缩包
  rm -rf "/opt/prometheus-data/data/data/snapshots/${SNAP}" /tmp/tsdb_snap.tar.gz
  ```

#### 第四步：在接收端解压快照并启动服务（$T_3$ 时刻，自动追平）

```bash
mkdir -p /opt/prometheus-data/data/data
tar -xzf /tmp/tsdb_snap.tar.gz -C /opt/prometheus-data/data/data/
chown -R 65534:65534 /opt/prometheus-data/data
rm -f /tmp/tsdb_snap.tar.gz

cd monitor/prometheus/remote-receiver
cp .env.example .env   # 填好 GF_ADMIN_PASSWORD 与 RECEIVER_IP
docker compose up -d
```

---

## 四、 验证方法

1. **在源端检查实时推送是否 0 失败**：
   ```bash
   curl -s http://127.0.0.1:9091/metrics | grep -E '^prometheus_remote_storage_samples_(total|failed_total|pending)\{'
   ```
   - `samples_total` 持续增长、`samples_failed_total` 为 `0`、`samples_pending` 回落到极小值，说明 WAL 缓冲已全部追平并进入实时流式同步。
2. **在接收端打开 Grafana**：
   - 访问 `http://<接收端IP>:3300`，打开 `AcoHub` 文件夹下的任一看板，将时间范围拉到迁移前至今，确认历史曲线与最新实时曲线连续无缺口。
