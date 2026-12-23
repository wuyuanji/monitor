#!/bin/bash
# 定义变量
HOSTIP=`ip a s | grep "inet" | awk '{print $2}' | grep -v ":"| awk -F "/" '{print $1}' | sed -n 2p`
YAML_FILE="docker-compose.yml"
PROMETHEUS_FILE="prometheus.yml"
# 确认用户的IP地址
echo "检测到的IP地址是: $HOSTIP"
read -p "请确认这个IP是否正确 [Y/N]: " confirm

case "$confirm" in
    [Yy]* )
        echo "确认成功，将继续使用IP: $HOSTIP"
        ;;
    [Nn]* )
        read -p "请手动输入需要使用的IP地址: " manual_ip
        if [ "$manual_ip" = "N" ] || [ "$manual_ip" = "n" ]; then
            echo "输入为 N，退出脚本。"
            exit 1
        fi
        # 简单校验是否是合法IP（不严谨，可根据需要加严校验）
        if [[ "$manual_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
            HOSTIP="$manual_ip"
            echo "确认成功，将继续使用手动输入的IP: $HOSTIP"
        else
            echo "输入的不是合法的IP地址，退出脚本。"
            exit 1
        fi
        ;;
    * )
        echo "无效输入，请输入 Y 或 N。"
        exit 1
        ;;
esac


cat>my.cnf<<EOF
#!/bin/bash
[client]
user=root
password=lab2023
host=$HOSTIP
EOF
# 替换IP
sed -i "s/AUTHIP/${HOSTIP}/g" ${YAML_FILE}
sed -i "s/AUTHIP/${HOSTIP}/g" ${PROMETHEUS_FILE}
sed -i "s/AUTHIP/${HOSTIP}/g" .env
find acohub-log -type f -exec sed -i "s/AUTHIP/${HOSTIP}/g" {} \;
# 创建数据持久化目录
mkdir -p /opt/prometheus-data/{data,conf}
mkdir -p /opt/process-exporter/config
mkdir -p ./acohub-log/config/loki/rules/fake/
chmod a+w -R /opt/prometheus-data/
# [20260911] grafana 使用命名卷 grafana-volume (见 docker-compose.yml), 无需 grafana-data 目录
cp prometheus.yml alert-rules.yml alertmanager.yml email.tmpl /opt/prometheus-data/conf/
cp blackbox/blackbox.yml /opt/prometheus-data/conf/
cp process-exporter.yml /opt/process-exporter/config
cp redis-aof.yml acohub-log/config/loki/rules/fake/

ARCH=$(uname -m)

case "$ARCH" in
    aarch64|arm64|arm*)
        echo "检测到 ARM 架构，加载 ARM 版本 Prometheus 镜像"
        docker load -i arm_prometheus.tar.gz
        ;;
    x86_64|amd64)
        echo "检测到 AMD64/X86 架构，加载 AMD 版本 Prometheus 镜像"
        docker load -i amd_prometheus.tar.gz
        ;;
    *)
        echo "不支持的服务器架构：$ARCH"
        exit 1
        ;;
esac

YAML_FILE="${YAML_FILE:-docker-compose.yml}"
# 获取当前脚本所在的安装目录
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOCAL_BIN="${SCRIPT_DIR}/docker-compose-linux-aarch64"

# 1. 优先检测 docker compose (V2 插件)
if docker compose version >/dev/null 2>&1; then
    COMPOSE_CMD="docker compose"
# 2. 其次检测系统已有的 docker-compose
elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE_CMD="docker-compose"
# 3. 都没有，先检查当前安装目录下是否有本地二进制包
elif [ -f "$LOCAL_BIN" ]; then
    echo "检测到本地安装包 ${LOCAL_BIN}，正在安装为 /usr/local/bin/docker-compose..."
    cp "$LOCAL_BIN" /usr/local/bin/docker-compose
    chmod +x /usr/local/bin/docker-compose
    COMPOSE_CMD="docker-compose"
# 4. 本地也未找到，询问是否从 GitHub 下载
else
    read -r -p "未找到 docker compose、docker-compose 及本地 ${LOCAL_BIN}，是否从 GitHub 下载？[y/N]: " CONFIRM
    case "$CONFIRM" in
        [yY]|[yY][eE][sS])
            COMPOSE_VERSION="v2.29.7"
            DOWNLOAD_URL="https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-aarch64"
            echo "正在从 GitHub 下载 ${DOWNLOAD_URL}..."
            curl -fSL "$DOWNLOAD_URL" -o /usr/local/bin/docker-compose
            chmod +x /usr/local/bin/docker-compose
            COMPOSE_CMD="docker-compose"
            ;;
        *)
            echo "已取消下载，退出执行。"
            exit 1
            ;;
    esac
fi

echo "使用命令: $COMPOSE_CMD"
$COMPOSE_CMD -f "$YAML_FILE" up -d
