# RHEL + Podman（Quadlet）で動かす

docker compose の代わりに、Quadlet で systemd のサービスとして動かします。
収集は常駐させず、`ipam-collector.timer` が毎時 5 分にコンテナを1回だけ起動します。

認証情報が期限切れ・未設定のときは失敗にせず「スキップ」として記録し、画面に黄色の帯で表示します。
起動直前に `ipam-export-aws-creds.sh` が `/root/.aws/credentials` の `[default]` だけを
`/run/ipam/credentials`（コンテナのユーザー uid 10001 だけが読める）に写すので、
他のプロファイルはコンテナに渡りません。

| ファイル | 置き場所 | 役割 |
|---|---|---|
| `ipam.network` / `ipam-db.volume` | `/etc/containers/systemd/` | ネットワークとDBボリューム |
| `ipam-db.container` | 同上 | PostgreSQL（常駐） |
| `ipam-web.container` | 同上 | Web 画面（常駐、:8080） |
| `ipam-collector.container` | 同上 | 収集（1回実行して終了） |
| `ipam-collector.timer` | `/etc/systemd/system/` | 毎時 5 分に収集を起動 |
| `ipam-collector.path` | `/etc/systemd/system/` | （任意）認証情報の更新を検知して収集を起動 |
| `ipam-export-aws-creds.sh` | `/opt/ipam/quadlet/` | `[default]` だけをコンテナ用に写す |
| `ipam.env.example` | `/etc/ipam/ipam.env` | パスワードなどの設定 |

前提: RHEL 9.3 以降（Podman 4.6 以降）。rootful（root の systemd）で動かす手順です。

## 手順

```bash
# 1. 配置
sudo mkdir -p /opt/ipam
sudo cp -r app db quadlet /opt/ipam/
sudo chmod 755 /opt/ipam/quadlet/ipam-export-aws-creds.sh

# 2. イメージを用意（初回の pull は systemd の起動タイムアウトに収まらないことがあるので先に取る）
sudo podman pull docker.io/library/postgres:16
sudo podman build -t localhost/ipam-app:latest /opt/ipam/app

# 3. 設定ファイル（POSTGRES_PASSWORD と DATABASE_URL のパスワードを同じ値に。引用符は付けない）
sudo install -d -m 700 /etc/ipam
sudo install -m 600 /opt/ipam/quadlet/ipam.env.example /etc/ipam/ipam.env
sudo vi /etc/ipam/ipam.env

# 4. Quadlet と timer を配置
sudo cp /opt/ipam/quadlet/*.container /opt/ipam/quadlet/*.network \
        /opt/ipam/quadlet/*.volume /etc/containers/systemd/
sudo cp /opt/ipam/quadlet/ipam-collector.timer /etc/systemd/system/

# 5. 書式チェック（エラーが出なければ OK）
sudo /usr/libexec/podman/quadlet -dryrun > /dev/null

# 6. 起動
sudo systemctl daemon-reload
sudo systemctl start ipam-db ipam-web
curl -s localhost:8080/healthz                # ok なら Web → DB まで通っている
sudo systemctl start ipam-collector           # 初回の収集
sudo systemctl enable --now ipam-collector.timer

# 7. ポートを開ける
sudo firewall-cmd --permanent --add-port=8080/tcp && sudo firewall-cmd --reload
```

Quadlet で作ったサービスは `systemctl enable` できません（生成されたユニットのため）。
自動起動は `.container` の `[Install]` に書いてあるので、`daemon-reload` だけで有効になります。

## 運用コマンド

```bash
systemctl list-timers ipam-collector.timer    # 次回の実行時刻
sudo systemctl start ipam-collector           # 今すぐ取り直す
journalctl -u ipam-collector -n 50 -o cat     # 収集のログ（行が2回ずつ出るのは表示上の重複）
journalctl -u ipam-web -f                     # Web のログ

# アプリを更新したとき
sudo podman build -t localhost/ipam-app:latest /opt/ipam/app
sudo systemctl restart ipam-web
```

## AWS の認証情報

必要な権限と複数アカウントの設定（`ASSUME_ROLES`）は `../README.md` を参照してください。
ここでは、実行環境の認証情報をコンテナに渡す方法を説明します。

- **SSM ハイブリッドアクティベーション済みのサーバ**: SSM Agent が `/root/.aws/credentials` の `[default]` に
  ロールの一時認証情報を書き込み、自動で更新し続けます。ロールに 4 つの権限を足せば、そのまま動きます。
- **MFA などで手動ログインする一時認証情報**: セッションが切れている間は毎時スキップになります。
  `ipam-collector.path` を有効にすると、`credentials` が更新された（ログインし直した）直後に収集します。
  SSM Agent が自動更新する環境では、更新のたびに走るので有効にしないでください。

  ```bash
  sudo cp /opt/ipam/quadlet/ipam-collector.path /etc/systemd/system/
  sudo systemctl daemon-reload && sudo systemctl enable --now ipam-collector.path
  ```

- **`[default]` 以外のプロファイルを使う**: `ipam-collector.container` の `[Service]` に
  `Environment=AWS_SOURCE_PROFILE=<名前>` を足します。
- **EC2 上で動かす**: インスタンスプロファイルを使えます。コンテナはブリッジ越しに IMDS へアクセスするので、
  メタデータの**ホップ制限を 2** にしてください
  （`aws ec2 modify-instance-metadata-options --instance-id i-xxx --http-put-response-hop-limit 2`）。

`/root/.aws` をそのままマウントしないのは、ディレクトリが root しか読めない（750/640）ため、
uid 10001 のアプリからは「ファイルがない」ように見えて `ProfileNotFound` になるからです。

## トラブルシューティング（実際にはまったもの）

| 症状 | 原因 | 対処 |
|---|---|---|
| `aardvark-dns failed to start` / `failed to bind udp listener on 10.89.0.1:53` | `named` が `listen-on { any; }` で、新しくできた Podman のブリッジの 53 番を先に取る | `named.conf` の `listen-on` に `!10.88.0.0/16; !10.89.0.0/16;` を `any;` より上に足す。または `/etc/containers/containers.conf` の `[network]` に `dns_bind_port = 5353` |
| `unable to find network with name or ID ipam` | `podman network rm ipam` したが、`ipam-network.service` は oneshot なので作り直されない | `systemctl restart ipam-network.service` |
| `/healthz` が `Internal Server Error`、ログに `password authentication failed` | `ipam.env` の `DATABASE_URL` のパスワードが `POSTGRES_PASSWORD` と違う | URL 側を合わせる。DB は初回起動時のパスワードで作られるので、`POSTGRES_PASSWORD` を後から変えた場合はボリュームを作り直す |
| `ProfileNotFound: The config profile (default) could not be found` | コンテナのユーザーが `/root/.aws` を読めない | 上記の `ipam-export-aws-creds.sh` 方式を使う |
| `UnauthorizedOperation ... ec2:DescribeVpcs` | 認証は通っているが、ロールに Describe 権限がない | ロールに 4 つの権限を付ける |
| 起動直後に `ipam-db` が失敗し、ログが image pull で終わっている | 初回の pull が systemd のタイムアウトを超えた | 先に `podman pull` しておく |

## Grafana から参照する

`../grafana/README.md` を参照してください。

## podman-compose を使う場合

`docker-compose.yml` は Podman でも動くように、イメージ名を `docker.io/...` の完全修飾名にし、
マウントに `:Z` を付けてあります。`podman-compose up -d --build` でも起動できます。
ただし、サーバ再起動後の自動起動や定期実行の管理を考えると、Quadlet のほうが RHEL では扱いやすいです。
