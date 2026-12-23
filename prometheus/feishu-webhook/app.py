"""Alertmanager -> 飞书卡片中转服务。

特性：
- 卡片颜色随状态/级别变化（严重红 / 警告黄 / 信息蓝 / 恢复绿）。
- 飞书原生两列表格展示，白名单标签仅展示实际存在的字段。
- 同组多条告警合并到达时，自动汇总展示所有关联目标（容器/挂载点/接口/实例），不吞明细。
- 黑盒接口告警（含 api_name 标签）单独展示接口、请求 URL 与 HTTP 状态码。
- 底部操作按钮：快速沉默（精确带入全部 groupLabels 到新建静默页）、修改规则、查询告警、查看大屏。
"""
import os
import time
import logging
import datetime
import urllib.parse
import requests
from flask import Flask, request, jsonify

app = Flask(__name__)

# 兼容 Gunicorn 日志输出到容器标准错误流
gunicorn_logger = logging.getLogger("gunicorn.error")
if gunicorn_logger.handlers:
    app.logger.handlers = gunicorn_logger.handlers
    app.logger.setLevel(gunicorn_logger.level)
else:
    logging.basicConfig(level=logging.INFO)

FEISHU_URL = os.environ.get("FEISHU_WEBHOOK_URL", "").strip()
GRAFANA_URL = os.environ.get("GRAFANA_URL", "").strip().rstrip("/")
ALERTMANAGER_URL = os.environ.get("ALERTMANAGER_URL", "").strip().rstrip("/")
DASHBOARD_URL = os.environ.get("GRAFANA_DASHBOARD_URL", "").strip()
WHITELIST = [
    x.strip()
    for x in os.environ.get(
        "LABEL_WHITELIST",
        "hostname,ip,env,pod,namespace,mountpoint,device,container,component,app",
    ).split(",")
    if x.strip()
]

CST = datetime.timezone(datetime.timedelta(hours=8))
SESSION = requests.Session()


def fmt_time(s):
    if not s:
        return "-"
    try:
        dt = datetime.datetime.fromisoformat(s.replace("Z", "+00:00"))
        if dt.tzinfo is None:
            dt = dt.replace(tzinfo=datetime.timezone.utc)
        return dt.astimezone(CST).strftime("%Y-%m-%d %H:%M:%S")
    except Exception:
        return s


def _cell(v):
    s = "" if v is None else str(v).replace("\r", " ").replace("\n", " ").strip()
    return s or "-"


def _button(text, url):
    return {
        "tag": "button",
        "text": {"tag": "plain_text", "content": text},
        "type": "default",
        "url": url,
    }


def _summarize_merged_alerts(alerts):
    """当同一分组包含多条告警时，提取每条告警最具区分度的标识，避免明细丢失。"""
    items = []
    candidate_keys = ("container", "name", "mountpoint", "device", "api_name", "app", "pod", "job", "instance")
    for item in alerts[:10]:
        lbl = item.get("labels") or {}
        ann = item.get("annotations") or {}
        parts = []
        for k in candidate_keys:
            if lbl.get(k):
                parts.append(f"{k}={lbl[k]}")
                if len(parts) >= 2:
                    break
        desc = ann.get("summary") or ann.get("description") or ""
        tag = "/".join(parts) if parts else _cell(desc)[:40]
        if tag and tag not in items:
            items.append(tag)
    suffix = f" 等共 {len(alerts)} 条" if len(alerts) > 10 else ""
    return _cell("；".join(items) + suffix)


@app.route("/webhook", methods=["POST"])
def webhook():
    data = request.get_json(force=True, silent=True) or {}
    status = data.get("status", "firing")
    alerts = data.get("alerts", [])
    if not alerts:
        return jsonify({"status": "ok", "ignored": True})

    first = alerts[0]
    labels = first.get("labels", {})
    annotations = first.get("annotations", {})
    alertname = labels.get("alertname", "未知告警")
    severity = labels.get("severity", "warning")
    is_resolved = status == "resolved"

    if is_resolved:
        template, title = "green", f"恢复：{alertname}（{len(alerts)} 条）"
    elif severity == "critical":
        template, title = "red", f"严重告警：{alertname}（{len(alerts)} 条）"
    elif severity == "warning":
        template, title = "yellow", f"警告：{alertname}（{len(alerts)} 条）"
    else:
        template, title = "blue", f"告警：{alertname}（{len(alerts)} 条）"

    def _status_code():
        sc = annotations.get("status_code")
        if sc and str(sc).strip() not in ("", "0", "-"):
            return str(sc).strip()
        if alertname == "ProbeFailed":
            return "无响应"
        return "-"

    group = data.get("groupLabels") or {}
    group_text = "、".join(f"{k}={v}" for k, v in group.items()) or "-"
    is_api = bool(labels.get("api_name"))
    rows = [
        {"field": "状态", "value": "已恢复" if is_resolved else "触发中"},
        {"field": "级别", "value": severity},
        {"field": "分组", "value": group_text},
    ]
    if is_api:
        rows += [
            {"field": "接口", "value": _cell(labels.get("api_name"))},
            {"field": "请求 URL", "value": _cell(labels.get("instance"))},
            {"field": "状态码", "value": _status_code()},
        ]
    else:
        rows.append({"field": "实例", "value": _cell(labels.get("instance"))})

    rows.append({"field": "任务", "value": _cell(labels.get("job"))})

    if len(alerts) > 1:
        rows.append({"field": "合并项", "value": _summarize_merged_alerts(alerts)})

    for key in WHITELIST:
        if key == "api_name" and is_api:
            continue
        if labels.get(key):
            rows.append({"field": key, "value": _cell(labels.get(key))})

    rows += [
        {"field": "摘要", "value": _cell(annotations.get("summary"))},
        {"field": "详情", "value": _cell(annotations.get("description"))},
        {"field": "开始", "value": fmt_time(first.get("startsAt"))},
    ]
    if is_resolved:
        rows.append({"field": "结束", "value": fmt_time(first.get("endsAt"))})

    elements = [
        {
            "tag": "table",
            "columns": [
                {"name": "field", "display_name": "项目", "data_type": "text", "width": "80px"},
                {"name": "value", "display_name": "内容", "data_type": "text", "width": "auto"},
            ],
            "rows": rows,
        },
        {"tag": "hr"},
    ]

    actions = []
    if ALERTMANAGER_URL:
        silence_matchers = {k: v for k, v in group.items() if v}
        if "alertname" not in silence_matchers:
            silence_matchers["alertname"] = alertname
        if "instance" not in silence_matchers and labels.get("instance"):
            silence_matchers["instance"] = labels["instance"]
        matcher_str = ", ".join(
            f'{k}="{str(v).replace(chr(34), "")}"' for k, v in silence_matchers.items()
        )
        filt = urllib.parse.quote(f"{{{matcher_str}}}")
        actions.append(_button("快速沉默", f"{ALERTMANAGER_URL}/#/silences/new?filter={filt}"))
    if GRAFANA_URL:
        actions.append(_button("修改规则", f"{GRAFANA_URL}/alerting/list"))
    if first.get("generatorURL"):
        actions.append(_button("查询告警", first["generatorURL"]))
    if DASHBOARD_URL:
        actions.append(_button("查看大屏", DASHBOARD_URL))
    if actions:
        elements.append({"tag": "action", "actions": actions})

    body = {
        "msg_type": "interactive",
        "card": {
            "header": {
                "template": template,
                "title": {"tag": "plain_text", "content": title},
            },
            "elements": elements,
        },
    }

    if not FEISHU_URL:
        app.logger.warning("FEISHU_WEBHOOK_URL 为空，跳过发送：%s", title)
        return jsonify({"status": "ok", "sent": False, "reason": "no feishu url"})

    last_exc = None
    for attempt in range(3):
        try:
            resp = SESSION.post(FEISHU_URL, json=body, timeout=10)
            resp.raise_for_status()
            try:
                resp_data = resp.json()
            except Exception:
                resp_data = {}
            if resp_data.get("code", 0) != 0:
                app.logger.error(
                    "飞书未接受消息 [%s]：code=%s msg=%s",
                    alertname,
                    resp_data.get("code"),
                    resp_data.get("msg"),
                )
                return (
                    jsonify(
                        {
                            "status": "error",
                            "sent": False,
                            "reason": f"feishu code={resp_data.get('code')}",
                        }
                    ),
                    500,
                )
            return jsonify({"status": "ok", "sent": True})
        except (requests.ConnectionError, requests.Timeout) as exc:
            last_exc = exc
            app.logger.warning("发飞书失败 [%s]（第 %d/3 次）：%s", alertname, attempt + 1, exc)
            if attempt < 2:
                time.sleep(2)
        except requests.HTTPError as exc:
            try:
                detail = resp.text[:500]
            except Exception:
                detail = ""
            app.logger.error("飞书拒绝了请求 [%s]：%s | 飞书返回：%s", alertname, exc, detail)
            return jsonify({"status": "error", "sent": False, "reason": str(exc)}), 500

    app.logger.error("发飞书 3 次都失败 [%s]：%s", alertname, last_exc)
    return jsonify({"status": "error", "sent": False, "reason": str(last_exc)}), 500


@app.route("/-/healthy", methods=["GET"])
def healthy():
    return jsonify({"status": "ok"})


if __name__ == "__main__":
    port = int(os.environ.get("PORT", "8081"))
    app.run(host="0.0.0.0", port=port, debug=False)
