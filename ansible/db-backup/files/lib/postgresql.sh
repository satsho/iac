# shellcheck shell=bash
# PostgreSQL: フル=pg_basebackup、ログ=WAL
#
# DBには専用ロール($DB_USER) でつなぐ(スーパーユーザーではない。
# 同じ名前のOSユーザーだけが、ソケット経由でなれる)。
#
# WALは2段階で保管する。
#   incoming/ PostgreSQLが書ける受け取り口。archive_command(pg-archive-wal)がここに書く
#   log/      PostgreSQLは読むだけの保管庫。5分おきのジョブが incoming/ から移す
# PostgreSQLが乗っ取られても、保管庫に入ったWALとフルは改変も削除もできない。

INCOMING_DIR="${ENGINE_DIR:?}/incoming"

pg_query() {
  psql -XAtq -v ON_ERROR_STOP=1 -U "$DB_USER" -p "$PG_PORT" -d postgres -c "$1"
}

postgresql_backup_full() {
  take_full
}

postgresql_dump_full() {
  local out=$1
  pg_basebackup -U "$DB_USER" -p "$PG_PORT" -D "$out" --format=tar --wal-method=stream \
    --compress="$PG_COMPRESS" --checkpoint=fast --no-password --label="db-backup"
  # client-zstdではpg_wal.tarだけ圧縮されないので、ここで圧縮する
  if [[ -f $out/pg_wal.tar ]]; then zstd -q --rm "$out/pg_wal.tar"; fi
  {
    echo "host=$BACKUP_HOST"
    echo "system_identifier=$(pg_query 'SELECT system_identifier FROM pg_control_system()')"
    echo "version=$(pg_query 'SHOW server_version')"
  } >"$out/backup.info"
}

postgresql_backup_log() {
  # 前回の切り替え以降に書き込みが無ければ、pg_switch_wal()は何もしない
  pg_query 'SELECT pg_switch_wal()' >/dev/null

  # この時点で書き出し待ちのWALが、すべて incoming/ に入るまで待つ
  local pending remaining deadline=$((SECONDS + PG_ARCHIVE_WAIT))
  pending=$(pg_query "SELECT coalesce(array_agg(name), '{}') FROM pg_ls_archive_statusdir() WHERE name LIKE '%.ready'")
  while :; do
    remaining=$(pg_query "SELECT count(*) FROM pg_ls_archive_statusdir() WHERE name = ANY('$pending'::text[])")
    [[ $remaining -eq 0 ]] && break
    if ((SECONDS >= deadline)); then
      pg_query 'SELECT * FROM pg_stat_archiver' >&2
      fail "$remaining WAL file(s) not archived within ${PG_ARCHIVE_WAIT}s (see the PostgreSQL log)"
    fi
    sleep 1
  done
}

# incoming/ のWALを log/ へ移す。DBが止まっていても動く。
# ファイル名は <system identifier>_<WAL名>.zst
postgresql_seal_log() {
  local list file series name dest tmp sealed=0
  list=$(find "$INCOMING_DIR" -mindepth 1 -maxdepth 1 -name '*.zst' ! -name '.*' -printf '%f\n' | sort)
  for file in $list; do
    [[ $file =~ ^[0-9]{1,20}_[0-9A-F]{8}[0-9A-Za-z.]*\.zst$ ]] || fail "unexpected file in $INCOMING_DIR: $file"
    series=${file%%_*}
    name=${file#*_}
    dest="$LOGS_DIR/$series"
    tmp="$dest/.$name.tmp"
    mkdir -p "$dest"
    # incoming/ はPostgreSQL側が細工できる。リンクはたどらず、中身を確かめるまで誰にも読ませない
    rm -f "${tmp:?}"
    (umask 077 && dd if="$INCOMING_DIR/$file" iflag=nofollow,nonblock bs=1M status=none >"$tmp")
    zstd -tq <"$tmp"
    if [[ -e $dest/$name ]]; then
      # 書き出し直後にDBが落ちると、同じWALがもう一度来る。中身が違うときだけ失敗にする
      cmp <(zstd -dqc <"$dest/$name") <(zstd -dqc <"$tmp") ||
        fail "$series/$name was already backed up with different content"
      rm -f "${tmp:?}"
    else
      chmod 0640 "$tmp"
      sync "$tmp"
      mv "$tmp" "$dest/$name"
      sync "$dest"
      sealed=$((sealed + 1))
    fi
    rm -f "${INCOMING_DIR:?}/${file:?}"
  done
  log INFO - "sealed=$sealed"
}
