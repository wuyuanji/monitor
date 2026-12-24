#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

YAML_FILE="docker-compose.yml"
PROMETHEUS_FILE="prometheus.yml"
ALERT_RULES_FILE="alert-rules.yml"

# 自动探测主机主网卡 IPv4 地址
detect_ip() {
    local ip=""
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' || true)
    if [ -z "$ip" ]; then
        ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    fi
    if [ -z "$ip" ]; then
        ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}' || true)
    fi
    echo "$ip"
}

HOSTIP="$(detect_ip)"
echo "检测到的 IP 地址是: ${HOSTIP:-未检测到}"
read -r -p "请确认这个 IP 是否正确 [Y/N]: " confirm

case "$confirm" in
    [Yy]* )
        if [ -z "$HOSTIP" ]; then
            echo "未检测到有效 IP，请重新运行并选择 N 手动输入。"
            exit 1
        fi
        echo "确认成功，将继续使用 IP: $HOSTIP"
        ;;
    [Nn]* )
        read -r -p "请手动输入需要使用的 IP 地址: " manual_ip
        if [[ "$manual_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            HOSTIP="$manual_ip"
            echo "确认成功，将继续使用手动输入的 IP: $HOSTIP"
        else
            echo "输入的不是合法的 IPv4 地址，退出脚本。"
            exit 1
        fi
        ;;
    * )
        echo "无效输入，请输入 Y 或 N。"
        exit 1
        ;;
esac

# 初始化 .env 配置文件
if [ ! -f .env ]; then
    echo "未检测到 .env，正在从 .env.example 初始化..."
    cp .env.example .env
fi

# 检查 Grafana 初始密码是否仍为示例占位符
if grep -q '^GF_ADMIN_PASSWORD=your_strong_password_here' .env; then
    read -r -p "检测到 .env 中 GF_ADMIN_PASSWORD 尚未设置，请输入 Grafana 管理员密码 [默认 acoinfo]: " gf_pwd
    gf_pwd="${gf_pwd:-acoinfo}"
    sed -i "s|^GF_ADMIN_PASSWORD=.*|GF_ADMIN_PASSWORD=${gf_pwd}|" .env
fi

if grep -q '^MINIO_ROOT_PASSWORD=your_minio_strong_password' .env; then
    read -r -p "检测到 .env 中 MINIO_ROOT_PASSWORD 尚未设置，请输入 MinIO 密码（至少8位）[默认 minioadmin]: " minio_pwd
    minio_pwd="${minio_pwd:-minioadmin}"
    sed -i "s|^MINIO_ROOT_PASSWORD=.*|MINIO_ROOT_PASSWORD=${minio_pwd}|" .env
fi

# 替换 AUTHIP 占位符
sed -i "s/AUTHIP/${HOSTIP}/g" "$YAML_FILE" "$PROMETHEUS_FILE" "$ALERT_RULES_FILE" .env
find acohub-log -type f \( -name "*.yaml" -o -name "*.yml" -o -name "*.alloy" \) -exec sed -i "s/AUTHIP/${HOSTIP}/g" {} +

# 创建数据持久化目录并设置最小必要权限
mkdir -p /opt/prometheus-data/{data,conf,alertmanager}
mkdir -p /data/minio/{data1,data2,data3}
mkdir -p /opt/process-exporter/config
mkdir -p /var/lib/node_exporter/textfile
mkdir -p ./acohub-log/config/loki/rules/fake/

chown -R 65534:65534 /opt/prometheus-data/data /opt/prometheus-data/alertmanager
chmod -R 755 /opt/prometheus-data/conf

# 拷贝配置文件到挂载目录
cp prometheus.yml alert-rules.yml alertmanager.yml blackbox.yml /opt/prometheus-data/conf/
cp process-exporter.yml /opt/process-exporter/config/

# 识别 CPU 架构并按需加载离线镜像包
ARCH="$(uname -m)"
case "$ARCH" in
    aarch64|arm64|arm*)
        COMPOSE_ARCH="aarch64"
        TAR_FILE="arm_prometheus.tar.gz"
        ;;
    x86_64|amd64)
        COMPOSE_ARCH="x86_64"
        TAR_FILE="amd_prometheus.tar.gz"
        ;;
    *)
        echo "不支持的服务器架构：$ARCH"
        exit 1
        ;;
esac

if [ -f "$TAR_FILE" ]; then
    echo "检测到本地离线镜像包 ${TAR_FILE}，正在导入..."
    docker load -i "$TAR_FILE"
    if ! docker image inspect wyj/feishu-webhook >/dev/null 2>&1; then
        echo "离线包中未包含 wyj/feishu-webhook，正在本地构建 feishu-webhook 镜像..."
        docker build -t wyj/feishu-webhook "${SCRIPT_DIR}/feishu-webhook"
    fi
else
    echo "未检测到离线镜像包 ${TAR_FILE}（GitHub 在线部署模式）："
    echo "1) 正在本地构建自定义飞书告警镜像 wyj/feishu-webhook..."
    docker build -t wyj/feishu-webhook "${SCRIPT_DIR}/feishu-webhook"
    echo "2) 其余公共组件镜像将在启动时通过 docker pull 在线拉取。"
fi

LOCAL_BIN="${SCRIPT_DIR}/docker-compose-linux-${COMPOSE_ARCH}"

# 1. 优先检测 docker compose (V2 插件)
if docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD=(docker compose)
# 2. 其次检测系统已有的 docker-compose
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD=(docker-compose)
# 3. 检查安装目录下是否有对应架构的本地二进制包
elif [ -f "$LOCAL_BIN" ]; then
    echo "检测到本地安装包 ${LOCAL_BIN}，正在安装为 /usr/local/bin/docker-compose..."
    cp "$LOCAL_BIN" /usr/local/bin/docker-compose
    chmod +x /usr/local/bin/docker-compose
    COMPOSE_CMD=(docker-compose)
# 4. 本地也未找到，询问是否从 GitHub 下载对应架构版本
else
    read -r -p "未找到 docker compose 及本地 ${LOCAL_BIN}，是否从 GitHub 下载？[y/N]: " CONFIRM
    case "$CONFIRM" in
        [yY]|[yY][eE][sS])
            COMPOSE_VERSION="v2.29.7"
            DOWNLOAD_URL="https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-${COMPOSE_ARCH}"
            echo "正在从 GitHub 下载 ${DOWNLOAD_URL}..."
            curl -fSL "$DOWNLOAD_URL" -o /usr/local/bin/docker-compose
            chmod +x /usr/local/bin/docker-compose
            COMPOSE_CMD=(docker-compose)
            ;;
        *)
            echo "已取消下载，退出执行。"
            exit 1
            ;;
    esac
fi

echo "使用命令: ${COMPOSE_CMD[*]}"
# 1) 先启动 minio 与 feishu-webhook，完成 loki 存储桶初始化后再拉起 loki 等其余服务，避免首次启动时序竞争重启
"${COMPOSE_CMD[@]}" -f "$YAML_FILE" up -d minio feishu-webhook

# 自动初始化 MinIO 中的 loki 存储桶（纯标准库 AWS SigV4 签名，无需额外安装 mc 客户端，完全兼容离线环境）
echo "正在检查并初始化 MinIO loki 存储桶..."
MINIO_USER="$(grep -E '^MINIO_ROOT_USER=' .env | head -n1 | cut -d= -f2- || echo minioadmin)"
MINIO_PASS="$(grep -E '^MINIO_ROOT_PASSWORD=' .env | head -n1 | cut -d= -f2- || echo minioadmin)"
docker exec -e MINIO_AK="${MINIO_USER:-minioadmin}" -e MINIO_SK="${MINIO_PASS:-minioadmin}" feishu-webhook python -c '
import os, time, hmac, hashlib, datetime, urllib.request, urllib.error

ak = os.environ.get("MINIO_AK") or "minioadmin"
sk = os.environ.get("MINIO_SK") or "minioadmin"
host = "minio:9000"
bucket = "loki"

for _ in range(15):
    try:
        urllib.request.urlopen(f"http://{host}/minio/health/live", timeout=2)
        break
    except Exception:
        time.sleep(2)

now = datetime.datetime.now(datetime.timezone.utc)
amz_date = now.strftime("%Y%m%dT%H%M%SZ")
date_stamp = now.strftime("%Y%m%d")
region, service = "us-east-1", "s3"
payload_hash = hashlib.sha256(b"").hexdigest()
canonical_headers = f"host:{host}\nx-amz-content-sha256:{payload_hash}\nx-amz-date:{amz_date}\n"
signed_headers = "host;x-amz-content-sha256;x-amz-date"
canonical_request = f"PUT\n/{bucket}\n\n{canonical_headers}\n{signed_headers}\n{payload_hash}"
cred_scope = f"{date_stamp}/{region}/{service}/aws4_request"
string_to_sign = f"AWS4-HMAC-SHA256\n{amz_date}\n{cred_scope}\n{hashlib.sha256(canonical_request.encode()).hexdigest()}"

def sign(key, msg):
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()

signing_key = sign(sign(sign(sign(("AWS4" + sk).encode("utf-8"), date_stamp), region), service), "aws4_request")
signature = hmac.new(signing_key, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
auth = f"AWS4-HMAC-SHA256 Credential={ak}/{cred_scope}, SignedHeaders={signed_headers}, Signature={signature}"

req = urllib.request.Request(
    f"http://{host}/{bucket}",
    data=b"",
    method="PUT",
    headers={"Host": host, "x-amz-date": amz_date, "x-amz-content-sha256": payload_hash, "Authorization": auth},
)
try:
    urllib.request.urlopen(req, timeout=5)
    print("MinIO 存储桶 loki 创建成功")
except urllib.error.HTTPError as e:
    if e.code in (200, 409):
        print("MinIO 存储桶 loki 已就绪")
    else:
        print(f"提示：MinIO 存储桶初始化返回 HTTP {e.code}")
except Exception as e:
    print(f"提示：MinIO 存储桶检查跳过 ({e})")
' -- 2>/dev/null || true

# 2) 存储桶就绪后拉起全部剩余服务
"${COMPOSE_CMD[@]}" -f "$YAML_FILE" up -d

echo "部署完成！请执行 '${COMPOSE_CMD[*]} ps' 查看服务运行状态。"
