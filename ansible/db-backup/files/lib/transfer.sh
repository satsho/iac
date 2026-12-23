# shellcheck shell=bash
# S3への転送
#
#   s3://<bucket>/<prefix>/full/<engine>/<host>/<取得時刻>/...
#   s3://<bucket>/<prefix>/log/<engine>/<host>/<系列ID>/...
#
# 送信済みの印(.sent)はローカルに置く。印の無いものは次回の実行で送り直す。
# 必要なS3の権限は s3:PutObject だけ(一覧も削除もしない)。

s3_upload_dir() {
  local -a opts=(--recursive --only-show-errors)
  if [[ -n $S3_STORAGE_CLASS ]]; then opts+=(--storage-class "$S3_STORAGE_CLASS"); fi
  if [[ -n $S3_KMS_KEY_ID ]]; then opts+=(--sse aws:kms --sse-kms-key-id "$S3_KMS_KEY_ID"); fi
  with_retry aws s3 cp "$1" "$2" "${opts[@]}" "${@:3}"
}

s3_url() {
  echo "s3://$S3_BUCKET/${S3_PREFIX:+$S3_PREFIX/}$1/$ENGINE/$BACKUP_HOST"
}

transfer_full() {
  local id dir url sent=0
  for id in $(list_fulls); do
    dir="$FULL_DIR/$id"
    [[ -e $dir/.sent ]] && continue
    url="$(s3_url full)/$id"
    # SHA256SUMSは最後に送る。S3側にこれがあれば、そのフルは全ファイルそろっている
    s3_upload_dir "$dir" "$url" --exclude SHA256SUMS
    s3_upload_dir "$dir" "$url" --exclude '*' --include SHA256SUMS
    touch "$dir/.sent"
    sent=$((sent + 1))
    log INFO - "id=$id url=$url"
  done
  [[ $sent -gt 0 ]] || log INFO - "nothing to send"
}

transfer_log() {
  local series name staging sent=0
  local -a unsent
  staging="${ENGINE_DIR:?}/.staging"
  # shellcheck disable=SC2044  # 名前は数字かUUIDだけ
  for series in $(find "$LOGS_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%f\n'); do
    mkdir -p "$LOGS_DIR/$series/.sent"
    mapfile -t unsent < <(comm -23 \
      <(find "$LOGS_DIR/$series" -maxdepth 1 -type f ! -name '.*' -printf '%f\n' | sort) \
      <(find "$LOGS_DIR/$series/.sent" -type f -printf '%f\n' | sort))
    [[ ${#unsent[@]} -gt 0 ]] || continue

    # 未送信分だけをハードリンクで集めて、1回のaws CLIでまとめて送る
    rm -rf "${staging:?}"
    mkdir "$staging"
    for name in "${unsent[@]}"; do ln "$LOGS_DIR/$series/$name" "$staging/"; done
    s3_upload_dir "$staging" "$(s3_url log)/$series"
    for name in "${unsent[@]}"; do touch "$LOGS_DIR/$series/.sent/$name"; done
    rm -rf "${staging:?}"
    sent=$((sent + ${#unsent[@]}))
  done
  log INFO - "sent=$sent"
}
