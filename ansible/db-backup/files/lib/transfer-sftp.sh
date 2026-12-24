# shellcheck shell=bash
# 転送: SFTPサーバー(<SFTP_PATH>/<転送先のパス>/)
# 送信中のファイルは .<名前>.part とし、送り終えてから名前を変える。正しい名前のファイルは必ず完成している。

send_dir() {
  local src=$1 base="${SFTP_PATH:+${SFTP_PATH%/}/}" path='' part name batch rc=0
  local -a parts
  batch=$(mktemp)
  IFS=/ read -ra parts <<<"$2"
  {
    # 先頭の - は、失敗しても続ける印(既にあるディレクトリ)
    for part in "${parts[@]}"; do
      path+="${path:+/}$part"
      echo "-mkdir \"$base$path\""
    done
    for name in $(find "$src" -maxdepth 1 -type f -printf '%f\n' | sort); do
      echo "put \"$src/$name\" \"$base$path/.$name.part\""
      echo "rename \"$base$path/.$name.part\" \"$base$path/$name\""
    done
  } >"$batch"
  with_retry sftp -b "$batch" -f -P "$SFTP_PORT" -i "/etc/db-backup/sftp-key-$ENGINE" \
    -o BatchMode=yes -o IdentitiesOnly=yes -o ConnectTimeout=30 -o ServerAliveInterval=15 \
    -o StrictHostKeyChecking=yes -o UserKnownHostsFile="/etc/db-backup/sftp-known-hosts-$ENGINE" \
    "$SFTP_USER@$SFTP_HOST" || rc=$?
  rm -f "${batch:?}"
  return "$rc"
}
