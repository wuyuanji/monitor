#!/bin/bash
# add-monitor-targets.sh — 源端交互式接入被监控主机并自动扫描容器生成常驻告警规则
#
# 功能特性：
#   1. 支持逗号 `,` 分隔一次输入多台目标主机 IP（例如：10.12.1.170,10.12.5.208）；
#   2. 优先静默检测 SSH 免密连通性：若已免密则不提示输入任何用户名密码，直接连接检查；
#      若未免密，则通过 OpenSSH ControlMaster 复用连接，每台主机只需认证 1 次；
#   3. 自动结合 `docker ps -a`、`docker inspect`（反查各容器关联的 docker-compose.yml 路径）
#      并解析 compose 编排中定义但尚未启动/未创建的容器，防止遗漏任何必启容器；
#   4. 同时检查目标主机 node-exporter(9100)、cadvisor(8080)、minio(9000) 指标端口就绪状态；
#   5. 逐台打印完整容器状态清单，支持一键确认或通过 `-序号/-容器名`、`+容器名`、`=完整列表`、`e(编辑器)` 自由增删改；
#   6. 写入 prometheus.yml 与 alert-rules.yml 前先经 promtool 严格校验语法，通过后自动热重载生效。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

PROM_FILE="${SCRIPT_DIR}/prometheus.yml"
RULES_FILE="${SCRIPT_DIR}/alert-rules.yml"

if [ ! -f "$PROM_FILE" ] || [ ! -f "$RULES_FILE" ]; then
    echo "错误：未在 ${SCRIPT_DIR} 下找到 prometheus.yml 或 alert-rules.yml" >&2
    exit 1
fi

CTL_DIR="$(mktemp -d /tmp/prom-ssh-mux.XXXXXX)"
cleanup() {
    if [ -d "$CTL_DIR" ]; then
        for sock in "$CTL_DIR"/mux-*; do
            [ -S "$sock" ] && ssh -S "$sock" -O exit dummy >/dev/null 2>&1 || true
        done
        rm -rf "$CTL_DIR"
    fi
}
trap cleanup EXIT

valid_ip() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]
}

echo "============================================================"
echo "  交互式接入被监控主机 & 自动扫描容器常驻守护规则"
echo "============================================================"
read -r -p "请输入要监控的目标主机 IP（多台请用逗号 , 分隔，直接回车退出）: " RAW_INPUT

# 兼容英文逗号、中文逗号与空格分隔
NORMALIZED="$(printf '%s' "$RAW_INPUT" | tr '，,' '  ')"
TARGET_IPS=()
for token in $NORMALIZED; do
    if valid_ip "$token"; then
        # 去重
        dup=0
        for existing in "${TARGET_IPS[@]:-}"; do
            if [ "$existing" = "$token" ]; then
                dup=1
                break
            fi
        done
        if [ "$dup" -eq 0 ]; then
            TARGET_IPS+=("$token")
        fi
    else
        echo "警告：跳过非法 IPv4 地址 '$token'"
    fi
done

if [ "${#TARGET_IPS[@]}" -eq 0 ]; then
    echo "未输入有效目标 IP，已退出。"
    exit 0
fi

# 记录待写入的配置变更
CONFIRMED_HOSTS=()
declare -A HOST_MINIO_OK
declare -A HOST_CONTAINERS

for ip in "${TARGET_IPS[@]}"; do
    echo ""
    echo "------------------------------------------------------------"
    echo ">>> 正在连接检查目标主机: ${ip}"
    echo "------------------------------------------------------------"

    SOCK="${CTL_DIR}/mux-${ip}"
    SSH_USER="root"
    SSH_OPTS=(-o ControlPath="$SOCK" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)

    # 优先静默测试 root 免密登录：成功则完全不询问用户名与密码
    if ssh -n -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "root@${ip}" true 2>/dev/null; then
        echo "[免密连接成功] root@${ip} 可直接访问，正在扫描容器与编排文件..."
        ssh -n -fN -M -o ControlPersist=180s "${SSH_OPTS[@]}" "root@${ip}"
    else
        read -r -p "主机 ${ip} 未检测到 root 免密登录，请输入 SSH 用户名 [默认 root，输入 s 跳过该主机]: " input_user
        if [ "${input_user:-}" = "s" ] || [ "${input_user:-}" = "S" ]; then
            echo "已跳过主机 ${ip}。"
            continue
        fi
        SSH_USER="${input_user:-root}"
        echo "正在建立到 ${SSH_USER}@${ip} 的复用 SSH 连接（仅需验证一次密码）..."
        if ! ssh -fN -M -o ControlPersist=180s -o ConnectTimeout=10 "${SSH_OPTS[@]}" "${SSH_USER}@${ip}"; then
            echo "错误：无法连接 ${SSH_USER}@${ip}，跳过该主机。"
            continue
        fi
    fi

    # 远程执行只读深度扫描：docker ps -a + docker inspect 关联 compose 文件 + 解析未启动容器 + 端口检查
    SCAN_OUT="$(ssh "${SSH_OPTS[@]}" "${SSH_USER}@${ip}" 'python3 -' <<'REMOTE_PY'
import json
import os
import re
import subprocess
import urllib.request

def run(cmd):
    try:
        r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, universal_newlines=True, timeout=15)
        return r.returncode, r.stdout
    except Exception:
        return 1, ""

def check_http(url):
    try:
        with urllib.request.urlopen(url, timeout=3) as resp:
            return resp.status == 200
    except Exception:
        return False

port_9100 = check_http("http://127.0.0.1:9100/metrics")
port_8080 = check_http("http://127.0.0.1:8080/metrics")
port_9000 = check_http("http://127.0.0.1:9000/minio/v2/metrics/cluster")

rc, out = run(["docker", "ps", "-a", "-q"])
cids = [x.strip() for x in out.splitlines() if x.strip()] if rc == 0 else []

ps_containers = {}      # name -> {"state": ..., "status": ..., "service": ..., "compose": ...}
service_to_cname = {}   # (compose_file, service) -> actual container name
compose_files = []

if cids:
    rc, ins_out = run(["docker", "inspect"] + cids)
    if rc == 0:
        for obj in json.loads(ins_out):
            name = (obj.get("Name") or "").lstrip("/")
            if not name:
                continue
            state_obj = obj.get("State") or {}
            state = state_obj.get("Status") or "unknown"
            labels = (obj.get("Config") or {}).get("Labels") or {}
            cfiles_raw = labels.get("com.docker.compose.project.config_files") or ""
            wdir = labels.get("com.docker.compose.project.working_dir") or ""
            svc = labels.get("com.docker.compose.service") or ""

            resolved_files = []
            for cf in [x.strip() for x in cfiles_raw.split(",") if x.strip()]:
                if not os.path.isabs(cf) and wdir:
                    cf = os.path.normpath(os.path.join(wdir, cf))
                resolved_files.append(cf)
                if os.path.isfile(cf) and cf not in compose_files:
                    compose_files.append(cf)
                if svc:
                    service_to_cname[(cf, svc)] = name

            ps_containers[name] = {
                "state": state,
                "service": svc,
                "compose_files": resolved_files,
            }

def expand_env_default(val):
    return re.sub(r"\$\{[^:}]+:-([^}]+)\}", r"\1", val)

def parse_compose_services(cf):
    """优先调用 docker compose config --format json；若不支持则使用零依赖缩进解析，提取所有未注释的 service -> 期望容器名。"""
    project = os.path.basename(os.path.dirname(cf)) or "app"
    for cmd in (["docker", "compose", "-f", cf, "config", "--format", "json"],):
        rc, out = run(cmd)
        if rc == 0 and out.strip().startswith("{"):
            try:
                data = json.loads(out)
                proj = data.get("name") or project
                res = {}
                for svc, sconf in (data.get("services") or {}).items():
                    cname = (sconf or {}).get("container_name") or service_to_cname.get((cf, svc)) or f"{proj}-{svc}-1"
                    res[svc] = cname
                if res:
                    return res
            except Exception:
                pass

    # 纯标准库 YAML 缩进解析回退（自动忽略 # 注释掉的服务，如 # acocloud-web）
    res = {}
    try:
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            lines = f.readlines()
    except Exception:
        return res

    in_services = False
    services_indent = None
    svc_indent = None
    cur_svc = None
    svc_cnames = {}

    for raw in lines:
        stripped = raw.lstrip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(stripped)
        clean = stripped.split("#")[0].rstrip()
        if not clean:
            continue

        if not in_services:
            if re.match(r"^services\s*:\s*$", clean):
                in_services = True
                services_indent = indent
            continue

        if indent <= services_indent:
            in_services = False
            cur_svc = None
            continue

        m_key = re.match(r"^([A-Za-z0-9_.-]+)\s*:\s*$", clean)
        if m_key and (svc_indent is None or indent == svc_indent):
            svc_indent = indent
            cur_svc = m_key.group(1)
            svc_cnames.setdefault(cur_svc, None)
            continue

        if cur_svc and svc_indent is not None and indent > svc_indent:
            m_cn = re.match(r"^container_name\s*:\s*['\"]?([^'\"\s]+)['\"]?\s*$", clean)
            if m_cn:
                svc_cnames[cur_svc] = expand_env_default(m_cn.group(1))

    for svc, cname in svc_cnames.items():
        if not cname:
            cname = service_to_cname.get((cf, svc)) or (svc if svc in ps_containers else f"{project}-{svc}-1")
        res[svc] = cname
    return res

compose_expected = {}  # container_name -> compose_file
for cf in compose_files:
    for svc, cname in parse_compose_services(cf).items():
        compose_expected.setdefault(cname, cf)

# 汇总合并：docker ps -a 中的所有容器 + compose 文件中定义但尚未创建的容器
merged = []
all_names = sorted(set(ps_containers.keys()) | set(compose_expected.keys()))
for name in all_names:
    in_ps = name in ps_containers
    in_cp = name in compose_expected
    if in_ps and in_cp:
        state = ps_containers[name]["state"]
        source = f"compose+容器 ({compose_expected[name]})"
    elif in_ps and not in_cp:
        state = ps_containers[name]["state"]
        orig_cfs = ps_containers[name]["compose_files"]
        if orig_cfs:
            source = f"仅残留容器(compose已注释/移除: {orig_cfs[0]})"
        else:
            source = "独立运行容器(非compose创建)"
    else:
        state = "missing(未创建/未启动)"
        source = f"仅在compose定义 ({compose_expected[name]})"
    merged.append({"name": name, "state": state, "source": source})

result = {
    "ports": {"node_exporter_9100": port_9100, "cadvisor_8080": port_8080, "minio_9000": port_9000},
    "compose_files": compose_files,
    "containers": merged,
}
print(json.dumps(result, ensure_ascii=False))
REMOTE_PY
)"

    # 关闭当前主机复用连接
    ssh -S "$SOCK" -O exit "${SSH_USER}@${ip}" >/dev/null 2>&1 || true

    if [ -z "$SCAN_OUT" ]; then
        echo "错误：主机 ${ip} 容器扫描未返回结果（请确认目标机已安装 docker 与 python3），跳过。"
        continue
    fi

    # 解析扫描 JSON
    P9100="$(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; print("正常" if json.load(sys.stdin)["ports"]["node_exporter_9100"] else "未开启")')"
    P8080="$(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; print("正常" if json.load(sys.stdin)["ports"]["cadvisor_8080"] else "未开启")')"
    P9000="$(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; print("可用" if json.load(sys.stdin)["ports"]["minio_9000"] else "未公开/无")')"

    echo ""
    echo "主机 ${ip} 采集端口状态: node-exporter(9100)=${P9100} | cadvisor(8080)=${P8080} | minio(9000)=${P9000}"
    if [ "$P9100" != "正常" ] || [ "$P8080" != "正常" ]; then
        echo "⚠️  提示：该主机 9100 或 8080 尚未就绪，接入监控前请确保目标机已启动 node-exporter 与 cadvisor！"
    fi

    printf '%s' "$SCAN_OUT" | python3 -c '
import sys, json
d = json.load(sys.stdin)
cfs = d["compose_files"]
if cfs:
    print("识别到的 docker-compose 文件:")
    for cf in cfs:
        print("  -", cf)
else:
    print("识别到的 docker-compose 文件: 无")
print("-" * 76)
print("  %-5s %-22s %-26s %s" % ("序号", "当前状态", "容器名", "发现来源"))
print("-" * 76)
for idx, c in enumerate(d["containers"], 1):
    idx_s = "[%d]" % idx
    print("  %-5s %-22s %-26s %s" % (idx_s, c["state"], c["name"], c["source"]))
print("-" * 76)
'

    # 提取初始候选容器列表（默认包含全部发现项，含未启动但在 compose 中的容器，交由用户确认/删减）
    mapfile -t CUR_LIST < <(printf '%s' "$SCAN_OUT" | python3 -c 'import sys,json; [print(c["name"]) for c in json.load(sys.stdin)["containers"]]')

    # 进入当前主机的容器清单确认/修改交互循环
    SKIP_HOST=0
    while true; do
        echo ""
        echo "主机 [${ip}] 当前待监控容器清单（共 ${#CUR_LIST[@]} 个）："
        if [ "${#CUR_LIST[@]}" -eq 0 ]; then
            echo "  （空：仅监控主机与通用指标，不配置单容器常驻守护）"
        else
            for i in "${!CUR_LIST[@]}"; do
                printf "  [%d] %s\n" "$((i + 1))" "${CUR_LIST[$i]}"
            done
        fi
        echo ""
        echo "操作说明："
        echo "  直接回车 或 输入 Y : 确认监控以上容器清单"
        echo "  -序号 或 -容器名   : 移除不需要监控的项（可逗号分隔，如: -13,-15 或 -svn,-acocloud-web）"
        echo "  +容器名            : 追加其他需要监控的容器（如: +my-app，可与 - 组合使用）"
        echo "  =容器1,容器2       : 直接重置替换为指定的容器列表"
        echo "  e                  : 打开文本编辑器 (${EDITOR:-vi}) 自由编辑容器清单"
        echo "  s                  : 跳过主机 ${ip}（不写入任何监控配置）"
        read -r -p "请对主机 [${ip}] 确认或修改 [Y/-/+ /=/e/s]: " act

        case "${act:-Y}" in
            [Yy])
                break
                ;;
            [Ss])
                SKIP_HOST=1
                echo "已跳过主机 ${ip}。"
                break
                ;;
            [Ee])
                TMP_EDIT="$(mktemp)"
                printf "%s\n" "${CUR_LIST[@]}" > "$TMP_EDIT"
                "${EDITOR:-vi}" "$TMP_EDIT"
                mapfile -t CUR_LIST < <(grep -v '^[[:space:]]*#' "$TMP_EDIT" | awk 'NF{print $1}' | awk '!seen[$0]++')
                rm -f "$TMP_EDIT"
                ;;
            =*)
                 custom_raw="${act#=}"
                 mapfile -t CUR_LIST < <(printf '%s' "$custom_raw" | tr '，,' '\n\n' | tr ' ' '\n' | awk 'NF{print $1}' | awk '!seen[$0]++')
                ;;
            *)
                # 解析 + / - 增量修改指令
                NEW_LIST=("${CUR_LIST[@]}")
                TOKENS="$(printf '%s' "$act" | tr '，,' '  ')"
                declare -A TO_REMOVE=()
                TO_ADD=()
                for tk in $TOKENS; do
                    if [[ "$tk" == -* ]]; then
                        val="${tk#-}"
                        if [[ "$val" =~ ^[0-9]+$ ]] && [ "$val" -ge 1 ] && [ "$val" -le "${#CUR_LIST[@]}" ]; then
                            TO_REMOVE["${CUR_LIST[$((val - 1))]}"]=1
                        elif [ -n "$val" ]; then
                            TO_REMOVE["$val"]=1
                        fi
                    elif [[ "$tk" == +* ]]; then
                        val="${tk#+}"
                        if [ -n "$val" ]; then
                            TO_ADD+=("$val")
                        fi
                    else
                        echo "提示：未识别的指令 '$tk'（移除请加前缀 -，新增请加前缀 +，确认请输入 Y）"
                    fi
                done
                FILTERED=()
                for item in "${NEW_LIST[@]:-}"; do
                    if [ -z "$item" ]; then
                        continue
                    fi
                    if [ -z "${TO_REMOVE[$item]:-}" ]; then
                        FILTERED+=("$item")
                    fi
                done
                for add_item in "${TO_ADD[@]:-}"; do
                    if [ -z "$add_item" ]; then
                        continue
                    fi
                    exists=0
                    for f in "${FILTERED[@]:-}"; do
                        if [ "$f" = "$add_item" ]; then
                            exists=1
                            break
                        fi
                    done
                    if [ "$exists" -eq 0 ]; then
                        FILTERED+=("$add_item")
                    fi
                done
                CUR_LIST=("${FILTERED[@]:-}")
                unset TO_REMOVE
                ;;
        esac
    done

    if [ "$SKIP_HOST" -eq 0 ]; then
        CONFIRMED_HOSTS+=("$ip")
        HOST_MINIO_OK["$ip"]="$P9000"
        HOST_CONTAINERS["$ip"]="${CUR_LIST[*]:-}"
    fi
done

if [ "${#CONFIRMED_HOSTS[@]}" -eq 0 ]; then
    echo ""
    echo "没有已确认的主机需要写入配置，已退出。"
    exit 0
fi

echo ""
echo "============================================================"
echo "正在生成配置并通过 promtool 严格校验语法..."
echo "============================================================"

cp "$PROM_FILE" "${PROM_FILE}.bak-addtargets"
cp "$RULES_FILE" "${RULES_FILE}.bak-addtargets"

# 构造 JSON 参数传给 Python 统一安全更新 prometheus.yml 与 alert-rules.yml
PAYLOAD_FILE="$(mktemp)"
{
    echo "["
    for idx in "${!CONFIRMED_HOSTS[@]}"; do
        hip="${CONFIRMED_HOSTS[$idx]}"
        m_ok="${HOST_MINIO_OK[$hip]}"
        c_str="${HOST_CONTAINERS[$hip]}"
        comma=","
        [ "$idx" -eq "$(( ${#CONFIRMED_HOSTS[@]} - 1 ))" ] && comma=""
        python3 - "$hip" "$m_ok" "$c_str" "$comma" <<'PY'
import json, sys
hip, m_ok, c_str, comma = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
cs = [x for x in c_str.split() if x]
print(json.dumps({"ip": hip, "minio": m_ok == "可用", "containers": cs}) + comma)
PY
    done
    echo "]"
} > "$PAYLOAD_FILE"

python3 - "$PROM_FILE" "$RULES_FILE" "$PAYLOAD_FILE" <<'PY'
import json
import re
import sys
from pathlib import Path

prom_p = Path(sys.argv[1])
rules_p = Path(sys.argv[2])
items = json.loads(Path(sys.argv[3]).read_text(encoding="utf-8"))

prom = prom_p.read_text(encoding="utf-8")
rules = rules_p.read_text(encoding="utf-8")

def add_job_target(yaml_text, job_regex, target):
    """在对应 job_name 的 targets: 下幂等追加目标。"""
    if re.search(rf"^\s*-\s*['\"]?{re.escape(target)}['\"]?\s*$", yaml_text, re.M):
        return yaml_text
    m = re.search(job_regex, yaml_text, re.M)
    if not m:
        return yaml_text
    pos = m.end()
    t_match = re.search(r"^(\s*-\s*targets:\s*\n)(\s*-\s*[^\n]+)", yaml_text[pos:], re.M)
    if not t_match:
        return yaml_text
    indent_line = re.match(r"^(\s*-\s*)", t_match.group(2)).group(1)
    insert_at = pos + t_match.end()
    return yaml_text[:insert_at] + f"\n{indent_line}{target}" + yaml_text[insert_at:]

for item in items:
    ip = item["ip"]
    prom = add_job_target(prom, r"^\s*-\s*job_name:\s*['\"]?Node['\"]?\s*$", f"{ip}:9100")
    prom = add_job_target(prom, r"^\s*-\s*job_name:\s*['\"]?Containers['\"]?\s*$", f"{ip}:8080")
    if item["minio"]:
        prom = add_job_target(prom, r"^\s*-\s*job_name:\s*['\"]?minio-job['\"]?\s*$", f"{ip}:9000")

    # 先清理该主机旧的自动生成容器块（幂等覆盖更新）
    marker_re = re.compile(
        rf"\n?[ \t]*# >>> AUTO-MANAGED HOST {re.escape(ip)} START[\s\S]*?# <<< AUTO-MANAGED HOST {re.escape(ip)} END\n?",
        re.M,
    )
    rules = marker_re.sub("\n", rules)

    # node-exporter 和 cadvisor 已由全局规则守护，不重复生成静态 vector(1) 避免 promtool lint 重复提示
    biz_containers = [c for c in item["containers"] if c not in ("node-exporter", "cadvisor")]
    if biz_containers:
        block_lines = [f"      # >>> AUTO-MANAGED HOST {ip} START"]
        for c in biz_containers:
            block_lines.append("      - record: expected_container_info")
            block_lines.append("        expr: vector(1)")
            block_lines.append(f'        labels: {{ instance: "{ip}", container: "{c}" }}')
        block_lines.append(f"      # <<< AUTO-MANAGED HOST {ip} END")
        block_str = "\n".join(block_lines) + "\n\n"

        anchor = "      - alert: ContainerDown"
        if anchor in rules:
            rules = rules.replace(anchor, block_str + anchor, 1)

prom_p.write_text(prom, encoding="utf-8")
rules_p.write_text(rules, encoding="utf-8")
PY
rm -f "$PAYLOAD_FILE"

# 使用 promtool 校验语法（若本地存在 prom/prometheus 镜像）
if command -v docker >/dev/null 2>&1 && docker image inspect prom/prometheus:v3.5.0 >/dev/null 2>&1; then
    if ! docker run --rm --entrypoint promtool -v "${SCRIPT_DIR}:/etc/prometheus:ro" prom/prometheus:v3.5.0 check config /etc/prometheus/prometheus.yml; then
        echo "错误：promtool 校验失败，正在自动回滚修改！" >&2
        mv -f "${PROM_FILE}.bak-addtargets" "$PROM_FILE"
        mv -f "${RULES_FILE}.bak-addtargets" "$RULES_FILE"
        exit 1
    fi
fi
rm -f "${PROM_FILE}.bak-addtargets" "${RULES_FILE}.bak-addtargets"

# 若挂载目录存在且 Prometheus 正在运行，自动同步并热重载
if [ -d /opt/prometheus-data/conf ]; then
    cp "$PROM_FILE" "$RULES_FILE" /opt/prometheus-data/conf/
    if curl -sf -X POST http://127.0.0.1:9091/-/reload >/dev/null 2>&1; then
        echo "✅ 配置已同步至 /opt/prometheus-data/conf/ 并完成 Prometheus 热重载生效！"
    else
        echo "✅ 配置已同步至 /opt/prometheus-data/conf/（当前 Prometheus 尚未运行，启动后自动生效）。"
    fi
else
    echo "✅ 已更新本地 ${PROM_FILE} 与 ${RULES_FILE}。"
fi

echo ""
echo "本次已完成接入确认的主机汇总："
for hip in "${CONFIRMED_HOSTS[@]}"; do
    echo "  - ${hip} : 监控容器 [${HOST_CONTAINERS[$hip]:-仅基础指标}]"
done
