-- バックアップ用アカウント。同じ名前のOSユーザーがソケットで接続したときだけ使える(パスワード無し)。
-- 読む権限だけを付ける。権限を変えたら vars/rhel10.yml の mysql_backup_expected_grants も直す

-- バイナリログの切り替えに要るRELOAD権限は、バイナリログを全部消す RESET BINARY LOGS も許してしまう。
-- 権限は渡さず、切り替えだけをする手続きを呼ばせる
DROP PROCEDURE IF EXISTS mysql.db_backup_rotate_log;
CREATE DEFINER='root'@'localhost' PROCEDURE mysql.db_backup_rotate_log() SQL SECURITY DEFINER FLUSH BINARY LOGS;

CREATE USER IF NOT EXISTS 'db_backup'@'localhost' IDENTIFIED WITH auth_socket;
ALTER USER 'db_backup'@'localhost' IDENTIFIED WITH auth_socket;
REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'db_backup'@'localhost';
GRANT SELECT, SHOW VIEW, TRIGGER, EVENT, PROCESS, REPLICATION CLIENT ON *.* TO 'db_backup'@'localhost';
GRANT FLUSH_TABLES ON *.* TO 'db_backup'@'localhost';
GRANT EXECUTE ON PROCEDURE mysql.db_backup_rotate_log TO 'db_backup'@'localhost';
