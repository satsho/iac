-- バックアップ用ロール。必要な権限だけを付ける
BEGIN;
CREATE ROLE db_backup LOGIN REPLICATION;
GRANT pg_monitor TO db_backup;
GRANT EXECUTE ON FUNCTION pg_switch_wal() TO db_backup;
COMMIT;
