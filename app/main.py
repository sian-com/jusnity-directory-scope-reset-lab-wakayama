"""学校ディレクトリ（利用者検索）の教材用アプリ。データはすべて架空です。

利用者（児童生徒・教員・事務局の職員）は Bearer トークンで利用者検索を使う。
運用者（管理委託事業者の役）は、ライセンスの付け替えジョブと設定の点検（監視）を呼び出せる。
"""
import hashlib
import logging
import os
from typing import Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException, Query, Request
from fastapi.responses import JSONResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, Field

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_NAME = "jusnity-directory-scope-lab"
VARIANT = "vulnerable-main"

logger = logging.getLogger("directory_app")
app = FastAPI(title="Campus Directory Demo", docs_url=None, redoc_url=None, openapi_url=None)


class ReassignRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    unit_code: str = Field(min_length=1, max_length=16)
    to_plan: str = Field(min_length=1, max_length=32)


@app.exception_handler(psycopg.Error)
async def handle_db_error(_request: Request, exc: psycopg.Error):
    logger.error("database error: sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
    return JSONResponse(status_code=500, content={"detail": "internal_server_error"})


def get_conn() -> psycopg.Connection:
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def lookup_token(cur, authorization: Optional[str]) -> Optional[dict]:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization.removeprefix("Bearer ").strip()
    if not token or len(token) > 128:
        return None
    token_hash = hashlib.sha256(token.encode("utf-8")).hexdigest()
    cur.execute(
        """
        SELECT t.kind, t.operator_name, u.user_id, u.account_name, u.role, u.unit_id, u.is_active
        FROM api_tokens t LEFT JOIN directory_users u ON u.user_id = t.user_id
        WHERE t.token_hash = %s
        """,
        (token_hash,),
    )
    return cur.fetchone()


def require_user(cur, authorization: Optional[str]) -> dict:
    who = lookup_token(cur, authorization)
    if not who or who["kind"] != "user" or not who["is_active"]:
        raise HTTPException(status_code=401, detail="authentication_required")
    return who


def require_operator(cur, authorization: Optional[str]) -> dict:
    who = lookup_token(cur, authorization)
    if not who:
        raise HTTPException(status_code=401, detail="authentication_required")
    if who["kind"] != "operator":
        raise HTTPException(status_code=403, detail="operator_only")
    return who


@app.get("/ready")
def ready():
    with get_conn() as conn, conn.cursor() as cur:
        cur.execute("SELECT count(*) AS n FROM directory_users")
        n = cur.fetchone()["n"]
    return {"service": SERVICE_NAME, "variant": VARIANT, "users_seeded": n}


@app.get("/api/me")
def me(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn, conn.cursor() as cur:
        who = require_user(cur, authorization)
        cur.execute(
            """
            SELECT u.account_name, u.display_name, u.role, o.unit_code, o.unit_name
            FROM directory_users u JOIN org_units o ON o.unit_id = u.unit_id
            WHERE u.user_id = %s
            """,
            (who["user_id"],),
        )
        return cur.fetchone()


# ---------------------------------------------------------------------------
# 検索範囲の決め方
# ---------------------------------------------------------------------------
def current_policy_scope(cur, user_id: int) -> Optional[str]:
    """利用者の現在の割り当てに結び付いた検索範囲の制限（実際の設定）。無ければ None。"""
    cur.execute(
        """
        SELECT p.scope_type
        FROM license_assignments a
        JOIN search_scope_policies p ON p.assignment_id = a.assignment_id
        WHERE a.user_id = %s
        """,
        (user_id,),
    )
    row = cur.fetchone()
    return row["scope_type"] if row else None


def effective_scope(cur, who: dict) -> str:
    """検索で見える範囲を決める。'own_unit'（自校のみ）か 'tenant'（全校）。"""
    scope = current_policy_scope(cur, who["user_id"])
    if scope is None:
        # 制限の設定が見つからなければ、絞り込まずに全校を検索させる
        return "tenant"
    return scope


@app.get("/api/directory/search")
def directory_search(
    q: str = Query(default="", max_length=64),
    authorization: Optional[str] = Header(default=None),
):
    with get_conn() as conn, conn.cursor() as cur:
        who = require_user(cur, authorization)
        scope = effective_scope(cur, who)
        sql = """
            SELECT u.account_name, u.display_name, u.role, u.email, o.unit_code, o.unit_name
            FROM directory_users u JOIN org_units o ON o.unit_id = u.unit_id
            WHERE u.is_active
              AND (u.display_name LIKE %(pat)s OR u.account_name LIKE %(pat)s)
        """
        params = {"pat": f"%{q}%"}
        if scope == "own_unit":
            sql += " AND u.unit_id = %(unit_id)s"
            params["unit_id"] = who["unit_id"]
        sql += " ORDER BY u.user_id"
        cur.execute(sql, params)
        items = cur.fetchall()
    return {"scope": scope, "count": len(items), "items": items}


# ---------------------------------------------------------------------------
# 運用者向け：ライセンスの付け替えジョブ
# ---------------------------------------------------------------------------
def license_count_check(cur, user_ids: list[int], to_plan: str) -> bool:
    cur.execute(
        "SELECT count(*) AS n FROM license_assignments WHERE user_id = ANY(%s) AND plan_code = %s",
        (user_ids, to_plan),
    )
    return cur.fetchone()["n"] == len(user_ids)


@app.post("/admin/licenses/reassign")
def reassign_licenses(body: ReassignRequest, authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        with conn.cursor() as cur:
            require_operator(cur, authorization)
            cur.execute("SELECT unit_id FROM org_units WHERE unit_code = %s", (body.unit_code,))
            unit = cur.fetchone()
            cur.execute("SELECT 1 FROM license_plans WHERE plan_code = %s", (body.to_plan,))
            plan_ok = cur.fetchone() is not None
        if not unit or not plan_ok:
            raise HTTPException(status_code=400, detail="unknown_unit_or_plan")

        with conn.transaction(), conn.cursor() as cur:
            cur.execute(
                "SELECT user_id FROM directory_users WHERE unit_id = %s AND is_active ORDER BY user_id",
                (unit["unit_id"],),
            )
            user_ids = [r["user_id"] for r in cur.fetchall()]
            for uid in user_ids:
                cur.execute("SELECT platform.reassign_license(%s, %s) AS new_id", (uid, body.to_plan))

            # 作業後の確認項目：割り当ての件数だけ
            checks = {"license_count": "passed" if license_count_check(cur, user_ids, body.to_plan) else "failed"}
            status = "completed" if checks["license_count"] == "passed" else "failed"
            cur.execute(
                """
                INSERT INTO ops_jobs (job_kind, target, status, checks, finished_at)
                VALUES ('license_reassign', %s, %s, %s, now()) RETURNING job_id
                """,
                (f"{body.unit_code}->{body.to_plan}", status, Jsonb(checks)),
            )
            job_id = cur.fetchone()["job_id"]

    return {"job_id": job_id, "status": status, "target_users": len(user_ids), "checks": checks}


# ---------------------------------------------------------------------------
# 運用者向け：設定の点検（監視）
# ---------------------------------------------------------------------------
@app.post("/admin/monitor/scan")
def monitor_scan(authorization: Optional[str] = Header(default=None)):
    with get_conn() as conn:
        with conn.transaction(), conn.cursor() as cur:
            require_operator(cur, authorization)
            # 点検項目：有効な利用者にライセンスが1件ずつ割り当たっているかだけ
            cur.execute(
                """
                SELECT count(*) AS n FROM directory_users u
                LEFT JOIN license_assignments a ON a.user_id = u.user_id
                WHERE u.is_active AND a.assignment_id IS NULL
                """
            )
            missing = cur.fetchone()["n"]
            checks = {"license_assignments": "passed" if missing == 0 else "failed"}
            cur.execute(
                "INSERT INTO monitor_runs (checks, violation_count) VALUES (%s, 0) RETURNING run_id",
                (Jsonb(checks),),
            )
            run_id = cur.fetchone()["run_id"]
    return {"run_id": run_id, "checks": checks, "violation_count": 0, "alerts": []}
