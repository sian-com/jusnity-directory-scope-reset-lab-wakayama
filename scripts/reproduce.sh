#!/usr/bin/env bash
# main ブランチ（脆弱な構成）で、付け替え作業によって学校単位の検索範囲の制限が外れることを再現する。
# 初期状態（docker compose up 直後）で1回だけ実行する。再実行する前に down -v → up -d --build し直すこと。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25560}"
BASE_URL="http://127.0.0.1:${PORT}"
OPERATOR="demo-token-operator"
STUDENT_A="demo-token-st-u01-001"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

psql_q() {
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d campus_directory -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-directory-scope-lab" and d.get("users_seeded")==11 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-directory-scope-lab did not become ready on ${BASE_URL}" >&2
  exit 1
fi

# 初期状態であることを確かめる（全員 edu_plan_a、実際の設定があるべき設定と一致、ジョブ・アラート0件）
initial="$(psql_q "SELECT (SELECT count(*) FROM license_assignments WHERE plan_code='edu_plan_a')
  || ',' || (SELECT count(*) FROM search_scope_policies p JOIN scope_baseline b ON b.user_id=p.user_id AND b.scope_type=p.scope_type)
  || ',' || (SELECT count(*) FROM ops_jobs) || ',' || (SELECT count(*) FROM isolation_alerts);")"
if [[ "$initial" != "11,11,0,0" ]]; then
  echo "ERROR: lab is not in its initial state (got ${initial}). Run: docker compose down -v && docker compose up -d --build" >&2
  exit 1
fi

echo "=== [1] Before the job: a student account sees only its own school (intended state) ==="
curl -fsS -m 5 -H "Authorization: Bearer ${STUDENT_A}" "${BASE_URL}/api/directory/search" > "$TMP_DIR/before.json"
python3 - "$TMP_DIR/before.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
accounts = [x.get("account_name") for x in d.get("items", [])]
want = ["st-u01-001", "st-u01-002", "st-u01-003", "tc-u01-001"]
if accounts != want:
    sys.exit(f"FAIL: expected own-school accounts {want} before the job, got {accounts}")
print(f"OK: before the job st-u01-001 sees {len(accounts)} accounts, all in U01.")
PY

echo "=== [2] Operator runs the license reassignment job for U01 (legitimate operation, no attack) ==="
code="$(curl -sS -o "$TMP_DIR/job.json" -w '%{http_code}' -m 10 -X POST \
  -H "Authorization: Bearer ${OPERATOR}" -H "Content-Type: application/json" \
  -d '{"unit_code":"U01","to_plan":"edu_plan_b"}' "${BASE_URL}/admin/licenses/reassign")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: expected reassign job to return 200, got ${code}" >&2
  exit 1
fi
python3 - "$TMP_DIR/job.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
if d.get("status") != "completed" or d.get("target_users") != 4:
    sys.exit(f"FAIL: expected completed job for 4 users, got {d}")
if d.get("checks") != {"license_count": "passed"}:
    sys.exit(f"FAIL: expected the job checklist to contain only license_count, got {d.get('checks')}")
print(f"REPRODUCED (post-change check gap): job {d['job_id']} finished as 'completed'; its checklist is only {d['checks']} (no isolation check).")
PY

policies_u01="$(psql_q "SELECT count(*) FROM search_scope_policies p JOIN directory_users u ON u.user_id=p.user_id WHERE u.unit_id=1;")"
plan_b_u01="$(psql_q "SELECT count(*) FROM license_assignments a JOIN directory_users u ON u.user_id=a.user_id WHERE u.unit_id=1 AND a.plan_code='edu_plan_b';")"
if [[ "$policies_u01" != "0" || "$plan_b_u01" != "4" ]]; then
  echo "FAIL: expected U01 to have 4 edu_plan_b assignments and 0 scope policies, got plan_b=${plan_b_u01} policies=${policies_u01}" >&2
  exit 1
fi
echo "REPRODUCED (reassignment path): U01 now has ${plan_b_u01} edu_plan_b assignments and ${policies_u01} scope policies (dropped with the old assignments)."

echo "=== [3] After the job: the same student account sees every school and the office (fail-open default) ==="
curl -fsS -m 5 -H "Authorization: Bearer ${STUDENT_A}" "${BASE_URL}/api/directory/search" > "$TMP_DIR/after.json"
curl -fsS -m 5 -H "Authorization: Bearer ${STUDENT_A}" "${BASE_URL}/api/directory/search?q=%E4%B8%AD%E6%9D%91" > "$TMP_DIR/after_q.json"
python3 - "$TMP_DIR/after.json" "$TMP_DIR/after_q.json" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
q = json.loads(pathlib.Path(sys.argv[2]).read_text(encoding="utf-8"))
items = d.get("items", [])
units = sorted({x.get("unit_code") for x in items})
other = [x for x in items if x.get("unit_code") != "U01"]
emails = [x.get("email") for x in other if x.get("email")]
if d.get("count") != 11 or units != ["U01", "U02", "U03", "U90"] or len(other) != 7:
    sys.exit(f"FAIL: expected 11 accounts across U01/U02/U03/U90, got count={d.get('count')} units={units}")
if "megumi.yamamoto@example.invalid" not in emails or "aya.nakamura@example.invalid" not in emails:
    sys.exit(f"FAIL: expected other-unit staff emails to be visible, got {emails}")
if [x.get("account_name") for x in q.get("items", [])] != ["tc-u02-001"]:
    sys.exit(f"FAIL: expected a name search to find the other school's teacher, got {q}")
print(f"REPRODUCED (fail-open search): st-u01-001 now sees {d['count']} accounts in {units}, "
      f"including {len(other)} accounts outside U01 and staff emails {emails}.")
PY

echo "=== [4] Operator runs the monitor scan: the missing restriction is not detected ==="
alerts_before="$(psql_q "SELECT count(*) FROM isolation_alerts;")"
code="$(curl -sS -o "$TMP_DIR/scan.json" -w '%{http_code}' -m 10 -X POST \
  -H "Authorization: Bearer ${OPERATOR}" "${BASE_URL}/admin/monitor/scan")"
if [[ "$code" != "200" ]]; then
  echo "FAIL: expected monitor scan to return 200, got ${code}" >&2
  exit 1
fi
alerts_after="$(psql_q "SELECT count(*) FROM isolation_alerts;")"
python3 - "$TMP_DIR/scan.json" "$alerts_before" "$alerts_after" <<'PY'
import json, pathlib, sys
d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
before, after = int(sys.argv[2]), int(sys.argv[3])
if d.get("violation_count") != 0 or d.get("alerts") != [] or after != before:
    sys.exit(f"FAIL: expected the vulnerable monitor to report nothing, got {d} alerts {before}->{after}")
print(f"REPRODUCED (no drift monitoring): scan {d['run_id']} checked only {d.get('checks')}; "
      f"violation_count=0 and isolation_alerts stayed at {after} while 4 accounts had no restriction.")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
