# shellcheck shell=bash
# PostgreSQL: フル=pg_basebackup、ログ=WAL
#
# WALは archive_command(pg-archive-wal)が埋まるたびに専用領域へ書き出している。
# 5分おきのジョブは、書きかけのWALを切り替えて書き出させる。

pg() {
  runuser -u postgres -- "$@"
}

pg_query() {
  pg psql -XAtq -v ON_ERROR_STOP=1 -p "$PG_PORT" -d postgres -c "$1"
}

postgresql_backup_full() {
  take_full
}

postgresql_dump_full() {
  local out=$1
  chown postgres: "$out"
  pg pg_basebackup -p "$PG_PORT" -D "$out" --format=tar --wal-method=stream \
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

  # この時点で書き出し待ちのWALが、すべて専用領域に入るまで待つ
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
