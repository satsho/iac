# MySQLの復元手順

コマンドはすべて **rootのbash**(`sudo -i`)で、上から順に実行する。変数を引き継ぐので、
1つの手順は最後まで同じシェルで行う。

フルは `mysqldump` で取ったSQL。**空のMySQLに流し込んでから、フルより後のバイナリログを適用する。**
流し込む時間は、データの大きさに応じて長くなる。訓練で一度計っておく。

`full.xbstream.zst` が入っているフルは、XtraBackupで取っていた前の版のもの。この手順では戻せない。
[前の版の手順](https://github.com/satsho/iac/blob/5a041ef/ansible/db-backup/RESTORE-mysql.md)を使う。

## シナリオ: 何が起きたら、どれを使うか

| # | 起きたこと | 戻す時点 | 使う手順 | 失うデータ |
|---|---|---|---|---|
| 1 | DBのディスク故障・データ破損(専用領域は無事) | 最新 | [M1](#m1-フルとログを準備する)→[M2](#m2-空のmysqlを作ってフルを入れる)→[M3](#m3-バイナリログを最新まで適用する) | 旧ディスクが読めれば無し。読めなければ最大約5分 |
| 2 | 全体に影響する誤操作(`DROP DATABASE`、壊れたリリースなど) | 誤操作の直前 | M1→M2→[M4](#m4-指定した時刻まで適用する) | 誤操作より後の更新すべて |
| 3 | 一部の表だけの誤操作(`WHERE`忘れなど) | 誤操作の直前(その表だけ) | [M5](#m5-別インスタンスに戻して表だけ取り出す) | 無し(本番は止めない) |
| 4 | サーバーごと喪失・専用領域も故障・ランサムウェア | 最新、または指定時刻 | 新サーバーで`mysql.yml` → [転送先から取り寄せる](#転送先から取り寄せる) → 1か2 | 最大約5分 + 転送できていなかった分 |
| 5 | 手元に無い古い時点(3日より前)が必要 | 転送先に残っている期間の指定時刻 | [転送先から取り寄せる](#転送先から取り寄せる) → 2か3 | 2か3と同じ |
| 6 | 復元訓練(月1回を推奨) | 任意 | M5 を本番以外で。所要時間を記録する | 無し |

迷ったら3を選ぶ。本番に触らずに中身を確かめられ、そのあとで2に進んでもよい。

## 始める前に

1. アプリを止める(シナリオ3・6は不要)。復元中に書き込まれたデータは失われる。
2. バックアップのtimerを止める。DBがまだ動いているなら、直前までのログを取り切っておく
   (`db-backup` が失敗しても、DBが壊れているなら先へ進んでよい)。

   ```bash
   systemctl stop db-backup-full@mysql.timer db-backup-log@mysql.timer
   db-backup mysql log
   ```

3. 空き容量を見る。元のデータディレクトリを消さずに横へ退避するので、DBと同じ大きさの空きが要る。

   ```bash
   df -h /var/lib /backup
   ```

## 転送先から取り寄せる

シナリオ4・5だけ。転送先を**読める**認証情報を使う(バックアップ用のものは、書き込みだけにしてあることがある)。
`/backup` 以下の通常の世代管理の対象にならないよう、別の場所に置く。

```bash
DBHOST=my01                                 # バックアップを取ったホスト(inventoryの名前)
SRC=/backup/restore
install -d -m 0700 $SRC                     # 取り寄せている間、他のユーザーに見せない
mkdir -p $SRC/mysql/full $SRC/mysql/log
```

**S3互換のオブジェクトストレージのとき**

```bash
aws configure                               # 復元用のキーを入れる
export AWS_ENDPOINT_URL=https://<接続先> AWS_DEFAULT_REGION=<リージョン>
export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
REMOTE=s3://<バケット>/db-backup
aws s3 ls $REMOTE/full/mysql/$DBHOST/   # 使うフルのIDを選ぶ(UTC)
```

```bash
ID=20261223T040433Z                         # 選んだID
aws s3 cp --recursive --only-show-errors $REMOTE/full/mysql/$DBHOST/$ID $SRC/mysql/full/$ID
SERIES=$(sed -n 's/^server_uuid=//p' $SRC/mysql/full/$ID/backup.info)
aws s3 cp --recursive --only-show-errors $REMOTE/log/mysql/$DBHOST/$SERIES $SRC/mysql/log/$SERIES
```

**SFTPのとき**

```bash
SFTP="sftp -P 22 -i <復元用の秘密鍵>"
HOST=<ユーザー>@<接続先>
REMOTE=<送り先のディレクトリ>/db-backup
$SFTP $HOST <<< "ls -1 $REMOTE/full/mysql/$DBHOST"   # 使うフルのIDを選ぶ(UTC)
```

```bash
ID=20261223T040433Z                         # 選んだID
$SFTP -r $HOST:$REMOTE/full/mysql/$DBHOST/$ID $SRC/mysql/full/
SERIES=$(sed -n 's/^server_uuid=//p' $SRC/mysql/full/$ID/backup.info)
$SFTP -r $HOST:$REMOTE/log/mysql/$DBHOST/$SERIES $SRC/mysql/log/
```

**どちらでも、最後に権限を直す**

```bash
chgrp -R mysql $SRC/mysql && chmod -R g+rX,o= $SRC/mysql
chmod 0755 $SRC
```

以降の手順の `SRC=/backup` を `SRC=/backup/restore` に読み替える。
復元が終わったら `/backup/restore` は消してよい。

- `SHA256SUMS` が転送先に無いフルは、転送の途中のもの。使わない。

---

## M0. 変数を決める

```bash
SRC=/backup                                 # 転送先から取り寄せたときは /backup/restore
ls $SRC/mysql/full                          # フルの一覧(UTC)
```

最新まで戻すなら一番新しいフル、時刻を指定して戻すなら**その時刻より前**で一番新しいフルを選ぶ。

```bash
ID=20261223T040436Z                         # 選んだID
FULL=$SRC/mysql/full/$ID
BINLOG=$SRC/mysql/log/$(sed -n 's/^server_uuid=//p' $FULL/backup.info)
FILE=$(sed -n 's/^binlog_file=//p' $FULL/backup.info)
POS=$(sed -n 's/^binlog_pos=//p' $FULL/backup.info)
WORK=/var/lib/mysql-restore
SERVICE=mysqld
CONFD=/etc/my.cnf.d
MYSQLD=/usr/libexec/mysqld
unset MYSQL_PWD
echo "$FILE $POS"                           # ログはここから適用する
(cd $FULL && sha256sum -c SHA256SUMS)       # 全部OKになること
```

`/root/.my.cnf` にMySQLのパスワードを書いているなら、終わるまで別の名前に変えておく(空のMySQLに接続できなくなる)。

## M1. フルとログを準備する

本番がまだ動いていても実行できる。フルより後のバイナリログを展開する。

```bash
mkdir -m 0700 $WORK $WORK/binlog
for f in $BINLOG/binlog.[0-9]*.zst; do
  name=$(basename $f .zst)
  if [[ ! $name < $FILE ]]; then zstd -dqf $f -o $WORK/binlog/$name; fi
done
ls $WORK/binlog                             # 先頭が $FILE になること
```

## M2. 空のMySQLを作ってフルを入れる

適用が終わるまで、ネットワークからも、root以外のユーザーからも、つなげない状態で起動する。

```bash
systemctl stop $SERVICE
mv /var/lib/mysql /var/lib/mysql.broken     # 消さずに残す
install -d -o mysql -g mysql -m 0700 /var/lib/mysql
if command -v restorecon >/dev/null; then restorecon -R /var/lib/mysql; fi
cat > $CONFD/zz-restore.cnf <<'EOF'
[mysqld]
skip_networking = ON
mysqlx = OFF
event_scheduler = OFF
max_allowed_packet = 1G
plugin-load-add = auth_socket.so
EOF
systemctl start $SERVICE                    # 空のデータディレクトリが作られる
```

フルを流し込む。ユーザーとパスワードも、フルを取ったときのものに戻る。

```bash
set -o pipefail
zstd -dc $FULL/full.sql.zst | mysql -uroot --max-allowed-packet=1G --init-command='SET SESSION sql_log_bin=0' && echo OK
```

`OK` と出ること。エラーで止まったら先へ進まず、原因を直して、`/var/lib/mysql` を作り直すところからやり直す。

**rootにパスワードを付けているDBだけ:** ここから先はパスワードが要る。フルを取ったときのものを入れる。

```bash
read -rsp 'MySQLのrootのパスワード: ' MYSQL_PWD; export MYSQL_PWD
```

## M3. バイナリログを最新まで適用する

旧ディスクが読めるなら、まだバックアップされていなかった最後のログも使う(読めなければ飛ばす)。

```bash
for f in /var/lib/mysql.broken/binlog.[0-9]*; do
  name=$(basename $f)
  if [[ ! $name < $FILE && ! -e $WORK/binlog/$name ]]; then cp $f $WORK/binlog/; fi
done
```

```bash
set -o pipefail
mysqlbinlog --start-position=$POS $WORK/binlog/binlog.* | mysql -uroot --max-allowed-packet=1G && echo OK
```

→ [M6](#m6-後始末)へ

## M4. 指定した時刻まで適用する

`--stop-datetime` は**サーバーのタイムゾーン**で書く。その時刻ちょうどのイベントは適用されない。

```bash
TARGET='2026-12-23 13:05:00'                # 誤操作の直前
set -o pipefail
mysqlbinlog --start-position=$POS --stop-datetime="$TARGET" $WORK/binlog/binlog.* | mysql -uroot --max-allowed-packet=1G && echo OK
```

同じ秒に正しい更新と誤操作が混ざるときは、位置で指定する。次のコマンドで誤操作の直前の
`# at <位置>` を探し、そのファイルまでを渡して `--stop-position=<位置>` を付ける
(`--stop-position` は最後のファイルに効く)。

```bash
mysqlbinlog -v --base64-output=decode-rows $WORK/binlog/<ファイル名> | less
```

時刻がずれていたら、`unset MYSQL_PWD; systemctl stop $SERVICE; rm -rf /var/lib/mysql` のあと、M2の `install` の行からやり直す(適用したログは
取り消せない)。元のデータは `/var/lib/mysql.broken` に残っている。

→ [M6](#m6-後始末)へ

## M5. 別インスタンスに戻して表だけ取り出す

M0とM1を行ってから。本番は止めない。空のMySQLをもう1つ、ソケットだけで起動し、フルとログを入れる。

```bash
TARGET='2026-12-23 13:05:00'
chown mysql:mysql $WORK
runuser -u mysql -- $MYSQLD --no-defaults --initialize-insecure --datadir=$WORK/data --log-error=$WORK/restore.err
runuser -u mysql -- $MYSQLD --no-defaults --datadir=$WORK/data --socket=$WORK/restore.sock \
  --pid-file=$WORK/restore.pid --log-error=$WORK/restore.err --skip-networking --mysqlx=OFF --skip-log-bin \
  --event-scheduler=OFF --max-allowed-packet=1G --plugin-load-add=auth_socket.so &
until mysqladmin -uroot --socket=$WORK/restore.sock ping 2>/dev/null; do sleep 1; done
set -o pipefail
zstd -dc $FULL/full.sql.zst | mysql -uroot --socket=$WORK/restore.sock --max-allowed-packet=1G && echo OK
```

**rootにパスワードを付けているDBだけ:** ここから先はパスワードが要る。

```bash
read -rsp 'MySQLのrootのパスワード: ' MYSQL_PWD; export MYSQL_PWD
```

```bash
mysqlbinlog --start-position=$POS --stop-datetime="$TARGET" $WORK/binlog/binlog.* | mysql -uroot --socket=$WORK/restore.sock --max-allowed-packet=1G && echo OK
```

どちらも `OK` が出ること。フルを取った時点の表でよければ、最後のログの適用は飛ばしてよい。

表を取り出して、本番に**別のデータベース**で入れる。中身を見比べてから、必要な行だけ本番の表に戻す。

```bash
DB=appdb TABLE=orders                       # 戻したいデータベースと表
mysql -uroot -e 'CREATE DATABASE rescue'
mysqldump -uroot --socket=$WORK/restore.sock --single-transaction --set-gtid-purged=OFF $DB $TABLE | mysql -uroot rescue
```

例: 消えた行だけ戻す: `INSERT INTO appdb.orders SELECT r.* FROM rescue.orders r LEFT JOIN appdb.orders o USING (id) WHERE o.id IS NULL;`

終わったら片付ける。

```bash
mysqladmin -uroot --socket=$WORK/restore.sock shutdown
wait
rm -rf /var/lib/mysql-restore
```

## M6. 後始末

データを確かめてから、ネットワークを戻す。復元するとバイナリログの系列が新しくなるので、
**すぐに新しいフルを取って**からtimerを戻す。

```bash
rm $CONFD/zz-restore.cnf
chmod 0755 /var/lib/mysql
systemctl restart $SERVICE
mysql -uroot -e "SELECT user, host, plugin FROM mysql.user"   # ユーザーが戻っていること
systemctl start db-backup-full@mysql.service
systemctl start db-backup-full@mysql.timer db-backup-log@mysql.timer
tail -n 20 /var/log/db-backup/db-backup.log
rm -rf /var/lib/mysql-restore
```

アプリの動作を確かめたら、`/var/lib/mysql.broken` を消す。

---

## うまくいかないとき

| 症状 | 原因と対処 |
|---|---|
| `db-backup mysql log` が `was recreated after it was backed up` で失敗する | `RESET BINARY LOGS` などで連番が1に戻った。`/backup/mysql/log/<server_uuid>` を別名に変え、`systemctl start db-backup-full@mysql` でフルを取り直す |
| フルが `Lock wait timeout exceeded` で失敗する | 位置を読むときに、長いクエリや終わっていないトランザクションを60秒待ってあきらめた。`SHOW PROCESSLIST` で相手を確かめ、`systemctl start db-backup-full@mysql` で取り直す |
| フルが `Table definition has changed` や `doesn't exist` で失敗する | 取得中に `ALTER TABLE` や `DROP TABLE` が走った。終わってから取り直す。フルの時刻と重ねない |
| フルが `references invalid table(s)` で失敗する | 元の表が無くなった、壊れたビューがある。直すか消してから取り直す |
| 復元した後、バックアップが接続できずに失敗する | 専用のDBユーザーを変える前に取ったフルを戻した。`mysql.yml` を `--tags db` で流し直す |
