# shellcheck shell=bash
# 転送の共通部分。何を送るかを決める。どう送るかは transfer-<方式>.sh
#
#   <prefix>/full/<engine>/<host>/<取得時刻>/...
#   <prefix>/log/<engine>/<host>/<系列ID>/...
#
# 新しい方式を足すときは、transfer-<方式>.sh に次の関数を1つ書く。
#   send_dir <手元のディレクトリ> <転送先のパス>
#     直下のファイルをすべて送る。同じ名前があれば上書きし、1つでも送れなければ失敗を返す。
#
# 送信済みの印(.sent)は手元に置く。印の無いものは次回の実行で送り直す。

STAGING="${ENGINE_DIR:?}/.staging"

remote_path() {
  echo "${TRANSFER_PREFIX:+$TRANSFER_PREFIX/}$1/$ENGINE/$BACKUP_HOST"
}

# send_files <手元のディレクトリ> <転送先のパス> <ファイル名...>
# 送るものだけをハードリンクで集めて、まとめて送る
send_files() {
  local src=$1 dest=$2 name
  shift 2
  rm -rf "${STAGING:?}"
  mkdir "$STAGING"
  for name in "$@"; do ln "$src/$name" "$STAGING/"; done
  send_dir "$STAGING" "$dest"
  rm -rf "${STAGING:?}"
}

transfer_full() {
  local id dir dest sent=0
  local -a files
  for id in $(list_fulls); do
    dir="$FULL_DIR/$id"
    [[ -e $dir/.sent ]] && continue
    dest="$(remote_path full)/$id"
    mapfile -t files < <(find "$dir" -maxdepth 1 -type f ! -name '.*' ! -name SHA256SUMS -printf '%f\n' | sort)
    # SHA256SUMSは最後に送る。転送先にこれがあれば、そのフルは全ファイルそろっている
    send_files "$dir" "$dest" "${files[@]}"
    send_files "$dir" "$dest" SHA256SUMS
    touch "$dir/.sent"
    sent=$((sent + 1))
    log INFO - "id=$id method=$TRANSFER_METHOD dest=$dest"
  done
  [[ $sent -gt 0 ]] || log INFO - "nothing to send"
}

transfer_log() {
  local series name sent=0
  local -a unsent
  # shellcheck disable=SC2044  # 名前は数字かUUIDだけ
  for series in $(find "$LOGS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n'); do
    mkdir -p "$LOGS_DIR/$series/.sent"
    mapfile -t unsent < <(comm -23 \
      <(find "$LOGS_DIR/$series" -maxdepth 1 -type f ! -name '.*' -printf '%f\n' | sort) \
      <(find "$LOGS_DIR/$series/.sent" -type f -printf '%f\n' | sort))
    [[ ${#unsent[@]} -gt 0 ]] || continue
    send_files "$LOGS_DIR/$series" "$(remote_path log)/$series" "${unsent[@]}"
    for name in "${unsent[@]}"; do touch "$LOGS_DIR/$series/.sent/$name"; done
    sent=$((sent + ${#unsent[@]}))
  done
  log INFO - "sent=$sent"
}
