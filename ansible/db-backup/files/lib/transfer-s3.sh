# shellcheck shell=bash
# 転送: S3互換のオブジェクトストレージ(s3://<bucket>/<転送先のパス>/)
# 必要な権限は書き込み(s3:PutObject)だけ。一覧も削除もしない。

send_dir() {
  with_retry aws s3 cp "$1" "s3://$S3_BUCKET/$2" --recursive --only-show-errors
}
