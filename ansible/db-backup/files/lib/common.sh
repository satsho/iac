# shellcheck shell=bash disable=SC2034
# 共通: ログ出力、エラーハンドリング、排他、事前チェック

ENGINE_DIR="${BACKUP_ROOT:?}/$ENGINE"
FULL_DIR="$ENGINE_DIR/full"
LOGS_DIR="$ENGINE_DIR/log"
MAIN_LOG="${LOG_DIR:?}/db-backup.log"
DETAIL_LOG="$LOG_DIR/$ENGINE-$JOB.detail.log"

STEP=job
LAST_RC=0
FAILED_STEPS=()

# log <INFO|WARN|ERROR> <START|SUCCESS|FAILED|SKIPPED|-> <メッセージ>
# 監視が拾う1行1イベントのログ。ファイルとjournaldの両方に出す(fd3は元の標準出力)。
log() {
  local level=$1 result=$2 msg=${3//\"/\'}
  msg=${msg//$'\n'/ }
  local line
  line="$(date +%Y-%m-%dT%H:%M:%S%:z) $level engine=$ENGINE job=$JOB step=$STEP result=$result msg=\"$msg\""
  printf '%s\n' "$line" >>"$MAIN_LOG" || true
  printf '%s\n' "$line" >&3
}

fail() {
  echo "ERROR: $*" >&2
  return 1
}

on_signal() {
  local at=$STEP
  STEP=job
  log ERROR FAILED "interrupted by signal during $at"
  exit 1
}

init_job() {
  exec 3>&1
  # フル系とログ系は並行してよい。同じ系統の二重起動だけ止める
  local kind=full
  [[ $JOB == *log ]] && kind=log
  # /run/lockは誰でも書けるOSがあり、ロックを横取りしてバックアップを止められるので使わない
  if ! exec 9>"/run/db-backup/$ENGINE-$kind.lock"; then
    log ERROR FAILED "cannot open the lock file in /run/db-backup"
    exit 1
  fi
  if ! flock -n 9; then
    log WARN SKIPPED "another $kind job is running"
    exit 0
  fi
  # systemdのタイムアウトや停止で殺されたときも、失敗としてログに残す
  trap on_signal TERM INT HUP
  JOB_STARTED=$SECONDS
  log INFO START ""
}

# run_step <ステップ名> <関数>
# 関数をset -e付きのサブシェルで動かし、結果をログに出す。失敗しても呼び出し元は止めない。
# 注意: `run_step ... || x` や `if run_step ...` と書くと関数内のset -eが無効になるので、
#       結果は LAST_RC で見ること。
run_step() {
  STEP=$1
  local func=$2 started=$SECONDS offset=0
  [[ -f $DETAIL_LOG ]] && offset=$(stat -c %s "$DETAIL_LOG")
  echo "=== $(date +%Y-%m-%dT%H:%M:%S%:z) $STEP" >>"$DETAIL_LOG"
  set +e
  (
    set -Eeuo pipefail
    trap 'echo "ERROR: rc=$? at ${BASH_SOURCE[0]##*/}:$LINENO: $BASH_COMMAND" >&2' ERR
    "$func"
  ) >>"$DETAIL_LOG" 2>&1
  LAST_RC=$?
  set -e
  if [[ $LAST_RC -eq 0 ]]; then
    log INFO SUCCESS "duration=$((SECONDS - started))s"
  else
    FAILED_STEPS+=("$STEP")
    local reason
    reason=$(tail -c "+$((offset + 1))" "$DETAIL_LOG" | grep -v '^===' | tail -n 5 | cut -c1-300 | paste -sd'|' || true)
    log ERROR FAILED "rc=$LAST_RC duration=$((SECONDS - started))s detail=$DETAIL_LOG reason=$reason"
  fi
  STEP=job
}

finish_job() {
  local duration=$((SECONDS - JOB_STARTED))
  if [[ ${#FAILED_STEPS[@]} -eq 0 ]]; then
    log INFO SUCCESS "duration=${duration}s"
    exit 0
  fi
  log ERROR FAILED "duration=${duration}s failed_steps=$(IFS=,; echo "${FAILED_STEPS[*]}")"
  exit 1
}

# 一時的な失敗(ネットワーク等)のための再試行。外部コマンド専用(関数だとset -eが効かない)
with_retry() {
  local n rc=0
  for ((n = 1; n <= RETRY_COUNT; n++)); do
    rc=0
    "$@" || rc=$?
    [[ $rc -eq 0 ]] && return 0
    echo "attempt $n/$RETRY_COUNT failed (rc=$rc): $1 $2 $3" >&2
    [[ $n -lt $RETRY_COUNT ]] && sleep $((RETRY_WAIT * n))
  done
  return "$rc"
}

preflight() {
  # 専用領域が外れたまま、OSのディスクに書き込むのを防ぐ
  mountpoint -q "$BACKUP_ROOT" || fail "$BACKUP_ROOT is not mounted"
  [[ -d $FULL_DIR && -d $LOGS_DIR ]] || fail "$FULL_DIR or $LOGS_DIR does not exist"
  [[ -n $S3_BUCKET ]] || fail "S3_BUCKET is empty"
  check_ownership
}

# バックアップの置き場に、専用ユーザー以外が所有する・書けるものがあれば、いじられた疑いで失敗にする。
# (PostgreSQLの受け取り口 incoming/ だけは、postgresが書くので対象外)
check_ownership() {
  local bad
  bad=$(find "$BACKUP_ROOT" -maxdepth 0 \( ! -user root -o -perm /022 \)
    find "$ENGINE_DIR" -maxdepth 0 \( ! -user "$BACKUP_USER" -o -perm /022 \)
    find "$FULL_DIR" "$LOGS_DIR" -ignore_readdir_race \( ! -user "$BACKUP_USER" -o -perm /022 \))
  [[ -z $bad ]] || fail "not owned by $BACKUP_USER or writable by others: $(head -n 3 <<<"$bad" | paste -sd' ')"
}

# 前回のフルの1.2倍の空きが無ければ取得しない。
# 専用領域を使い切ると、同じ領域に置くログのバックアップまで止まるため。
check_free_space() {
  local last need avail
  last=$(list_fulls | tail -n 1)
  [[ -n $last ]] || return 0
  need=$(($(du -sB1 "$FULL_DIR/$last" | cut -f1) * 12 / 10))
  avail=$(df -B1 --output=avail "$BACKUP_ROOT" | tail -n 1)
  ((avail > need)) || fail "not enough space on $BACKUP_ROOT: need=$need avail=$avail"
}

# 完成したフルのID(UTCの取得開始時刻)を古い順に出す。取得中・失敗分(*.partial)は含まない
list_fulls() {
  find "$FULL_DIR" -mindepth 1 -maxdepth 1 -type d -name '????????T??????Z' -printf '%f\n' | sort
}

# 失敗したフルの書きかけを消す(専用領域を占有し続けないように)
remove_partials() {
  rm -rf "${FULL_DIR:?}"/*.partial
}

# フル取得の共通の流れ。<engine>_dump_full <出力先> が中身を作る
take_full() {
  local id partial
  id=$(date -u +%Y%m%dT%H%M%SZ)
  partial="$FULL_DIR/$id.partial"
  remove_partials
  check_free_space
  mkdir "$partial"

  "${ENGINE}_dump_full" "$partial"

  # DBの設定ファイルも一緒に残す(データディレクトリの外にあるとフルに含まれない)
  local -a conf=()
  local path
  for path in $CONFIG_PATHS; do
    if [[ -e $path ]]; then conf+=("${path#/}"); fi
  done
  if [[ ${#conf[@]} -gt 0 ]]; then
    tar -C / --zstd -cf "$partial/config.tar.zst" "${conf[@]}"
  fi

  find "$partial" -name '*.zst' -print0 | xargs -0 -r zstd -tq
  # shellcheck disable=SC2094  # SHA256SUMS自身は対象から外している
  (cd "$partial" && find . -type f ! -name SHA256SUMS -printf '%P\0' | sort -z | xargs -0 sha256sum >SHA256SUMS)
  # 復元のとき、DBのグループが読めるようにする(グループは親フォルダから引き継ぐ)
  find "$partial" -type f -exec chmod 0640 {} +
  sync -f "$partial"
  mv "$partial" "$FULL_DIR/$id"
  log INFO - "id=$id bytes=$(du -sB1 "$FULL_DIR/$id" | cut -f1)"
}
