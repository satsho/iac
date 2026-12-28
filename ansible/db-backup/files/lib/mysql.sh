# shellcheck shell=bash
# MySQL: フル=mysqldump、ログ=バイナリログ

# DBには専用アカウントでつなぐ(名前は mysql.cnf にある。専用のOSユーザーだけが、ソケット経由でなれる)。
# バイナリログのファイルは、mysqlグループの読み取り権限で読む。
MYSQL_CNF=/etc/db-backup/mysql.cnf

mysql_query() {
  mysql --defaults-extra-file="$MYSQL_CNF" -NB -e "$1"
}

mysql_backup_full() {
  take_full
}

mysql_dump_full() {
  local out=$1 pos
  # --single-transaction: 取り始めた瞬間の中身をそろえて取る(InnoDB。更新は止めない)
  # --source-data=2: その瞬間のバイナリログの位置を書く。復元では、ここから先のログを適用する。
  #   位置を読む一瞬だけ全体をロックする。長いクエリに待たされて更新を止め続けないよう、
  #   lock_wait_timeout秒であきらめて失敗にする
  # --hex-blob, --max-allowed-packet: バイナリや大きい値を壊さず、途中で止まらずに取る
  mysqldump --defaults-extra-file="$MYSQL_CNF" --init-command='SET SESSION lock_wait_timeout=60' \
    --all-databases --single-transaction --source-data=2 --routines --events --triggers \
    --hex-blob --max-allowed-packet=1G --flush-privileges |
    zstd -q -T0 -3 -o "$out/full.sql.zst"

  pos=$(sed -nE "/^-- CHANGE REPLICATION SOURCE TO/{s/.*SOURCE_LOG_FILE='([^']+)', SOURCE_LOG_POS=([0-9]+).*/\1 \2/p;q}" \
    < <(zstd -qdc "$out/full.sql.zst" 2>/dev/null || true))
  [[ $pos =~ ^[^\ ]+\ [0-9]+$ ]] || fail "the binary log position is not in the dump"
  {
    echo "host=$BACKUP_HOST"
    echo "server_uuid=$(mysql_query 'SELECT @@server_uuid')"
    echo "version=$(mysql_query 'SELECT @@version')"
    echo "binlog_file=${pos% *}"
    echo "binlog_pos=${pos#* }"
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
    mysql_query 'CALL mysql.db_backup_rotate_log()'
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
