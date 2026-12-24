#!/bin/bash
# deploy-receiver.sh — 接收端（Prometheus Receiver + Grafana）交互式部署与源端热快照同步脚本
# 功能：
#   1. 自动探测并确认接收端本机 IP 与 Grafana 管理员密码，生成 .env；
#   2. 交互式输入源端 Prometheus IP（支持 1 台或多台），将同步关系写入 prometheus-receiver.yml
#      （仅采集源端 remote_write 队列健康指标，不重复抓取业务指标）并生成源端 remote_write 配置片段；
#   3. 可选通过 SSH 自动登录源端：写入源端 prometheus.yml 的 remote_write + 热重载 + 在线打 TSDB 热快照并拉回本机恢复；
#   4. 自动识别架构（x86_64 / aarch64）按需加载上级目录离线镜像包并启动接收端服务。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

detect_ip() {
    local ip=""
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)
    [ -z "$ip" ] && ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    [ -z "$ip" ] && ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}' || true)
    echo "$ip"
}

valid_ip() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

# 1. 确认接收端本机 IP
RECEIVER_IP="$(detect_ip)"
echo "检测到当前接收端（目标节点）IP: ${RECEIVER_IP:-未检测到}"
read -r -p "请确认接收端本机 IP 是否正确 [Y/n]: " confirm_rx
case "${confirm_rx:-Y}" in
    [Yy]* )
        if ! valid_ip "$RECEIVER_IP"; then
            echo "未检测到合法 IPv4，请重新运行并输入 n 手动指定。"
            exit 1
        fi
        ;;
    * )
        read -r -p "请手动输入接收端本机 IPv4 地址: " manual_rx
        valid_ip "$manual_rx" || { echo "IP 地址格式不合法，退出。"; exit 1; }
        RECEIVER_IP="$manual_rx"
        ;;
esac

# 2. 交互式输入源端 Prometheus IP（支持空格分隔多台源端）
read -r -p "请输入源端（发送端）Prometheus IP 地址（多台用空格分隔，例如 10.12.7.208）: " SOURCE_IPS_RAW
SOURCE_IPS=()
for sip in $SOURCE_IPS_RAW; do
    if valid_ip "$sip"; then
        SOURCE_IPS+=("$sip")
    else
        echo "警告：忽略非法 IP 格式 '$sip'"
    fi
done
if [ "${#SOURCE_IPS[@]}" -eq 0 ]; then
    echo "未输入有效的源端 IP，退出脚本。"
    exit 1
fi

# 3. 初始化 .env
[ -f .env ] || cp .env.example .env
sed -i "s|^RECEIVER_IP=.*|RECEIVER_IP=${RECEIVER_IP}|" .env
if grep -q '^SOURCE_PROMETHEUS_IPS=' .env; then
    sed -i "s|^SOURCE_PROMETHEUS_IPS=.*|SOURCE_PROMETHEUS_IPS=\"${SOURCE_IPS[*]}\"|" .env
else
    echo "SOURCE_PROMETHEUS_IPS=\"${SOURCE_IPS[*]}\"" >> .env
fi

if grep -q '^GF_ADMIN_PASSWORD=your_strong_password_here' .env; then
    read -r -p "请输入接收端 Grafana 管理员密码 [默认 acoinfo]: " gf_pwd
    gf_pwd="${gf_pwd:-acoinfo}"
    sed -i "s|^GF_ADMIN_PASSWORD=.*|GF_ADMIN_PASSWORD=${gf_pwd}|" .env
fi

# 4. 将源端同步关系写入目标节点 prometheus-receiver.yml，并生成源端可复用的 remote_write 片段
TARGETS_YAML=""
for sip in "${SOURCE_IPS[@]}"; do
    TARGETS_YAML="${TARGETS_YAML}          - \"${sip}:9091\"\n"
done

cat > "${SCRIPT_DIR}/prometheus-receiver.yml" <<EOF
global:
  scrape_interval: 30s
  evaluation_interval: 30s

storage:
  tsdb:
    # 允许 30 分钟内的乱序与重叠样本合并，确保热快照与 remote_write 队列无缝衔接
    out_of_order_time_window: 30m

# 接收端仅记录并监控与各源端 Prometheus 的 remote_write 同步链路状态（不重复抓取业务指标）
scrape_configs:
  - job_name: 'source-prometheus-sync-link'
    scrape_interval: 30s
    static_configs:
      - targets:
$(printf "%b" "$TARGETS_YAML" | sed '$ s/$//')
        labels:
          sync_receiver: "${RECEIVER_IP}:9091"
    # 仅保留连通性 up 与源端 remote_write 推送队列指标，丢弃其余指标避免与推送数据重复
    metric_relabel_configs:
      - source_labels: [__name__]
        regex: 'up|prometheus_remote_storage_samples_(total|failed_total|pending|retried_total)|prometheus_remote_storage_queue_highest_sent_timestamp_seconds'
        action: keep
EOF

cat > "${SCRIPT_DIR}/source-remote-write.yml" <<EOF
# 请确保以下 2 行已添加至各源端 (${SOURCE_IPS[*]}) 的 prometheus.yml 顶层配置中：
remote_write:
  - url: "http://${RECEIVER_IP}:9091/api/v1/write"
EOF

echo "已将源端 (${SOURCE_IPS[*]}) 同步关系写入 prometheus-receiver.yml，并生成 source-remote-write.yml。"

# 5. 创建数据目录并按架构加载离线镜像（若上级目录存在离线包）
mkdir -p /opt/prometheus-data/data/data
chown -R 65534:65534 /opt/prometheus-data/data

ARCH="$(uname -m)"
case "$ARCH" in
    aarch64|arm64|arm*) TAR_FILE="${SCRIPT_DIR}/../arm_prometheus.tar.gz" ;;
    x86_64|amd64)       TAR_FILE="${SCRIPT_DIR}/../amd_prometheus.tar.gz" ;;
    *) echo "不支持的架构: $ARCH"; exit 1 ;;
esac

if ! docker image inspect prom/prometheus:v3.5.0 >/dev/null 2>&1 || ! docker image inspect grafana/grafana:11.6.5 >/dev/null 2>&1; then
    if [ -f "$TAR_FILE" ]; then
        echo "检测到上级目录离线镜像包 ${TAR_FILE}，正在导入..."
        docker load -i "$TAR_FILE"
    else
        echo "本地未找到离线包，将在启动时在线拉取 prom/prometheus:v3.5.0 与 grafana/grafana:11.6.5..."
    fi
fi

# 6. 可选：通过 SSH 自动在源端写入 remote_write（T1）+ 在线打热快照拉回本机（T2）
for sip in "${SOURCE_IPS[@]}"; do
    echo ""
    read -r -p "是否通过 SSH 连接源端 ${sip} 自动写入 remote_write 并执行 TSDB 在线热快照迁移？[y/N]: " auto_ssh
    case "${auto_ssh:-N}" in
        [Yy]* )
            read -r -p "请输入源端 ${sip} 上 prometheus.yml 所在目录 [默认 /opt/prometheus]: " src_dir
            src_dir="${src_dir:-/opt/prometheus}"
            echo ">>> [T1] 正在源端 ${sip} 写入 remote_write -> http://${RECEIVER_IP}:9091/api/v1/write 并热重载..."
            ssh "root@${sip}" "RECEIVER_IP='${RECEIVER_IP}' SRC_DIR='${src_dir}' bash -s" <<'REMOTE_RW'
set -euo pipefail
python3 - "$SRC_DIR/prometheus.yml" "$RECEIVER_IP" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
rx = sys.argv[2]
url = f"http://{rx}:9091/api/v1/write"
s = p.read_text(encoding="utf-8")
if url not in s:
    if "remote_write:" in s:
        s = s.replace("remote_write:\n", f'remote_write:\n  - url: "{url}"\n', 1)
    else:
        anchor = "alerting:\n" if "alerting:\n" in s else "scrape_configs:\n"
        s = s.replace(anchor, f'remote_write:\n  - url: "{url}"\n\n' + anchor, 1)
    p.write_text(s, encoding="utf-8")
PY
if [ -d /opt/prometheus-data/conf ]; then
    cp "$SRC_DIR/prometheus.yml" /opt/prometheus-data/conf/prometheus.yml
fi
curl -sf -X POST http://127.0.0.1:9091/-/reload
echo "源端 remote_write 热重载成功！"
REMOTE_RW

            echo ">>> [T2] 正在源端 ${sip} 执行 TSDB 在线热快照..."
            SNAP_ARCHIVE="/tmp/tsdb_snap_${sip}.tar.gz"
            if ssh "root@${sip}" "SRC_DIR='${src_dir}' bash -s" <<'REMOTE_SNAP'
set -euo pipefail
# 若源端尚未开启 --web.enable-admin-api，提示或临时启用
RESP="$(curl -s -w '\n%{http_code}' -X POST http://127.0.0.1:9091/api/v1/admin/tsdb/snapshot)"
CODE="$(printf '%s' "$RESP" | tail -n1)"
BODY="$(printf '%s' "$RESP" | sed '$d')"
if [ "$CODE" != "200" ]; then
    echo "源端尚未开启 --web.enable-admin-api (HTTP $CODE)，正在临时启用以生成快照..."
    cp "$SRC_DIR/docker-compose.yml" "$SRC_DIR/docker-compose.yml.bak-snap"
    sed -i "/--web.enable-lifecycle/a\      - '--web.enable-admin-api'" "$SRC_DIR/docker-compose.yml"
    docker compose -f "$SRC_DIR/docker-compose.yml" up -d prometheus
    for _ in $(seq 1 20); do curl -sf http://127.0.0.1:9091/-/ready >/dev/null 2>&1 && break; sleep 1; done
    BODY="$(curl -sf -X POST http://127.0.0.1:9091/api/v1/admin/tsdb/snapshot)"
    mv -f "$SRC_DIR/docker-compose.yml.bak-snap" "$SRC_DIR/docker-compose.yml"
    docker compose -f "$SRC_DIR/docker-compose.yml" up -d prometheus
fi
SNAP_NAME="$(printf '%s' "$BODY" | python3 -c 'import sys,json; print(json.load(sys.stdin)["data"]["name"])')"
SNAP_DIR="/opt/prometheus-data/data/data/snapshots/$SNAP_NAME"
[ -d "$SNAP_DIR" ] || SNAP_DIR="/opt/prometheus-data/data/snapshots/$SNAP_NAME"
tar -czf /tmp/tsdb_remote_snap.tar.gz -C "$SNAP_DIR" .
rm -rf "$(dirname "$SNAP_DIR")"
echo "源端快照打包完成: $SNAP_NAME"
REMOTE_SNAP
            then
                scp "root@${sip}:/tmp/tsdb_remote_snap.tar.gz" "$SNAP_ARCHIVE"
                ssh "root@${sip}" "rm -f /tmp/tsdb_remote_snap.tar.gz"
                tar -xzf "$SNAP_ARCHIVE" -C /opt/prometheus-data/data/data/
                rm -f "$SNAP_ARCHIVE"
                chown -R 65534:65534 /opt/prometheus-data/data
                echo "源端 ${sip} 历史快照数据块已成功恢复至本机 /opt/prometheus-data/data/data/！"
            fi
            ;;
        * )
            echo "已跳过自动 SSH 操作。请稍后在源端 ${sip} 手动添加 source-remote-write.yml 中的配置并热重载。"
            ;;
    esac
done

# 7. 启动接收端服务（T3）
echo ""
echo ">>> [T3] 正在启动接收端 Prometheus 与 Grafana..."
if docker compose version >/dev/null 2>&1; then
    docker compose -f "${SCRIPT_DIR}/docker-compose.yml" up -d
else
    docker-compose -f "${SCRIPT_DIR}/docker-compose.yml" up -d
fi

echo ""
echo "=========================================="
echo "接收端部署完成！"
echo " - Prometheus 接收地址: http://${RECEIVER_IP}:9091/api/v1/write"
echo " - Grafana 面板地址:    http://${RECEIVER_IP}:3300"
echo " - 已绑定源端同步关系:  ${SOURCE_IPS[*]} (见 prometheus-receiver.yml)"
echo "=========================================="
