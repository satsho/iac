#!/bin/bash
# collector の起動直前に実行する（ipam-collector.container の ExecStartPre）。
# /root/.aws/credentials から指定プロファイルの部分だけを抜き出し、
# コンテナのユーザー（uid 10001）だけが読めるファイルとして /run/ipam/credentials に置く。
# admin-longterm など他のプロファイルはコンテナに渡さない。
set -euo pipefail

SRC=${AWS_CREDENTIALS_SRC:-/root/.aws/credentials}
PROFILE=${AWS_SOURCE_PROFILE:-default}
DIR=/run/ipam
APP_UID=10001

install -d -m 700 -o "$APP_UID" -g "$APP_UID" "$DIR"
tmp=$(mktemp "$DIR/.credentials.XXXXXX")

if [ -r "$SRC" ]; then
  # [PROFILE] の見出しから次の見出しの手前までを取り出し、見出しを [default] にする
  awk -v p="[$PROFILE]" '
    /^\[/ { f = ($0 == p) }
    f     { print }
  ' "$SRC" | sed '1s/^\[.*\]$/[default]/' > "$tmp"
fi
# プロファイルがなくても空ファイルを置く（collector 側で「認証情報なし」としてスキップする）

chown "$APP_UID:$APP_UID" "$tmp"
chmod 600 "$tmp"
mv -f "$tmp" "$DIR/credentials"
