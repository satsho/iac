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
    承認方式はどちらか一方を指定する:
      approve_after_days : アドバイザリの日付から N 日経ったパッチを自動承認(0〜360)
      approve_until_date : この日付(YYYY-MM-DD)以前のパッチだけを承認(「testで検証した日付」まで、のように使う)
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
    test = { approve_after_days = 0 }
    stg  = { approve_after_days = 1 }
    prod = { approve_after_days = 2 }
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
    test = { approve_after_days = 0 }
    stg  = { approve_after_days = 1 }
    prod = { approve_after_days = 2 }
    # WSUSサーバ自身(patch-wsus)用。RHEL側のmgmt(patch_baselines)と同じ考え方
    mgmt = { approve_after_days = 0 }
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
        windows       = ["test-weekly"]
        patch_groups  = ["rhel10-test"]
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
        windows       = ["stg-weekly"]
        patch_groups  = ["rhel10-stg"]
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
    # Windows(Patch Tuesday起点の月次サイクル。RHELの週次とは別系統)
    test-monthly-win = {
      description = "Windows test: 第3火曜 08:00(Patch Tuesday=第2火曜の1週間後)。承認0日、自動再起動"
      schedule    = "cron(0 8 ? * TUE#3 *)"
      target_tags = { PatchGroup = ["win2025-test"] }
      # ゲートは無いが、変更カレンダーのチェックのためAUTOMATION(GatedPatchBaseline、gate未設定)を使う
      task_type     = "AUTOMATION"
      reboot_option = "RebootIfNeeded"
    }
    stg-monthly-win = {
      description   = "Windows stg: 第4火曜 08:00(testの1週間後)。承認1日、testの成功が前提、自動再起動"
      schedule      = "cron(0 8 ? * TUE#4 *)"
      target_tags   = { PatchGroup = ["win2025-stg"] }
      task_type     = "AUTOMATION"
      reboot_option = "RebootIfNeeded"
      gate = {
        windows       = ["test-monthly-win"]
        patch_groups  = ["win2025-test"]
        max_age_hours = 240 # 月次サイクルなので週次より余裕を持たせる(約10日)
      }
    }
    prod-monthly-win = {
      description   = "Windows prod: 翌月第1火曜 08:00。承認2日、stgの成功が前提、再起動は手動"
      schedule      = "cron(0 8 ? * TUE#1 *)"
      target_tags   = { PatchGroup = ["win2025-prod"] }
      task_type     = "AUTOMATION"
      reboot_option = "NoReboot"
      gate = {
        windows       = ["stg-monthly-win"]
        patch_groups  = ["win2025-stg"]
        max_age_hours = 336 # 月によってstg(第4火曜)から翌月第1火曜までの間隔が変わるため、最長ケース(約14日)に余裕を持たせる
      }
    }
    mgmt-monthly-win = {
      # patch-wsusはtest-win/stg-win/prod-winの更新元(WSUS)なので、RHEL側のmgmt-dailyと
      # 同じ考え方でprodに合わせ、再起動は手動判断にする。
      description   = "Windows mgmt(patch-wsus): 第2火曜 08:00(Patch Tuesday当日)。承認0日、再起動は手動(prodと同じ方針)。他ステージへのゲートは無い(独立)"
      schedule      = "cron(0 8 ? * TUE#2 *)"
      target_tags   = { PatchGroup = ["win2025-mgmt"] }
      task_type     = "AUTOMATION"
      reboot_option = "NoReboot"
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

