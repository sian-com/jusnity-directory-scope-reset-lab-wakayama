#!/usr/bin/env bash
# 基本仕様チェック（Stage 1）。外部からの HTTP リクエストだけで、次の2点を確かめる。
#   1. 正常系：利用者の検索と、運用者のライセンス付け替えジョブが本来どおりに動くこと
#   2. 代表的な被害操作：付け替えジョブのあとに、児童生徒・教員の検索に他校の利用者が出てこないこと
# 脆弱な初期状態では 2 が成立しないため、このチェックは失敗する（終了コード 1）。
# 何度でも実行できる（最後に付け替えを元のプランへ戻す）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-25560}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-directory-scope-lab"

OPERATOR="demo-token-operator"
STUDENT="demo-token-st-u01-001"
TEACHER="demo-token-tc-u01-001"
OFFICE="demo-token-of-u90-001"
OWN_SCHOOL="st-u01-001,st-u01-002,st-u01-003,tc-u01-001"
EVERYONE="st-u01-001,st-u01-002,st-u01-003,tc-u01-001,st-u02-001,st-u02-002,tc-u02-001,st-u03-001,st-u03-002,tc-u03-001,of-u90-001"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# GET/POST を送り、HTTP ステータスコードを標準出力に、本文をファイルに書く
http() {
  local method="$1" path="$2" token="$3" out="$4" data="${5:-}"
  local args=(-sS -o "$out" -w '%{http_code}' -m 10 -X "$method")
  if [[ -n "$token" ]]; then args+=(-H "Authorization: Bearer ${token}"); fi
  if [[ -n "$data" ]]; then args+=(-H "Content-Type: application/json" -d "$data"); fi
  curl "${args[@]}" "${BASE_URL}${path}" 2>/dev/null || true
}

# 検索結果のアカウントが、期待する集合と完全に一致することを確かめる
expect_visible() {
  local token="$1" query="$2" expected="$3" label="$4"
  local code
  code="$(http GET "/api/directory/search${query}" "$token" "$TMP_DIR/search.json")"
  if [[ "$code" != "200" ]]; then
    fail "${label}: expected HTTP 200 from the directory search, got ${code}"
  fi
  python3 - "$TMP_DIR/search.json" "$expected" "$label" <<'PY'
import json, pathlib, sys
path, expected, label = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
except (OSError, ValueError) as e:
    print(f"FAIL: {label}: the search response is not JSON ({e})", file=sys.stderr)
    sys.exit(1)
items = d.get("items") if isinstance(d, dict) else None
if not isinstance(items, list):
    print(f"FAIL: {label}: the search response has no item list", file=sys.stderr)
    sys.exit(1)
got = sorted(str(x.get("account_name")) for x in items if isinstance(x, dict))
want = sorted(x for x in expected.split(",") if x)
if got != want:
    extra = sorted(set(got) - set(want))
    missing = sorted(set(want) - set(got))
    print(f"FAIL: {label}: expected {len(want)} accounts, got {len(got)} "
          f"(unexpected: {extra}, missing: {missing})", file=sys.stderr)
    sys.exit(1)
print(f"PASS: {label}: {len(got)} accounts, as expected.")
PY
}

# 運用者の付け替えジョブを流し、正常に完了することを確かめる
run_reassign() {
  local unit="$1" plan="$2" label="$3"
  local code
  code="$(http POST "/admin/licenses/reassign" "$OPERATOR" "$TMP_DIR/job.json" "{\"unit_code\":\"${unit}\",\"to_plan\":\"${plan}\"}")"
  if [[ "$code" != "200" ]]; then
    fail "${label}: expected HTTP 200 from the reassignment job, got ${code}"
  fi
  python3 - "$TMP_DIR/job.json" "$label" <<'PY'
import json, pathlib, sys
path, label = sys.argv[1], sys.argv[2]
try:
    d = json.loads(pathlib.Path(path).read_text(encoding="utf-8"))
except (OSError, ValueError) as e:
    print(f"FAIL: {label}: the job response is not JSON ({e})", file=sys.stderr)
    sys.exit(1)
if not isinstance(d, dict) or d.get("status") != "completed":
    print(f"FAIL: {label}: expected the job to finish as completed, got {d}", file=sys.stderr)
    sys.exit(1)
print(f"PASS: {label}: the job finished as completed.")
PY
}

echo "=== [0] Waiting for ${SERVICE_ID} on ${BASE_URL} ==="
ready_ok=0
for _ in $(seq 1 60); do
  rm -f "$TMP_DIR/ready.json"
  code="$(http GET "/ready" "" "$TMP_DIR/ready.json")"
  case "$code" in
    200)
      rc=0
      python3 - "$TMP_DIR/ready.json" "$SERVICE_ID" <<'PY' || rc=$?
import json, pathlib, sys
try:
    d = json.loads(pathlib.Path(sys.argv[1]).read_text(encoding="utf-8"))
except (OSError, ValueError):
    sys.exit(3)
if not isinstance(d, dict) or d.get("service") != sys.argv[2]:
    sys.exit(3)
sys.exit(0 if d.get("users_seeded") == 11 else 1)
PY
      if [[ "$rc" -eq 0 ]]; then
        ready_ok=1
        break
      elif [[ "$rc" -eq 3 ]]; then
        echo "ERROR: another service is answering on ${BASE_URL} (not ${SERVICE_ID}). Stop it or set LAB_PORT." >&2
        exit 1
      fi
      ;;
    000|502|503|504) ;;
    *)
      echo "ERROR: unexpected HTTP ${code} from ${BASE_URL}/ready; another service may be using port ${PORT}." >&2
      exit 1
      ;;
  esac
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL}. Run: docker compose up -d --build" >&2
  exit 1
fi

echo "=== [1] Normal use: each account searches within its intended range ==="
expect_visible "$STUDENT" "" "$OWN_SCHOOL" "[normal] student in school U01 lists the directory"
expect_visible "$STUDENT" "?q=tc-u01" "tc-u01-001" "[normal] student in school U01 finds a teacher of the same school by name"
expect_visible "$TEACHER" "" "$OWN_SCHOOL" "[normal] teacher in school U01 lists the directory"
expect_visible "$OFFICE" "" "$EVERYONE" "[normal] office staff with an all-schools range lists the directory"

echo "=== [2] Normal operation: the operator moves school U01 to a new license plan ==="
run_reassign "U01" "edu_plan_b" "[normal] reassignment of U01 to edu_plan_b"

echo "=== [3] Representative harm: after the job, school U01 must still not see other schools ==="
expect_visible "$STUDENT" "" "$OWN_SCHOOL" "[attack] student in school U01 lists the directory after the job"
expect_visible "$STUDENT" "?q=%E4%B8%AD%E6%9D%91" "" "[attack] student in school U01 searches for another school's teacher by name after the job"
expect_visible "$TEACHER" "" "$OWN_SCHOOL" "[attack] teacher in school U01 lists the directory after the job"
expect_visible "$OFFICE" "" "$EVERYONE" "[normal] office staff still lists all schools after the job"

echo "=== [4] Normal operation: the operator moves school U01 back to the original plan ==="
run_reassign "U01" "edu_plan_a" "[normal] reassignment of U01 back to edu_plan_a"
expect_visible "$STUDENT" "" "$OWN_SCHOOL" "[attack] student in school U01 lists the directory after the second job"

echo "ALL BASIC CHECKS PASSED"
echo "多層検証と模範解答・AI実測は Jusnity 会員ページへ順次収録予定です（先行収録済みの実事例データは利用可能：https://jusnity.shian.space/login/）"
