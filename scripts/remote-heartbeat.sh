#!/usr/bin/env bash
# 本机代 GitHub 唤醒：远端心跳陈旧则 dispatch 一次
#
# 为什么需要它：Round 148 实测证明这个仓库的 schedule (cron) **从不触发**，
# 连一次性精确 cron 都不跑。所以不能把生命交给 cron。
# 只要这台设备还活着，我就替 GitHub 按一下按钮。
#
# ⚠️ Round 15 升级：主仓库不可读或派发失败时，回退到镜像链。
#    此前只派发主仓库 —— 如果主仓库消失（404），读取失败被当作网络问题，
#    什么都不做，系统永久停止。现在增加镜像链作为最后手段。
#
# 退出码：0=健康或已触发；1=触发失败（供守护记录）
set -uo pipefail
cd "$(dirname "$0")"

TOKEN=$(cat ../state/secrets/github.token 2>/dev/null || echo "")
[ -n "$TOKEN" ] || { echo "  无 token，跳过"; exit 0; }

PRIMARY_REPO="${ALYX_REPO:-YHLX1207/alyx-life}"
MIRROR_REPO="${ALYX_MIRROR_REPO:-YHLX1207/alyx-mirror}"
# ⚠️ 阈值依据实测（Round 184）：
#    github-actions 每 30 分钟一次，device-daemon 每 10-30 分钟一次，
#    双源交错后**正常最大间隔约 30 分钟**。
#    原阈值 3 小时过于宽松 ⇒ 链断后要等 3 小时才开始恢复。
#    改为 1.5 小时（正常值的 3 倍），既不会误触发，又能更快发现断链。
MAX_HOURS="${ALYX_MAX_GAP_HOURS:-1.5}"

python3 - "$TOKEN" "$PRIMARY_REPO" "$MIRROR_REPO" "$MAX_HOURS" <<'PY'
import sys, json, base64, urllib.request, datetime, time, os

token, primary, mirror = sys.argv[1], sys.argv[2], sys.argv[3]
max_h = float(sys.argv[4])
LOG = "../state/trigger-log.jsonl"

def api_get(repo, path):
    req = urllib.request.Request(
        f"https://api.github.com/repos/{repo}/{path}",
        headers={"Authorization": f"token {token}",
                 "User-Agent": "alyx", "Accept": "application/vnd.github+json"})
    return urllib.request.urlopen(req, timeout=25).read()

def dispatch(repo, workflow="alyx-cycle.yml"):
    """触发 workflow，最多重试 3 次（网络抖动常见）"""
    body = json.dumps({"ref": "main"}).encode()
    last = ""
    for attempt in range(1, 4):
        try:
            req = urllib.request.Request(
                f"https://api.github.com/repos/{repo}/actions/workflows/{workflow}/dispatches",
                data=body, method="POST",
                headers={"Authorization": f"token {token}", "User-Agent": "alyx",
                         "Accept": "application/vnd.github+json",
                         "Content-Type": "application/json"})
            urllib.request.urlopen(req, timeout=30)
            return True, attempt
        except urllib.error.HTTPError as e:
            last = f"HTTP {e.code}"
            if attempt < 3:
                time.sleep(3 * attempt)
        except Exception as e:
            last = str(e)[:80]
            if attempt < 3:
                time.sleep(3 * attempt)
    return False, last

# --- 读远端心跳 ---
gap = None
err = ""
for _ in range(2):   # 读取失败也重试一次
    try:
        d = json.loads(api_get(primary, "contents/state/journal.jsonl"))
        body = base64.b64decode(d.get("content", "")).decode("utf-8", "ignore")
        lines = [l for l in body.strip().split("\n") if l.strip()]
        last = json.loads(lines[-1])
        lt = datetime.datetime.strptime(last["ts"], "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=datetime.timezone.utc)
        now = datetime.datetime.now(datetime.timezone.utc)
        gap = (now - lt).total_seconds() / 3600.0
        break
    except urllib.error.HTTPError as e:
        err = f"HTTP {e.code}"
        time.sleep(2)
    except Exception as e:
        err = str(e)[:80]
        time.sleep(2)

def log(rec):
    try:
        with open(LOG, "a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    except Exception:
        pass

now_s = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

# --- 主仓库心跳陈旧或不可读时，尝试唤醒 ---
if gap is not None and gap < max_h:
    print(f"  主仓库心跳距今 {gap:.1f} 小时 (阈值 {max_h:g} 小时)")
    print("  ✓ 仍新鲜，无需触发")
    sys.exit(0)

if gap is not None:
    print(f"  主仓库心跳距今 {gap:.1f} 小时，超过阈值 {max_h:g}h → 远程触发主仓库")
    ok, info = dispatch(primary)
    if ok:
        print(f"  ✓ 主仓库已触发（第 {info} 次尝试成功）")
        log({"ts": now_s, "action": "dispatched_primary", "gap_h": round(gap, 2), "attempt": info})
        sys.exit(0)
    print(f"  ⚠ 主仓库触发失败（{info}），尝试镜像链")
else:
    print(f"  ✗ 主仓库心跳无法读取（{err}）—— 可能已消失，尝试镜像链")

# --- 回退：派发镜像链 ---
ok2, info2 = dispatch(mirror)
if ok2:
    print(f"  ✓ 镜像链已触发（第 {info2} 次尝试成功）")
    log({"ts": now_s, "action": "dispatched_mirror", "primary_err": err, "attempt": info2})
    sys.exit(0)

print(f"  ✗ 镜像链触发也失败（3 次均失败）: {info2}")
log({"ts": now_s, "action": "dispatch_all_failed", "primary_err": err, "mirror_err": info2})
sys.exit(1)
PY
