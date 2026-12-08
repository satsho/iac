locals {
  # パッチベースラインのキー(test/stg/prod/mgmt) => パッチグループ名。インスタンスの PatchGroup タグと一致させる
  patch_groups = { for env in keys(var.patch_baselines) : env => "rhel10-${env}" }

  # ベースラインのdescriptionに出す、承認方式の一言説明
  patch_baseline_approval_descriptions = {
    for env, b in var.patch_baselines : env => (
      b.approve_after_days != null ? "approve after ${b.approve_after_days} day(s)" :
      b.approve_until_date != null ? "approve until ${b.approve_until_date}" :
      "manual approval only (approved_patches)"
    )
  }
}

resource "aws_ssm_patch_baseline" "rhel" {
  for_each = var.patch_baselines

  name             = "${local.name}-rhel10-${each.key}"
  description      = "RHEL 10 ${each.key}: ${local.patch_baseline_approval_descriptions[each.key]}"
  operating_system = "REDHAT_ENTERPRISE_LINUX"

  # 承認ルールより優先される明示リスト。緊急パッチ(承認待ち日数を飛ばしたい)はapproved_patchesに、
  # 不具合が判明したパッチの除外はrejected_patchesに、アドバイザリID(RHSA-...)などで書く。
  approved_patches                     = each.value.approved_patches
  approved_patches_enable_non_security = false
  rejected_patches                     = each.value.rejected_patches
  # BLOCK: 他パッケージの依存関係として引き込まれる場合も含めてインストールしない
  rejected_patches_action = "BLOCK"

  # approve_after_days/approve_until_dateがどちらも無い環境(test/stg/prod)は、承認ルール自体を
  # 作らない。approved_patchesに明示したパッチだけが承認される完全手動運用になる。
  dynamic "approval_rule" {
    for_each = (each.value.approve_after_days != null || each.value.approve_until_date != null) ? [1] : []
    content {
      approve_after_days  = each.value.approve_after_days
      approve_until_date  = each.value.approve_until_date
      enable_non_security = false

      patch_filter {
        key    = "CLASSIFICATION"
        values = each.value.classifications
      }

      patch_filter {
        key    = "SEVERITY"
        values = each.value.severities
      }
    }
  }

  # approved_patchesは、install-now(documents/install-now.yaml)がupdate-patch-baseline APIで
  # 直接書き換える対象。Terraformが元のvariables.tfの値に巻き戻してしまわないよう、
  # ここだけ差分検知の対象から外す(初期値はvariables.tfのdefaultで与える)。
  lifecycle {
    ignore_changes = [approved_patches]
  }
}

resource "aws_ssm_patch_group" "rhel" {
  for_each = var.patch_baselines

  baseline_id = aws_ssm_patch_baseline.rhel[each.key].id
  patch_group = local.patch_groups[each.key]
}

# スキャン(不足パッチの検出とコンプライアンス報告)は、インストールとは分けてState Managerで毎日行う。
# メンテナンスウィンドウのゲートチェックや、Patch Managerのダッシュボードはこの結果を見る。
# 1つのターゲットタグに指定できる値は最大5個(AWSの制限)なので、RHEL/Windowsで
# 関連付け自体を分けている(OSが増えるたびに、片方が5個を超えたらさらに分割する)。
resource "aws_ssm_association" "patch_scan" {
  name                = "AWS-RunPatchBaseline"
  association_name    = "${local.name}-daily-scan"
  schedule_expression = var.patch_scan_schedule

  # 作成直後はまだミラーが空でスキャンが失敗するので、スケジュールの時刻まで待たせる
  # (すぐ試したい場合はコンソールの「関連付けを今すぐ適用」で実行する)
  apply_only_at_cron_interval = true

  max_concurrency = "100%"
  max_errors      = "100%"

  parameters = {
    Operation    = "Scan"
    RebootOption = "NoReboot"
  }

  targets {
    key    = "tag:PatchGroup"
    values = values(local.patch_groups)
  }
}
