# 設計書: PostgreSQL / MySQL のバックアップ

どう作ってあるか、なぜそうしたか、どのファイルが何をするかをまとめる。
使い方は [README.md](README.md)、戻し方は [RESTORE-postgresql.md](RESTORE-postgresql.md) と
[RESTORE-mysql.md](RESTORE-mysql.md)。

1. [要件と実現方法](#1-要件と実現方法)
2. [全体の構成](#2-全体の構成)
3. [ファイルの役割](#3-ファイルの役割)
4. [サーバーの中の配置](#4-サーバーの中の配置)
5. [処理の流れ](#5-処理の流れ)
6. [バックアップの置き方](#6-バックアップの置き方)
7. [ユーザーと権限](#7-ユーザーと権限)
8. [決めたことと理由](#8-決めたことと理由)
9. [失敗したときの設計](#9-失敗したときの設計)
10. [変えたいときに見る場所](#10-変えたいときに見る場所)
11. [限界と未確認のこと](#11-限界と未確認のこと)

## 1. 要件と実現方法

| 要件 | 実現方法 |
|---|---|
| 1日1回のフル | PostgreSQLは `pg_basebackup`、MySQLは `mysqldump` |
| 5分おきのログ | PostgreSQLはWAL、MySQLはバイナリログ |
| 好きな時刻に戻せる(PITR) | フルに、その後のログを順に適用する |
| 手元に3日分 | 専用ディスク `/backup` に置き、期限を過ぎたら消す |
| 別の場所へ送る | S3互換かSFTPを選ぶ。既定は送らない |
| 転送先は14世代 | 転送先の側で消す(この仕組みは、転送先のものを消さない) |
| cronではなくsystemd timer | DBごとに、フル用とログ用のtimerを置く |
| 成功・失敗をログに出す | 1行1イベントで書く。通知は監視側が行う |
| rootで動かさない | 専用のOSユーザーと、専用のDBユーザーで動かす |
| DBを止めない | 取得は、動いているDBから行う |

失うデータの目安(RPO)は、最大で約5分。転送が `none` のままサーバーごと失うと、すべて失う。

## 2. 全体の構成

**入れる係(Ansible)と、毎日動く係(シェルスクリプト)に分かれている。** 入れ終われば、Ansibleは要らない。

```mermaid
flowchart TB
  subgraph A["入れる係: Ansible(人が流したときだけ)"]
    pb["postgresql.yml / mysql.yml"] --> tasks["tasks/*.yml"]
    vars["vars/*.yml<br/>secrets.yml"] --> tasks
    tpl["templates/*<br/>files/*"] --> tasks
  end
  subgraph B["毎日動く係: DBサーバーの中"]
    timer["systemd timer"] --> svc["systemd service<br/>backup_user で起動"]
    svc --> main["db-backup<br/>(入口)"]
    main --> lib["lib/*.sh<br/>取得・転送・世代整理"]
    conf["/etc/db-backup/*<br/>(設定とキー)"] --> main
  end
  tasks -->|"置く"| B
```

## 3. ファイルの役割

### 人が読む・書くもの

| ファイル | 役割 |
|---|---|
| `README.md` | 使い方、設定、監視、セキュリティ |
| `DESIGN.md` | この設計書 |
| `RESTORE-postgresql.md`、`RESTORE-mysql.md` | 復元手順。起きたことから手順を選ぶ表が先頭にある |
| `inventory.example.ini` | どのサーバーに入れるかの見本。`inventory.ini` にコピーして使う |
| `inventory.ini`(自分で作る) | 実際のサーバー。Gitに入れない |
| `secrets.example.yml` | 書ける値の見本。`secrets.yml` にコピーして使う |
| `secrets.yml`(自分で作る) | ディスク名、パスワード、転送先とキー。暗号化する。Gitに入れない |

### 設定の値

| ファイル | 中身 |
|---|---|
| `vars/common.yml` | 両方のDBに共通: 置き場所、OSユーザー名、転送、ログを残す日数 |
| `vars/postgresql.yml` | PostgreSQLだけ: ディスク、日数、時刻、ポート、DBユーザー名、管理者 |
| `vars/mysql.yml` | MySQLだけ: ディスク、日数、時刻、`server_id`、DBユーザー名、管理者 |
| `vars/rhel10.yml` | RHEL 10で決まる値: パッケージ名、データの場所、サービス名。普段は変えない |

同じ名前の値は、`secrets-<DB>.yml` → `secrets.yml` → `vars/` の順に優先する
(詳しくは[README](README.md#値の優先順位))。

### 入れる係(Ansible)

| ファイル | 役割 | タグ |
|---|---|---|
| `postgresql.yml`、`mysql.yml` | 入口。下の4つを順に呼ぶだけ | |
| `tasks/prepare.yml` | `secrets.yml` を読む。OS、名前、転送の設定が正しいか確かめる。道具を入れる | 確認は常に、残りは `disk` |
| `tasks/storage.yml` | 空のディスクだけをフォーマットし、`/backup` にマウントする(`prepare.yml` から呼ぶ) | `disk` |
| `tasks/backup.yml` | OSの専用ユーザーを作る。スクリプト、設定、キー、serviceを置く。DBには触らない | `scripts` |
| `tasks/postgresql.yml` | PostgreSQLを入れ、WALを書き出す設定をし、専用のロールを作る | `db` |
| `tasks/mysql.yml` | MySQLを入れ、バイナリログの設定をし、`root` を守り、専用のアカウントを作る | `db` |
| `tasks/timers.yml` | timerを動かす。フルが1つも無ければ、すぐに取り始める | `timers` |
| `handlers.yml` | 設定が変わったときだけ動く処理(DBの再起動、systemdの再読み込みなど) | |

### 毎日動く係(スクリプト)

| ファイル | 役割 |
|---|---|
| `files/db-backup` | 入口。設定を読み、専用ユーザーに切り替え、処理の順番を決める |
| `files/lib/common.sh` | 共通の部品: ログ出力、失敗の扱い、二重起動の防止、再試行、始める前の確認、フル取得の共通の流れ |
| `files/lib/postgresql.sh` | PostgreSQLの取得: フル、WALの切り替え、受け取り口から保管庫への移動 |
| `files/lib/mysql.sh` | MySQLの取得: フル、バイナリログの切り替えとコピー |
| `files/lib/transfer.sh` | 転送の共通部分: まだ送っていないものを選び、送信済みの印を付ける |
| `files/lib/transfer-s3.sh` | 転送の方式: S3互換 |
| `files/lib/transfer-sftp.sh` | 転送の方式: SFTP |
| `files/lib/retention.sh` | 期限を過ぎたものを、手元から消す |
| `files/pg-archive-wal` | PostgreSQLが、WALを1つ書き終えるたびに呼ぶ。圧縮して受け取り口に置く |

### 値を埋めて置くもの(テンプレート)

| ファイル | 役割 |
|---|---|
| `templates/backup.conf.j2` | スクリプトが読む設定 |
| `templates/s3-credentials.j2` | S3互換のキー |
| `templates/sftp-key.j2`、`templates/sftp-known-hosts.j2` | SFTPの秘密鍵と、接続先が本物か確かめるための公開鍵 |
| `templates/postgresql.conf.j2` | PostgreSQLに足す設定(WALの書き出し) |
| `templates/mysql-server.cnf.j2` | MySQLに足す設定(バイナリログ) |
| `templates/mysql-client.cnf.j2` | MySQLにつなぐときのユーザー名とソケット |
| `templates/postgresql-backup-role.sql.j2` | PostgreSQLの専用ロールを作るSQL |
| `templates/mysql-backup-user.sql.j2` | MySQLの専用アカウントと、ログを切り替える手続きを作るSQL |
| `templates/db-backup-full@.service.j2`、`templates/db-backup-log@.service.j2` | スクリプトを専用ユーザーで、書ける場所を絞って動かす |
| `templates/db-backup-full.timer.j2`、`templates/db-backup-log.timer.j2` | いつ動かすか |
| `templates/logrotate.j2` | ログファイルの入れ替え |

## 4. サーバーの中の配置

`<DB>` は `postgresql` か `mysql`。サーバーには、入れたDBの分だけ置く。

| サーバーの中の場所 | 元のファイル | 役割 |
|---|---|---|
| `/usr/local/sbin/db-backup` | `files/db-backup` | 入口 |
| `/usr/local/lib/db-backup/*.sh` | `files/lib/*.sh` | 部品 |
| `/usr/local/bin/pg-archive-wal` | `files/pg-archive-wal` | WALの書き出し(PostgreSQLだけ) |
| `/etc/db-backup/backup-<DB>.conf` | `backup.conf.j2` | 設定 |
| `/etc/db-backup/mysql.cnf` | `mysql-client.cnf.j2` | 接続の設定(MySQLだけ) |
| `/etc/db-backup/s3-credentials-<DB>` | `s3-credentials.j2` | キー(`s3` のときだけ) |
| `/etc/db-backup/sftp-key-<DB>`、`sftp-known-hosts-<DB>` | `sftp-*.j2` | 鍵(`sftp` のときだけ) |
| `/etc/systemd/system/db-backup-{full,log}@.service` | `db-backup-*@.service.j2` | 動かし方 |
| `/etc/systemd/system/db-backup-{full,log}@<DB>.timer` | `db-backup-*.timer.j2` | 時刻 |
| `/etc/logrotate.d/db-backup` | `logrotate.j2` | ログの入れ替え |
| `/etc/tmpfiles.d/db-backup.conf` | `tasks/backup.yml` の中 | 起動のたびに `/run/db-backup` を作る |
| `/var/lib/pgsql/data/db-backup.conf` | `postgresql.conf.j2` | PostgreSQLに足す設定 |
| `/etc/my.cnf.d/zz-db-backup.cnf` | `mysql-server.cnf.j2` | MySQLに足す設定 |
| `/backup` | 専用ディスク | バックアップ |
| `/var/log/db-backup` | | 結果のログと、コマンドの出力 |
| `/run/db-backup` | | 二重起動を防ぐロック |

既にあるファイルに足すものは4つ。`/etc/fstab`(`/backup` のマウント)と、PostgreSQLの `postgresql.conf`(1行)、
`pg_hba.conf`、`pg_ident.conf`(専用ロールの接続の決まり)。

## 5. 処理の流れ

### スクリプトの呼び出し関係

```mermaid
flowchart LR
  main["db-backup"] --> pre["preflight<br/>common.sh"]
  pre --> get["取得<br/>postgresql.sh / mysql.sh"]
  get --> tr["転送<br/>transfer.sh"]
  tr --> how["transfer-s3.sh<br/>または transfer-sftp.sh"]
  tr --> ret["世代整理<br/>retention.sh(フルのときだけ)"]
  ret --> fin["結果を書く<br/>common.sh"]
```

どの処理も、`common.sh` の `run_step` を通して動く。`run_step` が、所要時間と成功・失敗をログに書く。

### フル(1日1回)

1. `preflight`: `/backup` がマウントされているか、所有者や権限が変わっていないかを確かめる
2. 前回の書きかけ(`*.partial`)を消し、前回のフルの1.2倍の空きがあるかを確かめる
3. `<取得時刻>.partial` に書き出す
   - PostgreSQL: `pg_basebackup` で全体を複製する
   - MySQL: `mysqldump` で全データベースをSQLに書き出す。その瞬間のバイナリログの位置も記録する
4. 圧縮が壊れていないかを確かめ、`SHA256SUMS` を作り、`.partial` を外して完成とする
5. まだ送っていないフルを送る
6. 期限を過ぎたものを消す

### ログ(5分おき): PostgreSQL

```mermaid
sequenceDiagram
  participant P as PostgreSQL
  participant I as incoming/(受け取り口)
  participant J as db-backup(ログ)
  participant L as log/(保管庫)
  P->>I: WALが1つたまるたびに pg-archive-wal が置く
  J->>P: いま書きかけのWALを区切って
  P->>I: 区切った分を置く
  J->>I: 全部そろうまで待つ(最大120秒)
  J->>L: 壊れていないか確かめて移す
```

### ログ(5分おき): MySQL

```mermaid
sequenceDiagram
  participant M as MySQL
  participant J as db-backup(ログ)
  participant L as log/(保管庫)
  J->>M: 前回から書き込みはあった?
  J->>M: あれば、バイナリログを切り替えて
  J->>M: まだ取っていないファイルを読む(書き込み中の最後の1つは除く)
  J->>L: 壊れていないか確かめ、圧縮して置く
```

どちらも、このあとに未送信のログを送る。

## 6. バックアップの置き方

```
/backup/<DB>/
  full/<取得を始めた時刻(UTC)>/     例: 20261223T171000Z
    base.tar.zst、pg_wal.tar.zst、backup_manifest     PostgreSQL
    full.sql.zst、config.tar.zst                     MySQL
    backup.info       ホスト名、系列ID、DBの版。MySQLはログの開始位置も
    SHA256SUMS        チェックサム
    .sent             転送済みの印
  log/<系列ID>/
    <WALやバイナリログの名前>.zst
    .sent/            転送済みの印
  incoming/           WALの受け取り口(PostgreSQLだけ)
```

- **系列ID**は、DBを作り直すたびに変わる番号(PostgreSQLは system identifier、MySQLは `server_uuid`)。作り直すと
  ログの連番が1に戻るので、分けておかないと前のログを上書きしてしまう。
- 転送先も同じ形で、`<prefix>/{full,log}/<DB>/<ホスト>/` の下に置く。

### 消し方

「過去3日の好きな時点に戻せる」を守るように消す。3日前に戻すには、**それより前に取ったフル**が要る。

- フル: 期限(3日)より古いもののうち、一番新しい1つは残し、それより古いものを消す。手元には最大4つ
- ログ: 残したフルのうち、一番古いものより前のログを消す。PostgreSQLの `*.history`(復元で要る小さなファイル)は残す
- 転送を使うときは、送れていないものを消さない

## 7. ユーザーと権限

| ユーザー | どこ | 使うもの | 権限 |
|---|---|---|---|
| root(sudo) | OS | Ansibleを流すとき、復元するとき | すべて |
| `backup_user` | OS | 毎日のスクリプト | バックアップとログの読み書き。ログイン不可、sudo無し |
| `postgres`、`root` | DB | Ansibleが専用ユーザーを作るとき | 管理者 |
| `postgresql_backup` | DB | 毎日のスクリプト | 複製、監視、WALの切り替え |
| `mysql_backup` | DB | 毎日のスクリプト | 全表の読み取り、バイナリログの切り替え |

専用のDBユーザーにパスワードは無い。OSの `backup_user` が、同じサーバーの中からソケットで接続したときだけ通す
(PostgreSQLは `peer` と `pg_ident.conf`、MySQLは `auth_socket`)。詳しくは
[README](README.md#誰で接続するか)と[セキュリティ](README.md#セキュリティ)。

## 8. 決めたことと理由

| 決めたこと | 理由 | 引き換えにしたこと |
|---|---|---|
| 入れる係はAnsible、毎日の係はシェル | 何度流しても同じ結果になる。毎日の係は、余計な道具が無くても動く | 入れる機械に `ansible-core` が要る |
| 取得はDBに付属のツール | 外部のリポジトリが要らない | 増分バックアップなどの機能は無い |
| MySQLは `mysqldump` | データが小さい前提。中身がSQLなので扱いやすい | 大きくなると、戻すのが遅い |
| 転送の方式を1ファイルずつに分ける | 転送先が決まっていない。後から足せる | |
| 送信済みの印を手元に置く | 転送先を見に行かないので、書き込みだけのキーで足りる | 転送先で消えても気づかない |
| `SHA256SUMS` を最後に送る | 転送先にこれがあれば、全部そろっていると分かる | |
| 転送先のものは消さない | DBサーバーを乗っ取られても、消す権限が無い | 転送先の側で、消す仕組みが要る |
| WALの受け取り口と保管庫を分ける | PostgreSQLを乗っ取られても、保管庫のものは変えられない | 最大5分、受け取り口にとどまる |
| MySQLの専用ユーザーに `RELOAD` を渡さない | サーバー側のバイナリログを全部消せてしまう。切り替えだけの手続きを呼ばせる | 手続きが1つ増える |
| ログは、書き込みがあったときだけ区切る | 空のファイルが1日288個できるのを防ぐ | |
| ロックを `/run/db-backup` に置く | 誰でも書ける場所だと、横取りしてバックアップを止められる | |

## 9. 失敗したときの設計

考え方は3つ。**1つ失敗しても残りは続ける。送れていないものは消さない。必ずログに残す。**

| 起きたこと | 動き |
|---|---|
| `/backup` が外れている、所有者や権限が変わっている | 何もせずに失敗にする |
| フルの空きが足りない | フルを取らずに失敗にする。転送と世代整理は続ける(整理で空きができる) |
| 途中で止まった | 書きかけは `.partial` や `.tmp` のまま。完成品と混ざらず、あとで消す |
| 転送に失敗した | 3回まで試し、だめなら次回に送り直す |
| 前の回がまだ動いている | 始めずに `SKIPPED` と書く |
| MySQLのフルが、長いクエリに60秒待たされた | あきらめて失敗にする(更新を止め続けないため) |
| WALが120秒以内にそろわない | 失敗にする。WALはPostgreSQLの側に残り、書き出しは続けられる |
| 時間切れ(フル12時間、ログ30分)、停止 | 失敗と書いて終わる |
| サーバーが止まっていて、フルの時刻を過ぎた | 起動したあとにすぐ取る |

ログの形と、監視する条件は[README](README.md#ログ監視が拾う場所)にある。

## 10. 変えたいときに見る場所

| 変えたいこと | 直すファイル |
|---|---|
| 時刻、残す日数 | `vars/<DB>.yml` |
| 転送先 | `secrets.yml` |
| 転送の方式を足す | `files/lib/transfer-<方式>.sh` を作る。`tasks/backup.yml`(置くファイルの一覧)、`tasks/prepare.yml`(方式の名前と確認)、`vars/common.yml` と `vars/rhel10.yml`(設定、道具、キー)、`templates/backup.conf.j2` に足す |
| 取り方 | `files/lib/<DB>.sh`。戻し方も変わるので `RESTORE-<DB>.md` も直す |
| DBユーザーの権限 | `templates/*.sql.j2`。MySQLは `vars/rhel10.yml` の `mysql_backup_expected_grants` も直す |
| 処理の順番 | `files/db-backup` |
| ログの形 | `files/lib/common.sh` の `log`。監視の条件も直す |
| OSの版 | `vars/rhel10.yml` にならって作り、`postgresql.yml`、`mysql.yml`、`tasks/prepare.yml` を直す |

直したら、`ansible-lint` と `shellcheck` を通し、検証機で取得と復元を試す。

## 11. 限界と未確認のこと

**この設計ではできないこと**

- 数分で復旧すること。フルを戻してログを適用する時間がかかる。必要ならレプリカを使う
- 1つのデータベースだけを取ること。戻すときは、別のインスタンスに全部戻してから、要る表を取り出す
- 手元のバックアップの暗号化。必要なら、ディスクをLUKSにする
- 失敗の通知。ログを監視する仕組みが別に要る

**まだ確かめていないこと**

- RHEL 10の実機での、今の版の動作(Rocky Linux 10.3のコンテナでは確認済み)
- 実際の転送先への転送(S3互換サーバーとOpenSSHのSFTPサーバーを使った試験では確認済み。ただし、
  `mysqldump` で取ったフルの転送は未確認)
- 本番と同じ量のデータでの、取得と復元にかかる時間
- 本番で使われているDBへの適用
