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

どちらもDBを止めずに取得する。作りの詳しい説明は[設計書](DESIGN.md)。

目次: [全体の図](#全体の図) / [始める前に決めること](#始める前に決めること) / [誰で接続するか](#誰で接続するか) /
[使い方](#使い方) / [playbookがすること](#playbookがすること) / [毎日のバックアップがすること](#毎日のバックアップがすること) /
[転送](#転送) / [セキュリティ](#セキュリティ)

## 全体の図

**入れるとき**(1回だけ、人が流す)

```mermaid
flowchart LR
  you["人<br/>vaultのパスワードを入れる"] --> ans["Ansible<br/>root(またはsudo)で動く"]
  sec["secrets.yml<br/>(暗号化)"] --> ans
  ans --> d["1. ディスク<br/>/backup"]
  d --> s["2. スクリプトと<br/>専用ユーザー"]
  s --> db["3. DBと<br/>DBの専用ユーザー"]
  db --> t["4. タイマー"]
```

**入れたあと**(毎日、自動で動く。人もAnsibleもvaultも要らない)

```mermaid
flowchart LR
  timer["systemdのタイマー"] -->|"1日1回 / 5分おき"| job["db-backup<br/>OSユーザー backup_user で動く"]
  db[("PostgreSQL<br/>または MySQL")] -->|"読むだけ<br/>(パスワード無し)"| job
  job --> disk[("/backup<br/>3日分")]
  disk -->|"設定したときだけ"| remote[("転送先<br/>S3互換 / SFTP")]
  job --> log["/var/log/db-backup<br/>成功・失敗のログ"]
```

**戻すとき**(人が手順書を見て行う)。フルに、その後のログを順に重ねて、好きな時刻で止める。

```mermaid
flowchart LR
  f["フル<br/>02:10"] --> l1["ログ<br/>02:15"] --> l2["ログ<br/>02:20"] --> l3["…"] --> p(["戻したい時刻<br/>13:07:23"])
  p -.->|"ここから先は適用しない"| x["間違えて消した<br/>13:07:24"]
```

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

## 始める前に決めること

| 必要な情報 | 例 | 調べ方・決め方 | 書く場所 |
|---|---|---|---|
| どのサーバーに入れるか | `192.0.2.10` | 対象サーバーの中で流すなら `ansible_connection=local` | `inventory.ini` |
| rootになれるユーザー | `root`、またはsudoできるユーザー | 流す人が使う | `inventory.ini` の `ansible_user` |
| **バックアップ専用の空のディスク** | `/dev/disk/by-id/virtio-db-backup` | `lsblk -f` と `ls -l /dev/disk/by-id/` | `secrets.yml` の `backup_device` |
| DBの管理者のパスワード(任意) | 付けないなら不要 | [下の説明](#dbの管理者のパスワード) | `secrets.yml` |
| vaultのパスワード | 自分で決める | パスワード管理ツールに控える | どこにも書かない |
| 時刻と残す日数 | 02:10、3日 | そのままでもよい | `vars/<DB>.yml` |
| 転送先(使うときだけ) | 接続先、キー | 転送先の管理者に聞く | `secrets.yml` |

DBのパスワードは、無くても動く。理由は次の章。DBが既にあるサーバーに入れるなら、先に
[既にDBがあるサーバー](#既にdbがあるサーバー)を読む。

## 誰で接続するか

人が使うのは、サーバーのroot(またはsudoできるユーザー)だけ。DBへは、playbookとスクリプトが次のように接続する。

| 場面 | OSのユーザー | DBのユーザー | すること |
|---|---|---|---|
| 入れるとき(PostgreSQL) | root → `postgres` に切り替え | `postgres`(管理者) | 専用ユーザーを作る |
| 入れるとき(MySQL) | root | `root`(管理者) | 専用ユーザーを作る、管理者を守る |
| 毎日のバックアップ(PostgreSQL) | `backup_user` | `postgresql_backup`(読むだけ) | バックアップを取る |
| 毎日のバックアップ(MySQL) | `backup_user` | `mysql_backup`(読むだけ) | バックアップを取る |

`backup_user`、`postgresql_backup`、`mysql_backup` は、元からいるユーザーではない。**無ければplaybookが作る。**
既にあるDBにも、最初はいない。だから、作る権限のある管理者で一度だけ接続する。

| 名前を変えたいもの | 変数 | 既定 |
|---|---|---|
| バックアップ専用のOSユーザー | `vars/common.yml` の `backup_os_user` | `backup_user` |
| バックアップ専用のDBユーザー | `vars/<DB>.yml` の `backup_db_user` | `postgresql_backup`、`mysql_backup` |
| DBの管理者 | `vars/postgresql.yml` の `postgresql_admin_user`、`vars/mysql.yml` の `mysql_admin_user` | `postgres`、`root` |

- `backup_db_user` に書いた名前が、既に別の用途で使われていたら、そのユーザーには触らずに止まる。
- `backup_os_user` を後から変えると、前のOSユーザーを改名する。`backup_db_user` を後から変えると、新しいDBユーザーを作る。
  前のDBユーザーは残るので、手で消す。

### パスワード無しで接続できる理由

誰でも入れるという意味ではない。**パスワードの代わりに、OSのユーザー名で本人を確かめている。**

```mermaid
sequenceDiagram
  participant A as OSユーザー backup_user
  participant K as OS(カーネル)
  participant D as DB(MySQLの例)
  A->>D: mysql_backup として入りたい(ソケット経由)
  D->>K: この接続の相手は、OSの誰?
  K-->>D: backup_user
  D-->>A: mysql_backup は backup_user だけに許す決まり。合っているので許可
  Note over A,D: ほかのOSユーザーが mysql_backup を名乗っても、拒否
```

- 「ソケット」は、同じサーバーの中だけで使う接続口。ネットワークの向こうからは使えない。
- 誰からの接続かはOSが答えるので、ユーザー名を偽れない。
- OSの `backup_user` は、ログインできず、パスワードも無い。なれるのはrootだけ。
- `postgresql_backup` と `mysql_backup` にはパスワードが存在しないので、ファイルに書く必要も、漏れる心配も無い。

DBでの呼び名は、PostgreSQLが `peer`、MySQLが `auth_socket`。どちらもDBに付属の機能で、「どのOSユーザーを、どのDBユーザーとして
通すか」の設定はplaybookが行う。
入れたあとに、自分の目で確かめられる。

```bash
# PostgreSQL: 1つ目は入れる。2つ目は、OSのユーザーが違うので断られる
cd /
runuser -u backup_user -- psql -U postgresql_backup -d postgres -c 'SELECT current_user'
runuser -u postgres    -- psql -U postgresql_backup -d postgres -c 'SELECT current_user'
```

```bash
# MySQL: 1つ目は入れる。2つ目は、OSのユーザーが違うので断られる
cd /
runuser -u backup_user -- mysql --defaults-extra-file=/etc/db-backup/mysql.cnf -e 'SELECT CURRENT_USER()'
mysql -umysql_backup -e 'SELECT CURRENT_USER()'
```

### DBの管理者のパスワード

管理者(PostgreSQLの `postgres`、MySQLの `root`)のパスワードは、付けるかどうかを選べる。

| | 入れた直後 | 項目を空にする(既定) | 項目に書く |
|---|---|---|---|
| PostgreSQL | OSの `postgres` だけが入れる | そのまま | パスワードも付ける。同じサーバーの中からは、今までどおり無しで入れる |
| MySQL | **同じサーバーの中なら、誰でもパスワード無しで入れる** | OSのrootだけが入れるようにする | パスワードを付ける。OSのrootでも、入るときに要る |

おすすめは空のまま。覚えるもの、漏れるものが増えない。会社の決まりなどで要るときや、**既にパスワードが付いている
DBに入れるとき**は、`secrets.yml` に書く(暗号化される)。`vars/` には書かない。

```yaml
mysql_admin_password: '<パスワード>'
postgresql_admin_password: '<パスワード>'
```

- 使うのはplaybookだけ。毎日のバックアップは使わず、DBサーバーのファイルにも書かない。
- 既に付いているパスワードは変えない。変えるときは、先にDBで変えてから、`secrets.yml` を同じ値に直す。
- 項目から消しても、DBのパスワードは消えない。
- `ansible-playbook` に `-vvv` を付けると、画面にパスワードが出る。
- ネットワーク越しに管理者で入る設定は、行わない。

アプリのユーザーは別。アプリは普通、ネットワーク越しにパスワードで接続する。その設定は、このplaybookでは行わない。

## 使い方

**1. 道具を入れて、このディレクトリに移る**

```bash
dnf install -y ansible-core
```

**2. 入れる先を書く。** `inventory.example.ini` を `inventory.ini` にコピーして直す。入れないDBの行は消す

```bash
cp inventory.example.ini inventory.ini
vi inventory.ini
```

**3. 専用ディスクの名前を調べる。** `FSTYPE` も `MOUNTPOINTS` も空のものが、空のディスク

```bash
lsblk -f
ls -l /dev/disk/by-id/
```

`backup_device` に何も入っていなければ、xfsでフォーマットする。xfs/ext4以外のデータがあれば中止する。
xfs/ext4のデータがあれば**そのままマウントして使う**ので、別の用途のディスクを書かないこと。

**4. 秘密のファイルを作る。** 見本 `secrets.example.yml` をコピーし、**先に暗号化してから**中身を直す
(本物の値が、平文でディスクに残らない)。ここで決めるパスワードを控えておく

```bash
cp secrets.example.yml secrets.yml
ansible-vault encrypt secrets.yml
ansible-vault edit secrets.yml
```

必ず書くのは `backup_device`(3で調べた名前)だけ。ほかは、使う行だけ先頭の `# ` を外して書き換える。
転送の値の説明は、下の[転送](#転送)にある。どの値が優先されるかは[値の優先順位](#値の優先順位)を見る。

**5. 流す。** 入れるDBの方だけでよい

```bash
ansible-playbook -i inventory.ini postgresql.yml --ask-vault-pass
```

```bash
ansible-playbook -i inventory.ini mysql.yml --ask-vault-pass
```

sudoできる一般ユーザーで流すときや、別のサーバーから流すときは、下の
[どこから、どのユーザーで流すか](#どこからどのユーザーで流すか)を見る。

最後の行が `failed=0` なら成功。何度流してもよく、変わった所だけが直る。

**6. 確かめる。** DBサーバーで `sudo -i` でrootになってから行う。`<DB>` は `postgresql` か `mysql`

```bash
systemctl start db-backup-full@<DB>
systemctl start db-backup-log@<DB>
tail -n 20 /var/log/db-backup/db-backup.log
```

`job=full` と `job=log` の両方で `step=job result=SUCCESS` が出ればよい。

**7. 戻す練習をする。** 復元手順のP4(PostgreSQL)かM5(MySQL)。動いているDBには触らずに試せる。

### どこから、どのユーザーで流すか

**rootで直接ログインしなくてよい。** 一般ユーザーでログインし、必要なところだけsudoでrootになる。
rootのSSHログインを禁止したサーバーでも流せる。

```mermaid
flowchart LR
  c["流すサーバー<br/>playbook、secrets.yml"] -->|"SSH<br/>一般ユーザー"| u["DBサーバー<br/>一般ユーザー"]
  u -->|"sudo"| r["root<br/>設定する"]
  r -->|"切り替え"| a["DBの管理者<br/>専用ユーザーを作る"]
```

| 流す場所 | `inventory.ini` の書き方 |
|---|---|
| DBサーバーの中 | `pg01 ansible_connection=local` |
| 別のサーバーから | `pg01 ansible_host=<IP> ansible_user=<一般ユーザー>` |

どちらも、sudoのパスワードを聞かせる `--ask-become-pass` を付ける。

```bash
ansible-playbook -i inventory.ini postgresql.yml --ask-vault-pass --ask-become-pass
```

- 一般ユーザーは、sudoで**全部のコマンド**を実行できる必要がある(RHELなら `wheel` グループに入れる)。
  Ansibleはsudoで動かすコマンドが毎回変わるので、コマンドを絞ったsudoの設定では動かない。
- DBサーバーで手で打つコマンド(確認や復元)は、`sudo -i` でrootになってから打つ。
- 別のサーバーから流すと、`ansible-core` も `secrets.yml` もDBサーバーに置かずに済む。DBサーバーにはSSHの鍵
  (`ssh-copy-id`)とPython 3が要る。流すサーバーが止まっても、バックアップは動き続ける。

## playbookがすること

上から順に進む。途中で失敗したらそこで止まり、直してからもう一度流せば続きも行われる。

| 段階 | タグ | すること | DBへの影響 |
|---|---|---|---|
| 確認 | (いつも) | `secrets.yml` を読む。OS、ディスク、転送の設定を確かめる | 無し |
| 1. ディスク | `disk` | 道具を入れる。空のディスクをフォーマットし、`/backup` にマウントする | 無し |
| 2. スクリプト | `scripts` | OSの `backup_user` を作る。スクリプト、設定、転送用のキー、systemdのserviceを置く | 無し |
| 3. DB | `db` | DBを入れて初期化する。ログを残す設定を足す。専用のDBユーザーを作る | **設定が変わったら再起動** |
| 4. タイマー | `timers` | 1日1回と5分おきのタイマーを動かす。フルが1つも無ければ、すぐに取り始める | 無し |

### 一部だけ流す

初回は全部を流す。2回目からは、タグを付けると、その段階だけを流せる。

```bash
# 例: 時刻を変えた → タイマーだけ
ansible-playbook -i inventory.ini postgresql.yml --ask-vault-pass --tags timers
```

| 変えたもの | タグ |
|---|---|
| 取得の時刻 | `timers` |
| 転送先、キー、再試行、ログを残す日数 | `disk,scripts`(方式を変えると、道具が増えるため) |
| 残す日数 | `scripts,db`(MySQLは再起動する。PostgreSQLは `scripts` だけでよい) |

```bash
# 流さずに、タスクの一覧とタグを見る
ansible-playbook -i inventory.ini postgresql.yml --ask-vault-pass --list-tasks
# 1つずつ、実行するかを聞かれながら進む(y: 実行 / n: 飛ばす / c: 残りを全部)
ansible-playbook -i inventory.ini postgresql.yml --ask-vault-pass --step
```

`--start-at-task` は使わない(最初の `secrets.yml` の読み込みまで飛ばしてしまう)。`--check`(試し実行)には
対応していない。

### 既にDBがあるサーバー

このplaybookは、新しくDBを作る前提。既存のDBに流してもデータは消さないが、**合わない設定を黙って上書きする**ので、
先に次を確かめ、VMのコピーなどで練習してから流す。管理者にパスワードがあるDBに
流せることだけは試したが、**実際に使われているDBでは試験していない。**

| 確かめること | そのまま流せる | 違うとき |
|---|---|---|
| 入れ方と版 | RHEL標準のPostgreSQL 16 / MySQL 8.4 | 途中で止まるか、別のDBがもう1つできる |
| データの場所 | `/var/lib/pgsql/data`、`/var/lib/mysql` | PostgreSQLは、標準の場所に空のDBを新しく作る |
| 管理者 | `postgres`、`root` で接続できる | 管理者の名前を `*_admin_user` に書く。MySQLはパスワードも書く |
| 管理者のパスワード | 無い。または `secrets.yml` に[書いた](#dbの管理者のパスワード) | 途中で止まる(DBの設定を変えて再起動した後)。書いて流し直す |
| PostgreSQLの `archive_command` | 未設定 | 上書きされ、今のログ保存が止まる |
| ポート、`server_id` | 5432、1 | `vars/<DB>.yml` の値に変わる。先に合わせておく |

**設定を変えるので、DBが再起動する。** 使われていない時間に流す。

## 設定と秘密の値

### 設定の場所

| 変えたいもの | ファイル | 変数 |
|---|---|---|
| フルの時刻、ログの間隔 | `vars/<DB>.yml` | `backup_full_schedule`、`backup_log_schedule` |
| 手元に残す日数 | `vars/<DB>.yml` | `backup_retention_days` |
| 転送の方式と接続先 | `vars/common.yml` | `backup_transfer_*`、`backup_s3_*`、`backup_sftp_*` |
| 再試行の回数と間隔 | `vars/common.yml` | `backup_transfer_retry_*` |
| ログファイルを残す日数 | `vars/common.yml` | `backup_log_keep_days` |

### 値の優先順位

次の順に読み、**同じ名前の値は、後に読んだ方が勝つ。**

| 順番 | ファイル | 書くもの |
|---|---|---|
| 1 | `vars/common.yml`、`vars/<DB>.yml` | 元の値。最初から全部書いてある |
| 2 | `secrets.yml` | 上書きしたいものだけ |
| 3 | `secrets-postgresql.yml`、`secrets-mysql.yml` | DBごとに変えたいものだけ。無くてもよい |

- `backup_device` は元の値が空なので、2か3に必ず書く。
- 時刻と残す日数も上書きできる。ただし時刻は2つのDBで元の値が違うので、`secrets.yml` に書くと同じ時刻に重なる。
  `vars/<DB>.yml` か `secrets-<DB>.yml` に書く。
- `backup_db_user` も、DBごとに分けて書く。

### 秘密の値の流れ

ansible-vaultを読むのは**Ansibleだけ**。バックアップのスクリプトは読まない。

1. `secrets.yml` は暗号化されたまま、Ansibleを実行する機械に置く
2. 実行するときに、人がパスワードを入れる。Ansibleがその場で復号する
3. DBサーバーの `/etc/db-backup/` に、**平文で**書く(rootと `backup_user` だけが読める)
4. 夜中のバックアップは3を読む。だから、パスワードは要らない

vaultのパスワードは、どのファイルにも保存されない。**パスワード管理ツールなどに控えておく。** 忘れると
`secrets.yml` は開けないので、作り直して、キーも発行し直す。

## 構成

どのファイルが何をするか、なぜこう作ったかは、[設計書(DESIGN.md)](DESIGN.md)にまとめてある。

## 毎日のバックアップがすること

ログの `step=` に、今どの処理かが出る。

| 順番 | フル(1日1回) | ログ(5分おき) |
|---|---|---|
| 1 | `preflight`: `/backup` がマウントされているか、いじられていないかを見る | 同じ |
| 2 | `backup_full`: 空き容量を見る → 全体を取る → 壊れていないか確かめる | `backup_log`: ログを区切り、書き終わった分を取る |
| 3 | `transfer_full`: まだ送っていないフルを送る | `seal_log`: PostgreSQLだけ。受け取り口から保管庫へ移す |
| 4 | `retention`: 期限を過ぎた分を消す | `transfer_log`: まだ送っていないログを送る |
| 5 | `job`: 全体の成功・失敗を書く | 同じ |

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

バックアップはrootではなく、専用のユーザー `backup_user` が行う。

| | できること | できないこと |
|---|---|---|
| OSの `backup_user` | バックアップの読み書き、MySQLのデータファイルとバイナリログの読み取り | ログイン、sudo、スクリプト・設定・キーの変更、timerの停止 |
| PostgreSQLの `postgresql_backup` | 全体の複製(`REPLICATION`)、WALの切り替え、監視 | 表の作成・変更、設定変更、ユーザー作成 |
| MySQLの `mysql_backup` | すべての表の読み取り、バイナリログの切り替え | 表の作成・変更、ユーザー作成、バイナリログの削除、停止 |

どちらのDBユーザーにもパスワードは無い。OSの `backup_user` がそのホストの中から接続したときだけ使える。

| 場所 | 所有者 | 読める | 書ける・消せる |
|---|---|---|---|
| `/backup/mysql` | backup_user | backup_user | backup_user |
| `/backup/postgresql/{full,log}` | backup_user | backup_user、postgres(復元のため) | backup_user |
| `/backup/postgresql/incoming`(WALの受け取り口) | postgres | 同左とbackup_user | 同左とbackup_user |
| `/var/log/db-backup` | backup_user | backup_user | backup_user |
| `/etc/db-backup`(転送用のキーを含む) | root | backup_user | rootだけ |
| スクリプト、systemdのunit | root | 全員 | rootだけ |

- `full/` と `log/` に、専用ユーザー以外が所有する・書けるファイルがあれば、バックアップを失敗にしてログに出す。
- systemdの制限で、ジョブが書き込めるのは専用領域とログだけにしてある。
- 機密情報はリポジトリに置かない。転送用のキーは暗号化した `secrets.yml` に書く。DBホスト上のキーは平文だが、
  rootと `backup_user` しか読めない。

**この仕組みだけでは防げないこと:**

- rootを取られたら、手元のバックアップもログもtimerも守れない。`backup_user` を取られたら、バックアップとログは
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
- MySQLのMyISAMなど、InnoDB以外の表(取っている間に更新されると、中身がそろわない)
