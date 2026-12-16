# AWS IP 管理表

サブネットと ENI から、どの IP が使われていて、どこが空いているかを定期的に集計して Web で表示します。

```
┌───────────┐   定期実行   ┌────────┐
│ collector │──Describe──▶│  AWS   │
│ (Python)  │             └────────┘
└─────┬─────┘
      │ INSERT
┌─────▼─────┐   SELECT    ┌──────────┐
│ PostgreSQL│◀────────────│   web    │◀── ブラウザ :8080
└───────────┘             │ (FastAPI)│
                          └──────────┘
```

- **web**: 読み取り専用。AWS の認証情報は持たない
- **collector**: Docker では常駐して毎日 `RUN_AT`（既定 03:00 JST）に収集。Podman（Quadlet）では systemd の timer で毎時1回起動。
  認証情報が期限切れ・未設定のときは失敗にせず「スキップ」として記録する
- **db**: スナップショットを `RETENTION_DAYS`（既定 30 日）分保持し、一覧で前回比の増減を出す

## 画面

| URL | 内容 |
|---|---|
| `/` | サブネット一覧（使用率・使用中・前回比・空き）。使用率 80% 超は赤、AWS の空き数と集計がずれたら「要確認」 |
| `/subnet/<id>` | IP マップ（/22 以下は 1 マス 1 IP、それより大きいサブネットはブロック単位）、空き範囲、使用中 IP の一覧 |
| `/search?q=` | IP・ENI ID・インスタンス ID/名・説明・パブリック IP で検索 |
| `/healthz` | ヘルスチェック |

## 起動

RHEL + Podman の場合は [quadlet/README-podman.md](quadlet/README-podman.md) を参照（systemd の timer で毎時実行）。

Docker の場合:

```bash
cp .env.example .env    # DB_PASSWORD と AWS_REGIONS を編集
docker compose up -d --build
```

すぐ取り直したいとき:

```bash
docker compose run --rm collector python collector.py --once
```

## AWS の認証情報

collector に必要な権限は読み取りの4つだけです。

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["ec2:DescribeVpcs", "ec2:DescribeSubnets",
               "ec2:DescribeNetworkInterfaces", "ec2:DescribeInstances"],
    "Resource": "*"
  }]
}
```

- **EC2 上で動かす（推奨）**: 上のポリシーを付けたインスタンスプロファイルを使います。
  コンテナから IMDSv2 に届くように、メタデータの **ホップ制限を 2** にしてください。
  `aws ec2 modify-instance-metadata-options --instance-id i-xxx --http-put-response-hop-limit 2`
- **手元で動かす**: `docker-compose.yml` の collector にある `AWS_PROFILE` と `~/.aws` のマウントのコメントを外します。

## その他

| パス | 内容 |
|---|---|
| [grafana/](grafana/README.md) | Grafana のダッシュボードと、DB を Grafana から読む手順 |
| [tools/aws_ip_inventory.py](tools/aws_ip_inventory.py) | DB や Web なしで、同じ内容を Excel に出力する単体スクリプト |

## 公開範囲

画面には社内の IP 構成がそのまま出ます。セキュリティグループで社内 IP からだけ許可するか、
`.env` の `BASIC_AUTH_USER` / `BASIC_AUTH_PASS` で Basic 認証をかけてください（HTTPS は前段の ALB などで終端）。
