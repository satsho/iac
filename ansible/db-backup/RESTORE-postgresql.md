# PostgreSQLの復元手順

コマンドはすべて **rootのbash**(`sudo -i`)で、上から順に実行する。変数を引き継ぐので、
1つの手順は最後まで同じシェルで行う。

## シナリオ: 何が起きたら、どれを使うか

| # | 起きたこと | 戻す時点 | 使う手順 | 失うデータ |
|---|---|---|---|---|
| 1 | DBのディスク故障・データ破損(専用領域は無事) | 最新 | [P1](#p1-データディレクトリを復元する)→[P2](#p2-最新まで戻す) | 旧ディスクが読めれば無し。読めなければ最大約5分 |
| 2 | 全体に影響する誤操作(`DROP DATABASE`、壊れたリリースなど) | 誤操作の直前 | P1→[P3](#p3-指定した時刻まで戻す) | 誤操作より後の更新すべて |
| 3 | 一部の表だけの誤操作(`WHERE`忘れなど) | 誤操作の直前(その表だけ) | [P4](#p4-別インスタンスに戻して表だけ取り出す) | 無し(本番は止めない) |
| 4 | サーバーごと喪失・専用領域も故障・ランサムウェア | 最新、または指定時刻 | 新サーバーで`postgresql.yml` → [転送先から取り寄せる](#転送先から取り寄せる) → 1か2 | 最大約5分 + 転送できていなかった分 |
| 5 | 手元に無い古い時点(3日より前)が必要 | 転送先に残っている期間の指定時刻 | [転送先から取り寄せる](#転送先から取り寄せる) → 2か3 | 2か3と同じ |
| 6 | 復元訓練(月1回を推奨) | 任意 | P4 を本番以外で。所要時間を記録する | 無し |

迷ったら3を選ぶ。本番に触らずに中身を確かめられ、そのあとで2に進んでもよい。

## 始める前に

1. アプリを止める(シナリオ3・6は不要)。復元中に書き込まれたデータは失われる。
2. バックアップのtimerを止める。DBがまだ動いているなら、直前までのログを取り切っておく
   (`db-backup` が失敗しても、DBが壊れているなら先へ進んでよい)。

   ```bash
   systemctl stop db-backup-full@postgresql.timer db-backup-log@postgresql.timer
   db-backup postgresql log
   ```

3. 空き容量を見る。元のデータディレクトリを消さずに横へ退避するので、DBと同じ大きさの空きが要る。

   ```bash
   df -h /var/lib /backup
   ```

## 転送先から取り寄せる

シナリオ4・5だけ。転送先を**読める**認証情報を使う(バックアップ用のものは、書き込みだけにしてあることがある)。
`/backup` 以下の通常の世代管理の対象にならないよう、別の場所に置く。

```bash
DBHOST=pg01                                 # バックアップを取ったホスト(inventoryの名前)
SRC=/backup/restore
install -d -m 0700 $SRC                     # 取り寄せている間、他のユーザーに見せない
mkdir -p $SRC/postgresql/full $SRC/postgresql/log
```

**S3互換のオブジェクトストレージのとき**

```bash
aws configure                               # 復元用のキーを入れる
export AWS_ENDPOINT_URL=https://<接続先> AWS_DEFAULT_REGION=<リージョン>
export AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
REMOTE=s3://<バケット>/db-backup
aws s3 ls $REMOTE/full/postgresql/$DBHOST/   # 使うフルのIDを選ぶ(UTC)
```

```bash
ID=20261223T040433Z                         # 選んだID
aws s3 cp --recursive --only-show-errors $REMOTE/full/postgresql/$DBHOST/$ID $SRC/postgresql/full/$ID
SERIES=$(sed -n 's/^system_identifier=//p' $SRC/postgresql/full/$ID/backup.info)
aws s3 cp --recursive --only-show-errors $REMOTE/log/postgresql/$DBHOST/$SERIES $SRC/postgresql/log/$SERIES
```

**SFTPのとき**

```bash
SFTP="sftp -P 22 -i <復元用の秘密鍵>"
HOST=<ユーザー>@<接続先>
REMOTE=<送り先のディレクトリ>/db-backup
$SFTP $HOST <<< "ls -1 $REMOTE/full/postgresql/$DBHOST"   # 使うフルのIDを選ぶ(UTC)
```

```bash
ID=20261223T040433Z                         # 選んだID
$SFTP -r $HOST:$REMOTE/full/postgresql/$DBHOST/$ID $SRC/postgresql/full/
SERIES=$(sed -n 's/^system_identifier=//p' $SRC/postgresql/full/$ID/backup.info)
$SFTP -r $HOST:$REMOTE/log/postgresql/$DBHOST/$SERIES $SRC/postgresql/log/
```

**どちらでも、最後に権限を直す**

```bash
chgrp -R postgres $SRC/postgresql && chmod -R g+rX,o= $SRC/postgresql
chmod 0755 $SRC
# SELinux: 復元中のPostgreSQLがWALを読めるようにする
if selinuxenabled 2>/dev/null; then chcon -R -t postgresql_db_t $SRC/postgresql; fi
```

以降の手順の `SRC=/backup` を `SRC=/backup/restore` に読み替える。
復元が終わったら `/backup/restore` は消してよい。

- `SHA256SUMS` が転送先に無いフルは、転送の途中のもの。使わない。

---

## P0. 変数を決める

```bash
PGDATA=/var/lib/pgsql/data
PGBIN=/usr/bin
```

```bash
SRC=/backup                                 # 転送先から取り寄せたときは /backup/restore
ls $SRC/postgresql/full                     # フルの一覧(UTC)
```

最新まで戻すなら一番新しいフル、時刻を指定して戻すなら**その時刻より前**で一番新しいフルを選ぶ。

```bash
ID=20261223T040433Z                         # 選んだID
FULL=$SRC/postgresql/full/$ID
WAL=$SRC/postgresql/log/$(sed -n 's/^system_identifier=//p' $FULL/backup.info)
(cd $FULL && sha256sum -c SHA256SUMS)       # 全部OKになること
```

## P1. データディレクトリを復元する

```bash
systemctl stop postgresql
mv $PGDATA $PGDATA.broken                   # 消さずに残す
install -d -o postgres -g postgres -m 0700 $PGDATA
tar --zstd -xpf $FULL/base.tar.zst -C $PGDATA
tar --zstd -xpf $FULL/pg_wal.tar.zst -C $PGDATA/pg_wal
runuser -u postgres -- $PGBIN/pg_verifybackup -m $FULL/backup_manifest $PGDATA
```

`backup successfully verified` と出ること。テーブルスペースを使っている場合は `<OID>.tar.zst` もあるので、
`$PGDATA/tablespace_map` に書かれたディレクトリへそれぞれ展開する。

続けて、WALの読み出し方を設定する。

```bash
cat >> $PGDATA/postgresql.auto.conf <<CONF
restore_command = 'test -f $WAL/%f.zst && zstd -dqf $WAL/%f.zst -o %p'
CONF
touch $PGDATA/recovery.signal
chown postgres: $PGDATA/recovery.signal
```

## P2. 最新まで戻す

旧ディスクが読めるなら、まだ書き出されていなかった最後のWALも使う(読めなければ飛ばす)。

```bash
cp -a $PGDATA.broken/pg_wal/0* $PGDATA/pg_wal/
```

起動すると、WALを最後まで適用してから書き込みできる状態になる。

```bash
if command -v restorecon >/dev/null; then restorecon -R $PGDATA; fi
systemctl start postgresql
until [ "$(runuser -u postgres -- psql -XAtc 'SELECT pg_is_in_recovery()')" = f ]; do sleep 2; done
```

→ [P5](#p5-後始末)へ

## P3. 指定した時刻まで戻す

時刻には必ずタイムゾーンを付ける。`pause` にして、確かめてから確定する。

```bash
TARGET='2026-12-23 13:05:00+09'             # 誤操作の直前
cat >> $PGDATA/postgresql.auto.conf <<CONF
recovery_target_time = '$TARGET'
recovery_target_action = 'pause'
CONF
if command -v restorecon >/dev/null; then restorecon -R $PGDATA; fi
systemctl start postgresql
until [ "$(runuser -u postgres -- psql -XAtc 'SELECT pg_get_wal_replay_pause_state()')" = paused ]; do sleep 2; done
```

この状態では読み取りだけできる。`psql` でデータを確かめる。

- 良ければ確定する(次のコマンド)。
- 時刻がずれていたら、PostgreSQLを止めて `$PGDATA` を消し、P1の `install` からやり直す。

```bash
runuser -u postgres -- psql -XAtc 'SELECT pg_wal_replay_resume()'
until [ "$(runuser -u postgres -- psql -XAtc 'SELECT pg_is_in_recovery()')" = f ]; do sleep 2; done
```

→ [P5](#p5-後始末)へ

## P4. 別インスタンスに戻して表だけ取り出す

P0の変数を決めてから行う。本番は止めない。ポート5433で一時的なインスタンスを動かす。

```bash
TARGET='2026-12-23 13:05:00+09'
TMPPG=/var/lib/pgrestore                    # DBと同じ大きさの空きがある場所
install -d -o postgres -g postgres -m 0700 $TMPPG
tar --zstd -xpf $FULL/base.tar.zst -C $TMPPG
tar --zstd -xpf $FULL/pg_wal.tar.zst -C $TMPPG/pg_wal
runuser -u postgres -- $PGBIN/pg_verifybackup -m $FULL/backup_manifest $TMPPG
# 本番の設定を引き継がない、最小の設定で動かす
# (archive_mode=off: 本番のWALの置き場に書き込ませない)
cat > $TMPPG/postgresql.conf <<CONF
port = 5433
listen_addresses = ''
unix_socket_directories = '$TMPPG'
archive_mode = off
hot_standby = off
restore_command = 'test -f $WAL/%f.zst && zstd -dqf $WAL/%f.zst -o %p'
recovery_target_time = '$TARGET'
recovery_target_action = 'promote'
CONF
echo 'local all all peer' > $TMPPG/pg_hba.conf
: > $TMPPG/postgresql.auto.conf
touch $TMPPG/recovery.signal
chown postgres: $TMPPG/{postgresql.conf,pg_hba.conf,postgresql.auto.conf,recovery.signal}
runuser -u postgres -- $PGBIN/pg_ctl -D $TMPPG -l $TMPPG/restore.log -t 3600 -w start
# WALの適用が終わって接続できるようになるまで待つ(止まるときは $TMPPG/restore.log を見る)
until $PGBIN/pg_isready -q -h $TMPPG -p 5433; do sleep 2; done
```

表を取り出して、本番に**別のスキーマ**で入れる。中身を見比べてから、必要な行だけ本番の表に戻す。

```bash
DB=appdb TABLE=orders                       # 戻したいデータベースと表
runuser -u postgres -- psql -X -h $TMPPG -p 5433 -d $DB -v ON_ERROR_STOP=1 \
  -c 'CREATE SCHEMA rescue' -c "ALTER TABLE public.$TABLE SET SCHEMA rescue"
runuser -u postgres -- pg_dump -h $TMPPG -p 5433 -d $DB -n rescue --no-owner |
  runuser -u postgres -- psql -X -d $DB -v ON_ERROR_STOP=1
```

例: 消えた行だけ戻す: `INSERT INTO orders SELECT * FROM rescue.orders r WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.id = r.id);`

終わったら片付ける。

```bash
runuser -u postgres -- $PGBIN/pg_ctl -D $TMPPG -m fast -w stop
rm -rf /var/lib/pgrestore
```

## P5. 後始末

復元用の設定を消し、**すぐに新しいフルを取って**からtimerを戻す。

```bash
for p in restore_command recovery_target_time recovery_target_action; do
  runuser -u postgres -- psql -X -c "ALTER SYSTEM RESET $p"
done
runuser -u postgres -- psql -X -c 'SELECT pg_reload_conf()'
systemctl start db-backup-full@postgresql.service
systemctl start db-backup-full@postgresql.timer db-backup-log@postgresql.timer
tail -n 20 /var/log/db-backup/db-backup.log
```

アプリの動作を確かめたら、`$PGDATA.broken` を消す。

---

## うまくいかないとき

| 症状 | 原因と対処 |
|---|---|
| PostgreSQLが `recovery ended before configured recovery target was reached` で止まる | 指定時刻以降のWALが無い。その時刻以降に更新が無かったか、ログが足りない。最新まででよければP2に切り替える |
| PostgreSQLが `requested recovery stop point is before consistent recovery point` で止まる | フルが指定時刻より新しい。1つ前のフルを使う |
| PostgreSQLで、2回目の復元が思った時点に戻らない | 1回目の復元後の履歴(タイムライン2以降)をたどっている。`recovery_target_timeline = '1'`(元の番号)を `postgresql.auto.conf` に足す |
| PostgreSQLのログに `already exists with different content` と出続ける | 同じクラスタのコピーが同じ置き場に書いている。どちらかの `archive_mode` を止める |
| 復元した後、バックアップが接続できずに失敗する | 専用のDBユーザーを変える前に取ったフルを戻した。`postgresql.yml` を `--tags db` で流し直す |
