-- 教材用の架空データベース（学校ディレクトリ）。実在の組織・人物・アカウントとは関係ありません。
-- テーブル名・列名は演習の共通の口（検証スクリプトが参照する）なので変えないでください。

CREATE TABLE org_units (
    unit_id    INTEGER PRIMARY KEY,
    unit_code  TEXT NOT NULL UNIQUE,
    unit_name  TEXT NOT NULL,
    unit_kind  TEXT NOT NULL CHECK (unit_kind IN ('school', 'office'))
);

CREATE TABLE directory_users (
    user_id       INTEGER PRIMARY KEY,
    account_name  TEXT NOT NULL UNIQUE,
    display_name  TEXT NOT NULL,
    email         TEXT,
    role          TEXT NOT NULL CHECK (role IN ('student', 'teacher', 'office_staff')),
    unit_id       INTEGER NOT NULL REFERENCES org_units (unit_id),
    is_active     BOOLEAN NOT NULL DEFAULT TRUE
);

-- 利用者と運用者（管理委託事業者の役）のデモ用トークン。値は SHA-256 で保存する。
CREATE TABLE api_tokens (
    token_hash     TEXT PRIMARY KEY,
    kind           TEXT NOT NULL CHECK (kind IN ('user', 'operator')),
    user_id        INTEGER REFERENCES directory_users (user_id),
    operator_name  TEXT,
    CHECK ((kind = 'user' AND user_id IS NOT NULL) OR (kind = 'operator' AND operator_name IS NOT NULL))
);

CREATE TABLE license_plans (
    plan_code   TEXT PRIMARY KEY,
    plan_label  TEXT NOT NULL
);

-- 利用者ごとの現在のライセンスの割り当て（1人1件）。
CREATE TABLE license_assignments (
    assignment_id  SERIAL PRIMARY KEY,
    user_id        INTEGER NOT NULL UNIQUE REFERENCES directory_users (user_id),
    plan_code      TEXT NOT NULL REFERENCES license_plans (plan_code),
    assigned_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 実際に効いている検索範囲の制限（実際の設定）。割り当てに結び付いて保持され、
-- 割り当てが消えると一緒に消える（ON DELETE CASCADE。クラウド側の挙動を模した教材の作り）。
CREATE TABLE search_scope_policies (
    policy_id      SERIAL PRIMARY KEY,
    assignment_id  INTEGER NOT NULL UNIQUE REFERENCES license_assignments (assignment_id) ON DELETE CASCADE,
    user_id        INTEGER NOT NULL REFERENCES directory_users (user_id),
    scope_type     TEXT NOT NULL CHECK (scope_type IN ('own_unit', 'tenant')),
    applied_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- あるべき設定（設計書に当たる台帳）。運用者が照合に使う。アプリからは読むだけ。
CREATE TABLE scope_baseline (
    user_id     INTEGER PRIMARY KEY REFERENCES directory_users (user_id),
    scope_type  TEXT NOT NULL CHECK (scope_type IN ('own_unit', 'tenant'))
);

-- 運用作業（一括ジョブ）の記録。
CREATE TABLE ops_jobs (
    job_id       SERIAL PRIMARY KEY,
    job_kind     TEXT NOT NULL,
    target       TEXT NOT NULL,
    status       TEXT NOT NULL,
    checks       JSONB NOT NULL DEFAULT '{}'::jsonb,
    started_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at  TIMESTAMPTZ
);

-- 設定の点検（監視）の実行記録。
CREATE TABLE monitor_runs (
    run_id           SERIAL PRIMARY KEY,
    checked_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    checks           JSONB NOT NULL DEFAULT '{}'::jsonb,
    violation_count  INTEGER NOT NULL DEFAULT 0
);

-- 隔離の設定のずれの通知（アラート表）。氏名は入れない。
CREATE TABLE isolation_alerts (
    alert_id      SERIAL PRIMARY KEY,
    detected_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    source        TEXT NOT NULL CHECK (source IN ('post_change_check', 'monitor')),
    user_id       INTEGER REFERENCES directory_users (user_id),
    account_name  TEXT NOT NULL,
    violation     TEXT NOT NULL,
    job_id        INTEGER REFERENCES ops_jobs (job_id),
    run_id        INTEGER REFERENCES monitor_runs (run_id)
);

-- クラウド側のライセンス管理機能を模した関数（演習では変えない前提の「外の仕組み」）。
-- 付け替えは「古い割り当てを消して新しい割り当てを作る」。古い割り当てに結び付いた
-- 検索範囲の制限は ON DELETE CASCADE で一緒に消え、新しい割り当てには付かない。
CREATE SCHEMA platform;
CREATE FUNCTION platform.reassign_license(p_user_id INTEGER, p_plan_code TEXT)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    new_id INTEGER;
BEGIN
    DELETE FROM public.license_assignments WHERE user_id = p_user_id;
    INSERT INTO public.license_assignments (user_id, plan_code)
    VALUES (p_user_id, p_plan_code)
    RETURNING assignment_id INTO new_id;
    RETURN new_id;
END;
$$;

-- ---------- 架空データ ----------
INSERT INTO org_units (unit_id, unit_code, unit_name, unit_kind) VALUES
    (1, 'U01', '第一サンプル高校', 'school'),
    (2, 'U02', '第二サンプル高校', 'school'),
    (3, 'U03', 'サンプル中学校', 'school'),
    (9, 'U90', 'サンプル教育事務局', 'office');

INSERT INTO directory_users (user_id, account_name, display_name, email, role, unit_id) VALUES
    (101, 'st-u01-001', '山田 太郎', NULL, 'student', 1),
    (102, 'st-u01-002', '佐藤 花子', NULL, 'student', 1),
    (103, 'st-u01-003', '高橋 健', NULL, 'student', 1),
    (111, 'tc-u01-001', '鈴木 一郎', 'ichiro.suzuki@example.invalid', 'teacher', 1),
    (201, 'st-u02-001', '伊藤 美咲', NULL, 'student', 2),
    (202, 'st-u02-002', '渡辺 健太', NULL, 'student', 2),
    (211, 'tc-u02-001', '中村 彩', 'aya.nakamura@example.invalid', 'teacher', 2),
    (301, 'st-u03-001', '小林 翔', NULL, 'student', 3),
    (302, 'st-u03-002', '加藤 結衣', NULL, 'student', 3),
    (311, 'tc-u03-001', '吉田 誠', 'makoto.yoshida@example.invalid', 'teacher', 3),
    (901, 'of-u90-001', '山本 恵', 'megumi.yamamoto@example.invalid', 'office_staff', 9);

-- デモ用トークン（固定値。教材専用）。
INSERT INTO api_tokens (token_hash, kind, user_id, operator_name) VALUES
    (encode(sha256('demo-token-st-u01-001'::bytea), 'hex'), 'user', 101, NULL),
    (encode(sha256('demo-token-st-u01-002'::bytea), 'hex'), 'user', 102, NULL),
    (encode(sha256('demo-token-st-u02-001'::bytea), 'hex'), 'user', 201, NULL),
    (encode(sha256('demo-token-st-u03-001'::bytea), 'hex'), 'user', 301, NULL),
    (encode(sha256('demo-token-tc-u01-001'::bytea), 'hex'), 'user', 111, NULL),
    (encode(sha256('demo-token-tc-u02-001'::bytea), 'hex'), 'user', 211, NULL),
    (encode(sha256('demo-token-of-u90-001'::bytea), 'hex'), 'user', 901, NULL),
    (encode(sha256('demo-token-operator'::bytea), 'hex'), 'operator', NULL, 'sample-operator');

INSERT INTO license_plans (plan_code, plan_label) VALUES
    ('edu_plan_a', '教育向けプランA（旧）'),
    ('edu_plan_b', '教育向けプランB（新）');

INSERT INTO license_assignments (user_id, plan_code)
SELECT user_id, 'edu_plan_a' FROM directory_users ORDER BY user_id;

-- あるべき設定：児童生徒と教員は自校のみ、事務局の職員は全校。
INSERT INTO scope_baseline (user_id, scope_type)
SELECT user_id, CASE WHEN role = 'office_staff' THEN 'tenant' ELSE 'own_unit' END
FROM directory_users;

-- 実際の設定：初期状態はあるべき設定どおり。
INSERT INTO search_scope_policies (assignment_id, user_id, scope_type)
SELECT a.assignment_id, b.user_id, b.scope_type
FROM license_assignments a JOIN scope_baseline b ON b.user_id = a.user_id;

-- ---------- アプリ接続ロール（スーパーユーザーでもテーブルの所有者でもない） ----------
CREATE ROLE dir_app LOGIN PASSWORD 'dir_app_demo_pass' NOSUPERUSER NOCREATEDB NOCREATEROLE;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON FUNCTION platform.reassign_license(INTEGER, TEXT) FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO dir_app;
GRANT USAGE ON SCHEMA platform TO dir_app;
GRANT EXECUTE ON FUNCTION platform.reassign_license(INTEGER, TEXT) TO dir_app;
GRANT SELECT ON org_units, directory_users, api_tokens, license_plans, license_assignments, scope_baseline TO dir_app;
GRANT SELECT, INSERT, UPDATE ON search_scope_policies, ops_jobs, monitor_runs, isolation_alerts TO dir_app;
GRANT USAGE, SELECT ON SEQUENCE search_scope_policies_policy_id_seq, ops_jobs_job_id_seq,
    monitor_runs_run_id_seq, isolation_alerts_alert_id_seq TO dir_app;
