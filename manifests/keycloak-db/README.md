# keycloak-db

Keycloak用のPostgreSQL。KeycloakをデフォルトのH2(dev-file、移行非サポート)から
PostgreSQLへ移行するために追加した(`manifests/keycloak/` 側の `KC_DB*` 環境変数から参照される)。

## 事前準備

デプロイ前に、認証情報のSecretをkubectlで直接作成しておくこと(GitOpsの管理対象外):

```bash
kubectl create namespace keycloak   # 未作成の場合
kubectl create secret generic keycloak-db-credentials -n keycloak \
  --from-literal=username='keycloak' \
  --from-literal=password='<任意のパスワード>'
```

Keycloak側(`manifests/keycloak/values.yaml`)の`KC_DB_USERNAME`/`KC_DB_PASSWORD`も
このSecretと同じ値を参照するように設定すること。
