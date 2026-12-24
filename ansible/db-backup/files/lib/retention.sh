# shellcheck shell=bash
# 専用領域の世代整理。転送先の古い分は転送先で消すので、触らない。
#
# 「過去RETENTION_DAYS日の好きな時点に戻せる」ことを守る。3日前の時点に戻すには、
# それより前に取ったフルが1つ要るので、フルは「期限より古いもののうち最新」までを残す
# (日次なら手元に3〜4世代)。ログは、残したフルのうち一番古いものより後の分を残す。
# 転送するなら、送れていないものは期限を過ぎても消さない。

retention() {
  local cutoff id base='' oldest removed_full=0 removed_log=0 path name
  remove_partials
  # 途中で止まったWALの移動の書きかけ
  find "$LOGS_DIR" -mindepth 2 -maxdepth 2 -type f -name '.*.tmp' -mmin +60 -delete
  cutoff=$(date -u -d "$RETENTION_DAYS days ago" +%Y%m%dT%H%M%SZ)

  for id in $(list_fulls); do
    if [[ $id < $cutoff ]]; then base=$id; fi
  done
  if [[ -n $base ]]; then
    for id in $(list_fulls); do
      [[ $id < $base ]] || continue
      if [[ $TRANSFER_METHOD == none || -e $FULL_DIR/$id/.sent ]]; then
        rm -rf "${FULL_DIR:?}/${id:?}"
        removed_full=$((removed_full + 1))
      else
        log WARN - "keep expired full $id: not transferred yet"
      fi
    done
  fi

  oldest=$(list_fulls | head -n 1)
  if [[ -n $oldest ]]; then
    # 20261223T031000Z → 2026-12-23T03:10:00Z
    oldest=$(sed -E 's/(....)(..)(..)T(..)(..)(..)Z/\1-\2-\3T\4:\5:\6Z/' <<<"$oldest")
    # *.history(PostgreSQLのタイムラインの履歴)は小さく、復元で要るので消さない
    while IFS= read -r -d '' path; do
      name=${path##*/}
      [[ $TRANSFER_METHOD == none || -e ${path%/*}/.sent/$name ]] || continue
      rm -f "$path" "${path%/*}/.sent/$name"
      removed_log=$((removed_log + 1))
    done < <(find "$LOGS_DIR" -mindepth 2 -maxdepth 2 -type f ! -name '.*' ! -name '*.history.zst' \
      ! -newermt "$oldest" -print0)
  fi
  log INFO - "removed_full=$removed_full removed_log=$removed_log kept_full=$(list_fulls | wc -l)"
}
