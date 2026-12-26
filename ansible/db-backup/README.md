# PostgreSQL / MySQL のインストールとバックアップ

DBのインストールから、フル・ログのバックアップ、別の場所への転送までを設定するplaybook。
PostgreSQLとMySQLは別々のサーバーに入れる前提で、playbookも設定も分けてある。

| | PostgreSQL | MySQL |
|---|---|---|
| playbook | `postgresql.yml` | `mysql.yml` |
| 設定 | `vars/postgresql.yml` | `vars/mysql.yml` |
| 復元手順 | [RESTORE-postgresql.md](RESTORE-postgresql.md) | [RESTORE-mysql.md](RESTORE-mysql.md) |
| フル(1日1回) | `pg_basebackup` | `mysqldump` |
| ログ(5分おき) | WAL(`archive_command` + `pg_switch_wal()`) | バイナリログ(`FLUSH BINARY LOGS`) |
| 既定の時刻 | 02:10 | 03:10 |

どちらもDBを止めずに取得する。

## 動作環境

RHEL 10だけ。PostgreSQL 16とMySQL 8.4を入れる。バックアップにはDBに付属の公式ツールだけを使う。

インターネットへは、RHELのリポジトリ以外には出ない(転送先を除く)。

確認状況:

- 互換のRocky Linux 10.3のコンテナで、DBを1つだけ入れたサーバーと、両方入れたサーバーを試した。
  転送はS3互換サーバーとOpenSSHのSFTPサーバーで確認した
- RHEL 10の実機(SELinux enforcing)では、PostgreSQLの手元への取得まで確認した。MySQLの
  `mysqldump` 版は実機では未確認。
  **転送は実機では未確認。** 初回は、次のコマンドで拒否が出ていないことを見る

```bash
ausearch -m avc -ts today
```

## 使い方

1. `inventory.example.ini` を `inventory.ini` にコピーして、接続先を書く
2. `secrets.yml` を作り、環境ごとの値を書く(`vars/` の同じ名前の値より優先される)

   ```bash
   ansible-vault create secrets.yml
   ```

   最低限要るのは `backup_device`(専用ディスク)だけ。転送するなら、下の「転送」の値も書く。
   DBごとに変える値は、`secrets-postgresql.yml` と `secrets-mysql.yml` に分けて書ける(`secrets.yml` より優先される)
3. 入れるDBの方を実行する

   ```bash
   ansible-playbook -i inventory.ini postgresql.yml --ask-vault-pass
   ansible-playbook -i inventory.ini mysql.yml --ask-vault-pass
   ```

何度流してもよい。初回は、最初のフルをすぐに裏で取り始める。
**既に動いているDBのホストに流すと、設定変更のためにDBが再起動する。**
`backup_device` は、何も入っていないときだけxfsでフォーマットする。xfs/ext4以外のデータがあれば中止する。
xfs/ext4のデータがあれば**そのままマウントして使う**ので、別の用途のディスクを書かないこと。

### 設定の場所

| 変えたいもの | ファイル | 変数 |
|---|---|---|
| フルの時刻、ログの間隔 | `vars/<DB>.yml` | `backup_full_schedule`、`backup_log_schedule` |
| 手元に残す日数 | `vars/<DB>.yml` | `backup_retention_days` |
| 転送の方式と接続先 | `vars/common.yml` | `backup_transfer_*`、`backup_s3_*`、`backup_sftp_*` |
| 再試行の回数と間隔 | `vars/common.yml` | `backup_transfer_retry_*` |
| ログファイルを残す日数 | `vars/common.yml` | `backup_log_keep_days` |

### 秘密の値の流れ

ansible-vaultを読むのは**Ansibleだけ**。バックアップのスクリプトは読まない。

1. `secrets.yml` は暗号化されたまま、Ansibleを実行する機械に置く
2. 実行するときに、人がパスワードを入れる。Ansibleがその場で復号する
3. DBサーバーの `/etc/db-backup/` に、**平文で**書く(rootと `db_backup` だけが読める)
4. 夜中のバックアップは3を読む。だから、パスワードは要らない

vaultのパスワードは、どのファイルにも保存されない。**パスワード管理ツールなどに控えておく。** 忘れると
`secrets.yml` は開けないので、作り直して、キーも発行し直す。

## 構成

```
files/db-backup            入口。処理の順番だけを決める
files/lib/common.sh        ログ出力、エラーハンドリング、再試行、二重起動の防止、容量チェック
files/lib/postgresql.sh    取得(フル・ログ): PostgreSQL
files/lib/mysql.sh         取得(フル・ログ): MySQL
files/lib/transfer.sh      転送(フル・ログ)の共通部分
files/lib/transfer-s3.sh   転送の方式: S3互換のオブジェクトストレージ
files/lib/transfer-sftp.sh 転送の方式: SFTP
files/lib/retention.sh     専用領域の世代整理
files/pg-archive-wal       PostgreSQLのarchive_command
files/*.sql                バックアップ専用のDBユーザー(PostgreSQL / MySQL)
templates/                 設定ファイル、systemdのserviceとtimer、logrotate
```

処理は個別にも動かせる(rootで実行すると、自動で専用ユーザーに切り替わる)。

```bash
db-backup postgresql full            # 取得 → 転送 → 世代整理
db-backup postgresql log             # 取得 → 転送
db-backup postgresql transfer-full   # 未送信のフルだけ送り直す
db-backup postgresql transfer-log    # 未送信のログだけ送り直す
db-backup postgresql retention       # 世代整理だけ
systemctl list-timers 'db-backup-*'  # 次の実行時刻
```

### MySQLのフル(mysqldump)の注意

- InnoDBの表は、更新を止めずに、取り始めた瞬間の中身をそろえて取る。**InnoDB以外の表(MyISAMなど)はそろわない。**
- 始めに一瞬だけ全体をロックする。長いクエリが動いていると、最大60秒待ってから失敗にする。その間は更新も待たされる
  ので、フルの時刻は、長い処理や `ALTER TABLE` と重ねない。
- 戻すのはSQLの実行なので、データが大きいと時間がかかる(数十GBになったら方式を見直す)。

## 失敗したときの動き

- 途中の処理が失敗しても、残りの処理は続ける。1つでも失敗すれば、ジョブ全体を失敗として終わる。
- 転送できなかったものには送信済みの印(`.sent`)が付かず、次回の実行で送り直す。ログは5分後、フルは翌日
  (急ぐなら `transfer-full`)。
- 転送できていないものは、3日を過ぎても消さない。転送が止まったままだと専用領域が埋まるので、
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

## セキュリティ

バックアップはrootではなく、専用のユーザー `db_backup` が行う。

| | できること | できないこと |
|---|---|---|
| OSの `db_backup` | バックアップの読み書き、MySQLのデータファイルとバイナリログの読み取り | ログイン、sudo、スクリプト・設定・キーの変更、timerの停止 |
| PostgreSQLの `db_backup` | 全体の複製(`REPLICATION`)、WALの切り替え、監視 | 表の作成・変更、設定変更、ユーザー作成 |
| MySQLの `db_backup` | すべての表の読み取り、バイナリログの切り替え | 表の作成・変更、ユーザー作成、バイナリログの削除、停止 |

DBの `db_backup` にパスワードは無い。OSの `db_backup` がそのホストの中から接続したときだけ使える。

| 場所 | 所有者 | 読める | 書ける・消せる |
|---|---|---|---|
| `/backup/mysql` | db_backup | db_backup | db_backup |
| `/backup/postgresql/{full,log}` | db_backup | db_backup、postgres(復元のため) | db_backup |
| `/backup/postgresql/incoming`(WALの受け取り口) | postgres | 同左とdb_backup | 同左とdb_backup |
| `/var/log/db-backup` | db_backup | db_backup | db_backup |
| `/etc/db-backup`(転送用のキーを含む) | root | db_backup | rootだけ |
| スクリプト、systemdのunit | root | 全員 | rootだけ |

- `full/` と `log/` に、専用ユーザー以外が所有する・書けるファイルがあれば、バックアップを失敗にしてログに出す。
- systemdの制限で、ジョブが書き込めるのは専用領域とログだけにしてある。
- 機密情報はリポジトリに置かない。転送用のキーは暗号化した `secrets.yml` に書く。DBホスト上のキーは平文だが、
  rootと `db_backup` しか読めない。

**この仕組みだけでは防げないこと:**

- rootを取られたら、手元のバックアップもログもtimerも守れない。`db_backup` を取られたら、バックアップとログは
  守れない。どちらも転送先での消去・上書き防止(下の「転送」)と、ログを別のサーバーへ送ることで備える。
- `sudo` で全部できるユーザーはrootと同じ。DBホストのsudoは絞る。
- DBの管理者(`postgres`、MySQLの `root`)を取られたら、まだ保管庫に移っていない直近約5分のWALは改変できる。
- 専用領域のバックアップは暗号化していない。ディスクの盗難に備えるなら、`backup_device` をLUKSの上に置く。

## 保存期間

専用領域では「過去3日の好きな時点に戻せる」ように残す。3日前の時点に戻すには、それより前のフルが
1つ要るので、フルは最大4世代になる。専用領域の大きさの目安は `フル(圧縮後)×5 + 1日分のログ×4`。

## 転送

`backup_transfer_method` で選ぶ。送る中身と置き場所の形は、どの方式でも同じ。

| 値 | 送り先 |
|---|---|
| `none`(既定) | 送らない。サーバーが壊れるとバックアップも失うので、フルのたびに警告をログに出す |
| `s3` | S3互換のオブジェクトストレージ |
| `sftp` | SFTPサーバー |

```
<送り先>/db-backup/full/<DB>/<ホスト>/<取得時刻UTC>/
<送り先>/db-backup/log/<DB>/<ホスト>/<系列ID>/
```

方式を足すときは、`files/lib/transfer-<方式>.sh` に `send_dir` という関数を1つ書く(`transfer.sh` の先頭に説明)。
送り先を途中で変えても、送信済みの印が付いた古いものは送り直さない。送り直すなら、手元の `.sent` を消す。

**送り先は、DBと同じ物理サーバーに置かない。** 同じKVMホストのVMに置くと、ホストの故障で両方を同時に失う。

### S3互換のオブジェクトストレージ

```yaml
backup_transfer_method: s3
backup_s3_endpoint_url: https://s3.example.com:9000
backup_s3_bucket: <バケット>
backup_s3_access_key: <キー>
backup_s3_secret_key: <シークレット>
```

- 要る権限は書き込み(`s3:PutObject` と `s3:AbortMultipartUpload`)だけ。読み取りと削除は付けない。
  書き込みだけでも**上書きはできる**ので、バケットのバージョニングかObject Lockで防ぐ。
- 古い分はバケットのライフサイクルで消す。`full/` と `log/` は**同じ日数**にする。途中で失敗した
  マルチパートアップロードを消すルールも付ける。使えるかどうかは製品によるので、先に確かめる。
- ライフサイクルは「世代」ではなく**日数**で消す。バックアップが止まっていても消えていくので、
  上の「動いていない」の監視が要る。
- 接続先は `https://` だけ。検証でだけ、`backup_s3_allow_http: true` で `http://` を許可できる。

### SFTP

```yaml
backup_transfer_method: sftp
backup_sftp_host: backup.example.com
backup_sftp_user: dbbackup
backup_sftp_path: /upload
backup_sftp_host_key: ssh-ed25519 AAAA...
backup_sftp_private_key: |
  -----BEGIN OPENSSH PRIVATE KEY-----
  ...
  -----END OPENSSH PRIVATE KEY-----
```

- 認証は、パスフレーズ無しの専用の鍵だけに対応する(`ssh-keygen -t ed25519 -N '' -f db-backup-key`)。
- `backup_sftp_host_key` は、SFTPサーバーの `/etc/ssh/ssh_host_ed25519_key.pub` の先頭2つを書く。違うサーバーに
  つながったら、送らずに失敗する。
- **古い分は自動で消えない。** SFTPにはライフサイクルが無いので、SFTPサーバー側で、日数を過ぎたファイルを消す
  処理を用意する。DBサーバーからは消さない(DBサーバーが乗っ取られたときに、消されないため)。
- OpenSSHのサーバーなら、`ForceCommand internal-sftp -P remove,rmdir` で削除を禁止できる。**上書きは防げない**ので、
  サーバー側でスナップショットなどを取る。

## 設計の見直し(AWS Well-Architected Framework)

| 柱 | できていること | 残っていること(決める人が要る) |
|---|---|---|
| 運用上の優秀性 | 構築はコード化、結果は1行のログ、復元手順はシナリオ別 | 監視の設定。ログを別のサーバーへ送る |
| セキュリティ | 専用ユーザー、最小権限、通信は暗号化(HTTPS、SSH)だけ、改変の検知 | 転送先での上書き・削除の防止(バージョニング、Object Lock、スナップショット)。DBと別の管理者にする |
| 信頼性(REL09、REL13) | 自動取得、チェックサム、再試行、送れるまで消さない、転送先のデータだけからの復元を確認済み | **RTO(何時間で戻すか)を決める。** RPOは約5分。復元訓練を月1回行い、時間を測る |
| パフォーマンス効率 | DBを止めない。圧縮、CPUとディスクの優先度を下げる、フルの時刻をずらす | 本番と同じ量のデータで、時間と負荷を測る |
| コスト最適化 | 圧縮、手元は3日分だけ、転送先でも期限で消す | ライフサイクル、途中で失敗した転送の削除 |
| 持続可能性 | 圧縮、期限切れを消す、変更が無ければWALを送らない | 転送先での保存日数が本当に要るかを見直す |

この仕組みは「バックアップと復元」の方式で、戻すまでに時間がかかる。数分で戻す必要があるなら、レプリカが要る。

## 対象外

- レプリカからの取得、クラスタ構成(Patroni、InnoDB Clusterなど)
- MySQLのMyISAMなど、InnoDB以外の表への更新が多い環境(取得の終盤に更新が待たされる)
