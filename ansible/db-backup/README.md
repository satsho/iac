# PostgreSQL / MySQL のインストールとバックアップ

DBのインストールから、フル・ログのバックアップ、S3への転送までを設定するplaybook。
復元は [RESTORE.md](RESTORE.md)(シナリオ別の手順)。

| | PostgreSQL | MySQL |
|---|---|---|
| フル(1日1回) | `pg_basebackup` | Percona XtraBackup |
| ログ(5分おき) | WAL(`archive_command` + `pg_switch_wal()`) | バイナリログ(`FLUSH BINARY LOGS`) |
| 既定の時刻 | 02:10 | 03:10 |

どちらもDBを止めずに取得する。

## 動作環境

| OS | PostgreSQL | MySQL / XtraBackup | 確認状況 |
|---|---|---|---|
| RHEL 10 | 16 | 8.4 / 8.4(Perconaのリポジトリ) | 互換のRocky Linux 10.3で、インストールから復元まで実行して確認済み。SELinuxはポリシーとの照合だけ(下記) |
| Ubuntu 24.04 | 16 | 8.0 / 8.0 | インストールから復元まで実行して確認済み。AppArmorは無効の環境 |

どちらも、S3は互換サーバーで確認した。確認はコンテナで行ったため、**SELinuxをenforcingにした実機では
未確認**。初回は、次のコマンドで拒否が出ていないことを見る。

```bash
ausearch -m avc -ts today | grep -E 'postgres|mysqld'
```

RHELでは `repo.percona.com`(XtraBackup)と `awscli.amazonaws.com`(AWS CLI)からも取得する。
外向き通信を絞っているホストでは、この2つとS3を許可しておく。

## 使い方

1. `inventory.example.ini` を `inventory.ini` にコピーして、接続先を書く
2. `vars.yml` の `backup_device`(専用ディスク)と `backup_s3_bucket` を書く。片方のDBだけなら `db_engines` を変える
3. DBホストのrootから、S3に書けるようにする(下の「S3」)
4. 実行する

   ```bash
   ansible-playbook -i inventory.ini site.yml
   ```

何度流してもよい。初回は、最初のフルをすぐに裏で取り始める。
**既に動いているDBのホストに流すと、設定変更のためにDBが再起動する。**
`backup_device` は、何も入っていないときだけxfsでフォーマットする。xfs/ext4以外のデータがあれば中止する。

## 構成

```
files/db-backup            入口。処理の順番だけを決める
files/lib/common.sh        ログ出力、エラーハンドリング、再試行、二重起動の防止、容量チェック
files/lib/postgresql.sh    取得(フル・ログ): PostgreSQL
files/lib/mysql.sh         取得(フル・ログ): MySQL
files/lib/transfer.sh      S3転送(フル・ログ)
files/lib/retention.sh     専用領域の世代整理
files/pg-archive-wal       PostgreSQLのarchive_command
templates/                 設定ファイル、systemdのserviceとtimer、logrotate
```

処理は個別にも動かせる。

```bash
db-backup postgresql full            # 取得 → 転送 → 世代整理
db-backup postgresql log             # 取得 → 転送
db-backup postgresql transfer-full   # 未送信のフルだけ送り直す
db-backup postgresql transfer-log    # 未送信のログだけ送り直す
db-backup postgresql retention       # 世代整理だけ
systemctl list-timers 'db-backup-*'  # 次の実行時刻
```

## 失敗したときの動き

- 途中の処理が失敗しても、残りの処理は続ける。1つでも失敗すれば、ジョブ全体を失敗として終わる。
- S3に送れなかったものには送信済みの印(`.sent`)が付かず、次回の実行で送り直す。ログは5分後、フルは翌日
  (急ぐなら `transfer-full`)。
- S3に送れていないものは、3日を過ぎても消さない。S3への転送が止まったままだと専用領域が埋まるので、
  失敗のログは放置しない。
- 専用領域がマウントされていなければ、何も書かずに失敗する。
- 前回のフルの1.2倍の空きが無ければ、フルを取らない(ログのバックアップを巻き込まないため)。

## ログ(監視が拾う場所)

`/var/log/db-backup/db-backup.log` に1行1イベントで出す(journaldにも同じ行が出る)。

```
2026-12-23T04:09:43+00:00 ERROR engine=mysql job=log step=transfer_log result=FAILED msg="rc=1 duration=6s ..."
2026-12-23T04:09:43+00:00 ERROR engine=mysql job=log step=job result=FAILED msg="duration=6s failed_steps=transfer_log"
```

| 監視すること | 条件 |
|---|---|
| 失敗 | `step=job result=FAILED`(1回の失敗につき1行。原因は直前の `result=FAILED` の行) |
| **動いていない** | `job=log step=job result=SUCCESS` が15分、`job=full step=job result=SUCCESS` が26時間出ていない |
| 詰まり | `result=SKIPPED` が続く |

「失敗」だけの監視では、サーバーやtimerが止まったことに気づけない。2行目も必ず入れる。
各コマンドの出力は `/var/log/db-backup/<engine>-<job>.detail.log`。どちらも30日でローテーションする。

## 保存期間

専用領域では「過去3日の好きな時点に戻せる」ように残す。3日前の時点に戻すには、それより前のフルが
1つ要るので、フルは最大4世代になる。専用領域の大きさの目安は `フル(圧縮後)×5 + 1日分のログ×4`。

## S3

```
s3://<bucket>/db-backup/full/<engine>/<host>/<取得時刻UTC>/
s3://<bucket>/db-backup/log/<engine>/<host>/<系列ID>/
```

ライフサイクルは別途設定する。注意点:

- ライフサイクルは「世代」ではなく**日数**で消す。日次なので14日=14世代になるが、バックアップが止まっていても
  日数で消えていく。14日止まると全部無くなる。上の「動いていない」の監視が要る。
- `full/` と `log/` は**同じ日数**にする。ログを先に消すと、古いフルは取得した時点にしか戻せない。
- 途中で失敗したマルチパートアップロードを消すルール(`AbortIncompleteMultipartUpload`)も付ける。
- バージョニングを有効にしているなら、古いバージョン(noncurrent)の期限も付ける。

DBホストに要る権限は書き込みだけ。サーバーが乗っ取られても、S3のバックアップは読めず、消せない。
**上書きはできる**ので、防ぐならバージョニングかObject Lockを使う。

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:PutObject", "s3:AbortMultipartUpload"],
    "Resource": "arn:aws:s3:::<bucket>/db-backup/*"
  }]
}
```

### S3互換ストレージ

AWS以外でも、S3互換ならよい。`vars.yml` に接続先を書く。

```yaml
backup_s3_endpoint_url: https://<アカウントID>.r2.cloudflarestorage.com
backup_aws_region: auto
```

アクセスキーは `vars.yml` に書かず、暗号化した `secrets.yml` に置く(コミットの対象外にしてある)。

```bash
ansible-vault create secrets.yml     # backup_s3_access_key と backup_s3_secret_key を書く
ansible-playbook -i inventory.ini site.yml --ask-vault-pass
```

`secrets.yml` があれば自動で読む。キーはDBホストの `/etc/db-backup/s3-credentials`(rootだけが読める)に入る。

選ぶときに見ること:

- **DBと同じ物理サーバーに置かない。** 同じKVMホストのVMに置くと、ホストの故障でDBとバックアップを同時に失う。
- ライフサイクル(期限での削除)と、`AbortIncompleteMultipartUpload` に対応しているか。
- 書き込みだけのキーを作れるか。作れないなら、バケットのロックかバージョニングで消去・上書きを防ぐ。
- 最低保管日数の料金が無いか。14日で消しても、それより長い日数分を請求するサービスがある。
- 接続先は `https://` にする。`http://` だと、DBの中身が暗号化されずにネットワークを流れる。

SSE-KMS(`backup_s3_kms_key_id`)と `backup_s3_storage_class` は、対応している製品でだけ使う。

### AWSの認証と暗号化

SSE-KMSを使うなら、キーへの `kms:GenerateDataKey` と `kms:Decrypt` も足す。認証情報は、EC2ならインスタンスロール、
自宅サーバーならSSM Hybrid Activationの一時クレデンシャル(`/root/.aws/credentials` に自動で入る)を使い、
アクセスキーは置かない。

## 対象外

- レプリカからの取得、クラスタ構成(Patroni、InnoDB Clusterなど)
- MySQLのMyISAMなど、InnoDB以外の表への更新が多い環境(取得の終盤に更新が待たされる)
