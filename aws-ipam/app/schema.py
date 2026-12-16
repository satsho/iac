"""DB スキーマの自動移行。web と collector の起動時に毎回呼ぶ（何度実行しても同じ結果になる）"""

MIGRATIONS = """
-- v2: 複数アカウント対応
ALTER TABLE subnets ADD COLUMN IF NOT EXISTS account_id   TEXT NOT NULL DEFAULT '';
ALTER TABLE subnets ADD COLUMN IF NOT EXISTS account_name TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS subnets_account_idx ON subnets (account_id, snapshot_id);

-- 収集 1 回ごと・アカウントごとの成否。画面は「アカウントごとの最新の成功」を表示する
CREATE TABLE IF NOT EXISTS snapshot_accounts (
    snapshot_id  BIGINT NOT NULL REFERENCES snapshots(id) ON DELETE CASCADE,
    account_id   TEXT   NOT NULL,
    account_name TEXT   NOT NULL,
    status       TEXT   NOT NULL,       -- ok / error
    message      TEXT,
    PRIMARY KEY (snapshot_id, account_id)
);

-- Grafana 用の読み取りユーザーがいれば、新しいテーブルも読めるようにする
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'grafana') THEN
        GRANT SELECT ON snapshot_accounts TO grafana;
    END IF;
END $$;
"""


def ensure_schema(conn):
    with conn.transaction():
        conn.execute("SELECT pg_advisory_xact_lock(4242)")   # web と collector が同時に移行しないように
        conn.execute(MIGRATIONS)
