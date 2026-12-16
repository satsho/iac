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
| `/` | サブネット一覧（使用率・使用中・前回比・空き）。使用率 80% 超は赤、AWS の空き数と集計がずれたら「要確認」。ヘッダーのプルダウンでアカウントを切り替え（選択は Cookie に保存） |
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

## AWS の認証情報と複数アカウント

collector は、実行環境の認証情報（EC2 のインスタンスプロファイル、SSM ハイブリッドノードの `[default]` など）を
「入口」にして、`ASSUME_ROLES` に書いた各アカウントの作業用ロールへ AssumeRole し、アカウントごとに収集します。

```
実行環境のロール（sts:AssumeRole だけ）
   ├─ AssumeRole ─▶ prod の ipam-reader ─▶ Describe*
   ├─ AssumeRole ─▶ dev  の ipam-reader ─▶ Describe*
   └─ AssumeRole ─▶ ...
```

```bash
# /etc/ipam/ipam.env（Podman）または .env（Docker）
ASSUME_ROLES=prod=arn:aws:iam::111111111111:role/ipam-reader,dev=arn:aws:iam::222222222222:role/ipam-reader
```

- `表示名=` は省略できます（その場合はアカウント ID を表示）
- `ASSUME_ROLES` を設定しない場合は、従来どおり実行環境の認証情報のアカウントだけを収集します
- 一部のアカウントで AssumeRole や収集に失敗しても、他のアカウントは保存します。
  画面はアカウントごとに「最後に成功した収集」を表示し、失敗したアカウントは赤い帯で知らせます
- 共有 VPC（RAM）で共有されたサブネットは、所有アカウントの側でだけ数えます（二重計上しない）

### 各アカウントの作業用ロール

既存の作業用ロールを使う場合は、次の 4 つの権限が含まれていれば追加は不要です。

権限ポリシー:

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

信頼ポリシー（実行環境のロールからの AssumeRole を許可）:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "AWS": "arn:aws:iam::<実行環境のアカウントID>:role/<実行環境のロール名>" },
    "Action": "sts:AssumeRole"
  }]
}
```

外部 ID を条件にしている場合は `ASSUME_ROLE_EXTERNAL_ID` に設定します。

### 実行環境のロール

収集先の各ロールに対する `sts:AssumeRole` があれば十分です（EC2 の Describe 権限は不要）。

- **EC2 上で動かす**: コンテナから IMDSv2 に届くように、メタデータの **ホップ制限を 2** にしてください。
  `aws ec2 modify-instance-metadata-options --instance-id i-xxx --http-put-response-hop-limit 2`
- **SSM ハイブリッドノードなど `~/.aws/credentials` を使う**: [quadlet/README-podman.md](quadlet/README-podman.md) を参照
- **Docker で手元の `~/.aws` を使う**: `docker-compose.yml` の collector にある `AWS_PROFILE` と `~/.aws` のマウントのコメントを外します

## その他

| パス | 内容 |
|---|---|
| [grafana/](grafana/README.md) | Grafana のダッシュボードと、DB を Grafana から読む手順 |
| [tools/aws_ip_inventory.py](tools/aws_ip_inventory.py) | DB や Web なしで、同じ内容を Excel に出力する単体スクリプト |

## 公開範囲

画面には社内の IP 構成がそのまま出ます。セキュリティグループで社内 IP からだけ許可するか、
`.env` の `BASIC_AUTH_USER` / `BASIC_AUTH_PASS` で Basic 認証をかけてください（HTTPS は前段の ALB などで終端）。
