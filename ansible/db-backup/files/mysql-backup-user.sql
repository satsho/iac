-- バックアップ用アカウント。同じ名前のOSユーザーがソケットで接続したときだけ使える(パスワード無し)
CREATE USER IF NOT EXISTS 'db_backup'@'localhost' IDENTIFIED WITH auth_socket;
ALTER USER 'db_backup'@'localhost' IDENTIFIED WITH auth_socket;
GRANT BACKUP_ADMIN, PROCESS, RELOAD, LOCK TABLES, REPLICATION CLIENT ON *.* TO 'db_backup'@'localhost';
GRANT SELECT ON performance_schema.log_status TO 'db_backup'@'localhost';
GRANT SELECT ON performance_schema.keyring_component_status TO 'db_backup'@'localhost';
GRANT SELECT ON performance_schema.replication_group_members TO 'db_backup'@'localhost';
