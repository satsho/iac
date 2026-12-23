# shellcheck shell=bash
# MySQL: フル=Percona XtraBackup、ログ=バイナリログ

# DBには専用アカウント db_backup でつなぐ(同じ名前のOSユーザーだけが、ソケット経由でなれる)。
# データファイルは、mysqlグループの読み取り権限で読む。
MYSQL_CNF=/etc/db-backup/mysql.cnf

mysql_query() {
  mysql --defaults-extra-file="$MYSQL_CNF" -NB -e "$1"
}

mysql_backup_full() {
  take_full
}

mysql_dump_full() {
  local out=$1
  # --extra-lsndir: バイナリログの位置などを、展開しなくても読めるように別ファイルでも残す
  # --no-version-check: Perconaのサーバーへのバージョン確認の通信をしない
  xtrabackup --defaults-extra-file="$MYSQL_CNF" --backup --stream=xbstream \
    --no-version-check --target-dir="$out" --extra-lsndir="$out" --parallel="$XTRABACKUP_PARALLEL" |
    zstd -q -T0 -3 -o "$out/full.xbstream.zst"
  {
    echo "host=$BACKUP_HOST"
    echo "server_uuid=$(mysql_query 'SELECT @@server_uuid')"
    echo "version=$(mysql_query 'SELECT @@version')"
  } >"$out/backup.info"
}

mysql_backup_log() {
  local uuid basename src dest state last logs name saved=0
  uuid=$(mysql_query 'SELECT @@server_uuid')
  basename=$(mysql_query 'SELECT @@log_bin_basename')
  # サーバーを作り直すと連番が1に戻る。上書きしないようserver_uuidごとに分ける
  dest="$LOGS_DIR/$uuid"
  state="$dest/.last-position"
  mkdir -p "$dest"

  # 前回から書き込みが無ければ切り替えない(空のログが288個/日できるのを防ぐ)
  last=$(mysql_query 'SHOW BINARY LOGS' | tail -n 1 | cut -f1,2)
  if [[ ! -f $state || $last != "$(<"$state")" ]]; then
    mysql_query 'FLUSH BINARY LOGS'
  fi
  logs=$(mysql_query 'SHOW BINARY LOGS')

  # 最後の1個は書き込み中なので対象外
  for name in $(cut -f1 <<<"$logs" | head -n -1); do
    src="$(dirname "$basename")/$name"
    if [[ -e $dest/$name.zst ]]; then
      # RESET BINARY LOGS等で連番が巻き戻ると、同じ名前で中身の違うログができる
      if [[ $src -nt $dest/$name.zst ]]; then
        fail "$name was recreated after it was backed up (binary logs reset?). See RESTORE-mysql.md"
      fi
      continue
    fi
    mysqlbinlog --no-defaults --verify-binlog-checksum "$src" >/dev/null
    zstd -q -c "$src" >"$dest/.$name.tmp"
    touch -r "$src" "$dest/.$name.tmp"
    sync "$dest/.$name.tmp"
    mv "$dest/.$name.tmp" "$dest/$name.zst"
    saved=$((saved + 1))
  done
  tail -n 1 <<<"$logs" | cut -f1,2 >"$state"
  log INFO - "saved=$saved"
}
