# Grafana で表示する

ipam の PostgreSQL を Grafana のデータソースとして直接読みます。
傾向と通知は Grafana、IP 単位の詳細（IP マップ）は ipam の Web 画面、という分担です。

`aws-ipam-dashboard.json` のパネル:

- 上部の変数 `アカウント` で対象アカウントを選択（複数選択・All 可）
- サブネット数 / 使用中 IP / 空き IP / 最終更新からの経過時間（最も古いアカウント基準。3h でオレンジ、25h で赤）
- サブネット一覧（使用率ゲージ。サブネット名のリンクで ipam の IP マップを開く）
- 使用中 IP の推移（サブネット別の時系列）
- 使用中 IP の一覧

## 1. 読み取り専用ユーザーを作る

```bash
podman exec -it ipam-db psql -U ipam ipam -c "
CREATE ROLE grafana LOGIN PASSWORD 'xxxx';
GRANT USAGE ON SCHEMA public TO grafana;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO grafana;"
```

複数アカウント対応で増えたテーブル `snapshot_accounts` には、アプリの起動時に自動で SELECT 権限を付けます。

## 2. DB のポートを公開して、接続元を絞る

`/etc/containers/systemd/ipam-db.container` の `[Container]` に追記して再起動します。

```ini
PublishPort=192.168.1.100:5432:5432
```

`pg_hba.conf`（DB ボリューム内）の最後の `host all all all scram-sha-256` を次の 3 行に置き換え、
`SELECT pg_reload_conf();` で反映します。

```
host ipam grafana 10.89.0.1/32 scram-sha-256
host ipam ipam    10.89.0.0/24 scram-sha-256
host all  all     all          reject
```

- 同じホストの k3s/RKE2 上の Grafana Pod から接続すると、flannel の masquerade で
  接続元は Pod IP ではなく **Podman のブリッジのゲートウェイ（10.89.0.1）** に見えます。
  拒否されたときは `podman logs ipam-db 2>&1 | grep 'no pg_hba.conf entry'` に実際の接続元が出ます。
- `10.89.0.1` はホスト経由のポートフォワード全般の見え方なので、pg_hba だけでは LAN の他端末と区別できません。
  `grafana` は SELECT のみ、書き込みできる `ipam` ユーザーはホスト経由では接続不可、という線引きです。
  LAN から完全に遮断したい場合は、`PublishPort=10.42.1.1:5432:5432` のように Pod からしか届かない
  アドレスで待ち受け、Grafana の接続先もそこにします。
- Podman で公開したポートは firewalld のゾーンのルールを通らないことがあるので、
  firewalld だけで接続元を絞れたと思わないこと（`nc -zv` で許可していない端末から確認する）。

## 3. データソースとダッシュボード

1. Grafana で PostgreSQL のデータソースを追加（Host `192.168.1.100:5432`、DB `ipam`、User `grafana`、TLS `disable`）
2. Dashboards → New → Import で `aws-ipam-dashboard.json` を読み込み、データソースを選ぶ
3. IP マップへのリンク先は、ダッシュボードの変数 `ipam_url` で変更する

Grafana 10.x 前半以前は PostgreSQL のプラグイン ID が `postgres` なので、
JSON 内の `grafana-postgresql-datasource` を置き換えてからインポートしてください。
