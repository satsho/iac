variable "aws_region" {
  description = "リージョン"
  type        = string
  default     = "ap-northeast-1"
}

variable "project_name" {
  description = "リソース名のプレフィックス"
  type        = string
  default     = "iac-poc"
}

variable "timezone" {
  description = "メンテナンスウィンドウのスケジュールを解釈するタイムゾーン(VM側のタイムゾーンはansible/patch-mgmt/vars.ymlで設定)"
  type        = string
  default     = "Asia/Tokyo"
}

# ---------------------------------------------------------------------------
# Patch Manager
# ---------------------------------------------------------------------------

variable "patch_baselines" {
  description = <<-EOT
    環境ごとのパッチベースライン。キーがパッチグループ名(rhel10-<キー>)になる。
    VMのPatchGroupタグ(ansible/patch-mgmt/vars.yml)と一致させること。
    承認方式はどちらか一方を指定する(AWSのUpdatePatchBaseline APIが承認ルール無しの
    更新を受け付けないため、approval_ruleは必ず1つ持たせる必要がある):
      approve_after_days : アドバイザリの日付から N 日経ったパッチを自動承認(0〜360)
      approve_until_date : この日付(YYYY-MM-DD)以前のパッチだけを承認(「testで検証した日付」まで、のように使う)
                          実質的に手動承認だけにしたい場合は、この日付を遠い過去
                          (例: "2000-01-01")にする。これで本物のパッチが自動承認される
                          ことは無くなり、approved_patchesに明示したパッチだけが承認される
                          (何を入れるか目で確認してから承認したい環境向け。collect-patch-complianceの
                          CloudWatch Logs/Grafanaダッシュボードで未適用パッチを確認し、
                          承認するものをapproved_patchesに追記するか、documents/install-now.yamlの
                          AddApprovedPatchesで個別承認する)
    approved_patches / rejected_patches には RHSA-2026:1234 のようなアドバイザリIDやCVE ID、パッケージ名を書ける。
  EOT
  type = map(object({
    approve_after_days = optional(number)
    approve_until_date = optional(string)
    classifications    = optional(list(string), ["Security"])
    severities         = optional(list(string), ["Critical", "Important", "Moderate", "Low"])
    approved_patches   = optional(list(string), [])
    rejected_patches   = optional(list(string), [])
  }))
  default = {
    # test/stg/prodは全て手動承認のみ。appstream等のマイナーバージョンが上がって動かなくなる
    # 事故を避けるため、何が入るかを見てからapproved_patchesに追記する運用にする。
    # approve_until_dateを遠い過去にすることで「絶対に自動承認されない」を表現している
    # (AWS側の制約でapproval_rule自体を無くすことはできないため)。
    # インストールのタイミング自体は従来通りtest-weekly/stg-weekly/prod-weeklyの実行時刻が決める
    # (承認とインストール実行は元々別物なので、「承認してから決まった時刻に入る」はここを変えなくても成立する)。
    test = { approve_until_date = "2000-01-01" }
    stg  = { approve_until_date = "2000-01-01" }
    prod = { approve_until_date = "2000-01-01" }
    # repository/infra用。スキャン(可視化)だけでインストールのウィンドウは置いていない
    mgmt = { approve_after_days = 0 }
  }

  validation {
    condition     = alltrue([for b in values(var.patch_baselines) : (b.approve_after_days == null) != (b.approve_until_date == null)])
    error_message = "approve_after_days と approve_until_date はどちらか一方だけを指定してください。"
  }
}

variable "windows_patch_baselines" {
  description = <<-EOT
    Windows版のpatch_baselines。キーがパッチグループ名(win2025-<キー>)になる。
    RHELとは分類・深刻度のフィルタキーが異なる(CLASSIFICATION: CriticalUpdates/
    SecurityUpdates等、MSRC_SEVERITY: Critical/Important/Moderate/Low。SEVERITYという
    キーはWindowsには無い)。承認方式・approved_patches/rejected_patchesの考え方はRHELと同じ。
  EOT
  type = map(object({
    approve_after_days = optional(number)
    approve_until_date = optional(string)
    classifications    = optional(list(string), ["CriticalUpdates", "SecurityUpdates"])
    severities         = optional(list(string), ["Critical", "Important", "Moderate", "Low"])
    approved_patches   = optional(list(string), [])
    rejected_patches   = optional(list(string), [])
  }))
  default = {
    # Windows業務VMはpatch-test-win 1台だけ(WSUSは廃止、Windows Updateから直接取得)
    test = { approve_after_days = 0 }
  }

  validation {
    condition     = alltrue([for b in values(var.windows_patch_baselines) : (b.approve_after_days == null) != (b.approve_until_date == null)])
    error_message = "approve_after_days と approve_until_date はどちらか一方だけを指定してください。"
  }
}

variable "patch_scan_schedule" {
  description = <<-EOT
    全サーバのパッチスキャン(State Managerの関連付け)のスケジュール。関連付けのcron式はUTC固定なので注意
    (デフォルトはJST 08:00)。test/stg/prod(RHEL+Windows)は毎日7時〜23時だけ起動する
    スケジュールになっている(vars.ymlのvm_schedule_start_calendar/vm_schedule_stop_calendar)ため、
    VMが停止している時間帯(23時〜7時)には設定しないこと。
  EOT
  type        = string
  default     = "cron(0 23 * * ? *)"
}

variable "inventory_schedule" {
  description = <<-EOT
    全サーバのインストール済みパッケージ一覧収集(SSM Inventory)のスケジュール。関連付けのcron式は
    UTC固定(デフォルトはJST 08:15)。patch_scan_scheduleと同じ理由でVM停止時間帯(23時〜7時)には
    設定しないこと。
  EOT
  type        = string
  default     = "cron(15 23 * * ? *)"
}

variable "inventory_crawler_schedule" {
  description = "Inventory/trivyの結果をAthenaでクエリできるようにするGlueクローラのスケジュール(cron式はUTC固定、AWS側だけで完結するのでVMの起動状態は無関係)。毎日のインベントリ収集・trivyスキャンの後に走らせる(デフォルトはJST 09:00)"
  type        = string
  default     = "cron(0 0 * * ? *)"
}

variable "maintenance_windows" {
  description = <<-EOT
    パッチ適用(Install)のメンテナンスウィンドウ。キーがウィンドウ名になる。
    schedule        : cron(分 時 日 月 曜日 年)。timezone変数のタイムゾーンで解釈される
    target_tags     : タグキー => 値リスト。キー同士はAND、値リスト内はOR。
                      PatchGroupタグはOS+環境を一意に表す(rhel10-prod/win2025-prod等)ので、
                      必ずいずれかのキーに含めること(RHEL/Windowsが同じEnvironment値を持つため、
                      PatchGroupが無いとRHEL用・Windows用のウィンドウが互いの対象も拾ってしまう)。
                      例: { PatchGroup = ["rhel10-prod"], App = ["app-a", "app-b"] }
                      → PatchGroup=rhel10-prod かつ App が app-a か app-b
    task_type       : RUN_COMMAND(AWS-RunPatchBaselineを直接実行) / AUTOMATION(ゲート付きRunbookを実行)
    reboot_option   : RebootIfNeeded(自動再起動) / NoReboot(再起動は手動)
    gate            : AUTOMATIONのみ。前段ステージのウィンドウが直近 max_age_hours 以内に成功しており、
                      前段パッチグループに失敗・再起動待ちが残っていなければ実行する
    change_calendars: AUTOMATIONのみ。指定した変更カレンダー(AWSコンソールの「変更カレンダー」画面で
                      作成・編集する運用)が1つでもCLOSEDなら実行しない。省略すれば確認しない
  EOT
  type = map(object({
    description      = string
    schedule         = string
    duration_hours   = optional(number, 3)
    cutoff_hours     = optional(number, 1)
    enabled          = optional(bool, true)
    target_tags      = map(list(string))
    task_type        = string
    reboot_option    = optional(string, "RebootIfNeeded")
    max_concurrency  = optional(string, "1")
    max_errors       = optional(string, "0")
    change_calendars = optional(list(string))
    gate = optional(object({
      windows       = list(string)
      patch_groups  = list(string)
      max_age_hours = optional(number, 72)
    }))
  }))
  default = {
    test-weekly = {
      description = "test: 毎日08:00。承認0日、自動再起動"
      schedule    = "cron(0 8 * * ? *)"
      target_tags = { PatchGroup = ["rhel10-test"] }
      # ゲートは無いが、変更カレンダーのチェックのためAUTOMATION(GatedPatchBaseline、gate未設定)を使う
      task_type     = "AUTOMATION"
      reboot_option = "RebootIfNeeded"
    }
    stg-weekly = {
      description   = "stg: 毎日10:00(testの2時間後)。承認1日、testの成功が前提、自動再起動"
      schedule      = "cron(0 10 * * ? *)"
      target_tags   = { PatchGroup = ["rhel10-stg"] }
      task_type     = "AUTOMATION"
      reboot_option = "RebootIfNeeded"
      gate = {
        windows      = ["test-weekly"]
        patch_groups = ["rhel10-test"]
        # 毎日2時間間隔(test 08:00 → stg 10:00)なので、前日以前の古い成功を拾わないよう
        # 当日分だけを見る短い値にする(週次だった頃の48時間のままだと前日の成功で
        # 素通りしてしまう)。
        max_age_hours = 6
      }
    }
    prod-weekly = {
      description   = "prod: 毎日12:00(stgの2時間後)。承認2日、stgの成功が前提、再起動は手動"
      schedule      = "cron(0 12 * * ? *)"
      target_tags   = { PatchGroup = ["rhel10-prod"] }
      task_type     = "AUTOMATION"
      reboot_option = "NoReboot"
      gate = {
        windows      = ["stg-weekly"]
        patch_groups = ["rhel10-stg"]
        # stg-weeklyと同じ理由(毎日2時間間隔: stg 10:00 → prod 12:00)で短くする。
        max_age_hours = 6
      }
    }
    mgmt-daily = {
      # repository/infraは他ステージ(reposync/rsync元)の前提になる基盤なので、
      # prodと同じく再起動は手動判断にする(自動再起動で予期しないタイミングに
      # reposync等とぶつかるのを避ける)。
      description = "mgmt(repository/infra): 毎日06:00。承認0日、再起動は手動(prodと同じ方針)。他ステージへのゲートは無い(独立)"
      schedule    = "cron(0 6 * * ? *)"
      target_tags = { PatchGroup = ["rhel10-mgmt"] }
      # ゲートは無いが、変更カレンダーのチェックのためAUTOMATION(GatedPatchBaseline、gate未設定)を使う
      task_type     = "AUTOMATION"
      reboot_option = "NoReboot"
    }
    # Windows(Patch Tuesday起点の月次サイクル。RHELの週次とは別系統)。
    # 業務VMはpatch-test-win 1台だけなので、段階展開(test→stg→prod)はせず、
    # ゲート無しの単一ウィンドウにする。
    test-monthly-win = {
      description = "Windows test: 第3火曜 08:00(Patch Tuesday=第2火曜の1週間後)。承認0日、自動再起動"
      schedule    = "cron(0 8 ? * TUE#3 *)"
      target_tags = { PatchGroup = ["win2025-test"] }
      # ゲートは無いが、変更カレンダーのチェックのためAUTOMATION(GatedPatchBaseline、gate未設定)を使う
      task_type     = "AUTOMATION"
      reboot_option = "RebootIfNeeded"
    }
  }

  validation {
    condition     = alltrue([for w in values(var.maintenance_windows) : contains(["RUN_COMMAND", "AUTOMATION"], w.task_type)])
    error_message = "task_type は RUN_COMMAND か AUTOMATION を指定してください。"
  }

  validation {
    condition     = alltrue([for w in values(var.maintenance_windows) : contains(["RebootIfNeeded", "NoReboot"], w.reboot_option)])
    error_message = "reboot_option は RebootIfNeeded か NoReboot を指定してください。"
  }

  validation {
    condition     = alltrue([for w in values(var.maintenance_windows) : w.gate == null || w.task_type == "AUTOMATION"])
    error_message = "gate は task_type = AUTOMATION のウィンドウでのみ使えます。"
  }

  validation {
    condition     = alltrue([for w in values(var.maintenance_windows) : w.change_calendars == null || w.task_type == "AUTOMATION"])
    error_message = "change_calendars は task_type = AUTOMATION のウィンドウでのみ使えます。"
  }
}

# ---------------------------------------------------------------------------
# 通知・承認
# ---------------------------------------------------------------------------

variable "notification_email" {
  description = "パッチ結果の通知と緊急パッチの承認依頼を受け取るメールアドレス。空なら購読を作らない(作成後に届く確認メールのリンクを踏む必要がある)"
  type        = string
  default     = ""
}

