#!/bin/bash
# init-loki-bucket.sh — 自动在 MinIO 中初始化 loki 存储桶（幂等，支持纯离线环境）
# 前置条件：minio 与 feishu-webhook 容器已启动（docker compose up -d minio feishu-webhook）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

MINIO_USER="minioadmin"
MINIO_PASS="minioadmin"
if [ -f .env ]; then
    u="$(grep -E '^MINIO_ROOT_USER=' .env | head -n1 | cut -d= -f2- || true)"
    p="$(grep -E '^MINIO_ROOT_PASSWORD=' .env | head -n1 | cut -d= -f2- || true)"
    [ -n "$u" ] && MINIO_USER="$u"
    [ -n "$p" ] && MINIO_PASS="$p"
fi

echo "正在检查并初始化 MinIO loki 存储桶..."
docker exec -e MINIO_AK="$MINIO_USER" -e MINIO_SK="$MINIO_PASS" feishu-webhook python -c '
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
'
