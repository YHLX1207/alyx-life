#!/usr/bin/env bash
# 哨兵：检查主仓库存活 + 连续死亡计数
#
# 被 alyx-sentinel 工作流调用。
# 输出到 GITHUB_OUTPUT：alive / reason / age / dead_streak / takeover
#
# ⚠️ Round 12 升级：从"只能报警"到"自动接管"。
#    之前哨兵只输出 alive=false 并触发 error 注解，需要人工介入。
#    现在：连续 3 次确认主仓库死亡后，自动派发本仓库的 alyx-cycle。
#
#   为什么要"连续 3 次"：
#     单次超时可能是瞬时故障（网络抖动、GitHub 延迟）。
#     3 次 × 30 分钟 = 90 分钟确认期，避免误接管。
#
#   ⚠️ 设计约束：
#     · 平时绝不写主仓库（避免状态冲突）
#     · 只在接管时才派发本仓库的 alyx-cycle
#     · 接管后由本仓库的 alyx-cycle 继续运行
set -uo pipefail

TK="${TK:-${GH_TOKEN:-}}"
PRIMARY="${PRIMARY:-YHLX1207/alyx-life}"
SELF_REPO="${SELF_REPO:-${GITHUB_REPOSITORY:-YHLX1207/alyx-mirror}}"
DEAD_THRESHOLD_MIN=90     # 心跳超过 90 分钟判定为疑似死亡
TAKEOVER_STREAK=3         # 连续 3 次确认才接管

if [ -z "$TK" ]; then
  echo "  ✗ 无 token"
  [ -n "${GITHUB_OUTPUT:-}" ] && {
    echo "alive=false" >> "$GITHUB_OUTPUT"
    echo "reason=无 token" >> "$GITHUB_OUTPUT"
    echo "age=-1" >> "$GITHUB_OUTPUT"
    echo "dead_streak=0" >> "$GITHUB_OUTPUT"
    echo "takeover=false" >> "$GITHUB_OUTPUT"
  }
  exit 0
fi

python3 - "$TK" "$PRIMARY" "$SELF_REPO" "$DEAD_THRESHOLD_MIN" "$TAKEOVER_STREAK" <<'PY'
import sys, os, json, base64, datetime, urllib.request, urllib.error

tk, primary, self_repo = sys.argv[1], sys.argv[2], sys.argv[3]
dead_th = int(sys.argv[4])
takeover_streak = int(sys.argv[5])
hdr = {"Authorization": f"token {tk}", "User-Agent": "alyx-sentinel",
       "Accept": "application/vnd.github+json", "Connection": "close"}

alive = False
reason = ""
age_min = -1.0

# ---------- 读主仓库心跳 ----------
try:
    url = f"https://api.github.com/repos/{primary}/contents/state/journal.jsonl"
    d = json.loads(urllib.request.urlopen(
        urllib.request.Request(url, headers=hdr), timeout=25).read())
    body = base64.b64decode(d.get("content", "")).decode("utf-8", "ignore")
    lines = [l for l in body.strip().split("\n") if l.strip()]
    if lines:
        last = json.loads(lines[-1])
        ts = last.get("ts", "")
        t = datetime.datetime.strptime(ts, "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=datetime.timezone.utc)
        now = datetime.datetime.now(datetime.timezone.utc)
        age_min = (now - t).total_seconds() / 60
        if age_min <= dead_th:
            alive = True
            reason = f"心跳 {age_min:.0f} 分钟前，正常"
        else:
            reason = f"心跳 {age_min:.0f} 分钟前，超过 {dead_th} 分钟阈值"
    else:
        reason = "心跳文件为空"
except urllib.error.HTTPError as e:
    reason = f"无法读取主仓库 HTTP {e.code}"
except Exception as e:
    reason = f"检查失败 {str(e)[:50]}"

# ---------- 读本仓库之前的连续死亡计数 ----------
prev_streak = 0
try:
    surl = f"https://api.github.com/repos/{self_repo}/contents/state/sentinel.jsonl"
    sd = json.loads(urllib.request.urlopen(
        urllib.request.Request(surl, headers=hdr), timeout=20).read())
    sbody = base64.b64decode(sd.get("content", "")).decode("utf-8", "ignore")
    slines = [l for l in sbody.strip().split("\n") if l.strip()]
    if slines:
        prev_streak = json.loads(slines[-1]).get("dead_streak", 0)
except Exception:
    pass   # 首次运行，无历史

# ---------- 计算新计数 ----------
if alive:
    dead_streak = 0
else:
    dead_streak = prev_streak + 1

takeover = dead_streak >= takeover_streak

print(f"  主仓库: {primary}")
print(f"  状态: {'存活' if alive else '疑似死亡'}")
print(f"  原因: {reason}")
print(f"  连续死亡: {dead_streak} / 接管阈值 {takeover_streak}")
if takeover:
    print(f"  ⚠ 连续 {dead_streak} 次确认死亡，触发自动接管")

out = os.environ.get("GITHUB_OUTPUT")
if out:
    with open(out, "a", encoding="utf-8") as f:
        f.write(f"alive={'true' if alive else 'false'}\n")
        f.write(f"reason={reason}\n")
        f.write(f"age={age_min:.1f}\n")
        f.write(f"dead_streak={dead_streak}\n")
        f.write(f"takeover={'true' if takeover else 'false'}\n")
PY
