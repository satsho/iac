# パッチ管理検証用VM(家のサーバのKVM)

[`terraform/environments/patch-mgmt`](../../terraform/environments/patch-mgmt/README.md) で検証する
RHEL 10.2 5台(repository / infra / test / stg / prod)とWindows Server 2025 4台
(wsus / test-win / stg-win / prod-win)を、家のサーバの KVM 上に作り、SSH で設定する playbook。
設計(ネットワーク・仮想FW・パッチ適用の流れ)は Terraform 側の README を参照。
Windows側の構築方針(sysprepを使わない等)は[`packer/README.md`](packer/README.md)の
「Windows側の構築方針」を参照。

| ファイル | 内容 |
|---|---|
| [`packer/`](packer/README.md) | Image BuilderのISOから、ゴールデンイメージ(qcow2)を**1回だけ**ビルドする(Packer) |
| `vars.yml` | VM・ネットワーク・タグ・リポジトリ同期の設定(ここを編集する) |
| `site.yml` | VMを作り(まだ無いものだけ)、SSHで全VMの設定を揃える。何度流してもよい |
| `destroy.yml` | VMを消し、SSMのマネージドノードとRHSMの登録を解除する |
| `tasks/kvm-*.yml` | KVMホスト側(ネットワーク、ゴールデンイメージのクローン) |
| `tasks/*.yml`(それ以外) | VMの中(SSH・SSM Agent・RHSM・役割ごとの設定) |
| `templates/` | 仮想FW(nftables)と、VMに置く設定ファイル(reposync・rsync・repoファイルなど) |

## 流れ

VM作成は2段階になっている。**フルのOSインストールはゴールデンイメージを作る時の
1回だけ**で、5台はそれをクローンするだけなので速く、Anacondaのインストーラ絡みの
不具合(「インストールが終わって停止するのを待つ」で止まる等)に当たるリスクも
1回分に減る。

0. **(初回・1回だけ)** [`packer/`](packer/README.md) でゴールデンイメージをビルドする

`site.yml` は3つのplayに分かれている。

1. **KVMホスト**(ローカル実行)
   - 業務VMのネットワーク向けの仮想FW(nftables。許可ドメインだけ外に出す)を用意する
   - libvirtのネットワーク2つを作る(DHCPは使わない。VMのIPはクローン直後・起動前に
     ディスクへ直接書き込む固定IP。dnsmasq 2.90のbind-dynamicのバグで、ホストのLAN側
     DHCPサーバーとポート67を取り合うため)
   - まだ無いVMを、ゴールデンイメージをクローンして作る(フルインストールはしない)
   - 停止状態のVMに、ミラー用データディスクを付けてから起動する
2. **repository / infra**(SSH)
   - SSH鍵の登録、パスワードでのSSHログインの停止、ホスト名・タイムゾーン
   - SSM Agentのインストールと登録(VMごとに使い捨てのアクティベーションを作る)、タグの同期
   - RHSMに登録(ゴールデンイメージは未登録なのでactivation keyが必須)し、リリースを10.2に固定してEUSリポジトリだけを有効にする
   - ミラー用データディスクのマウント、役割ごとの設定(reposync / rsync / httpd)
3. **test / stg / prod**(SSH)
   - リポジトリをinfraのミラーに向ける
   - SSM Agentのインストールと登録、タグの同期(仮想FWで許可したSSMの宛先に直接出る)
   - RHSMに登録する(ゴールデンイメージは未登録なので、activation keyがあれば登録、無ければ警告)

例: `patch-test` の場合、`vars.yml` の `Environment=test, PatchGroup=rhel10-test` が
マネージドノード(`mi-0abc...`)のタグになり、Terraform 側のメンテナンスウィンドウ
(`PatchGroup=rhel10-test`)とパッチグループ(`rhel10-test`)の対象になる。
タグは `vars.yml` を直して `site.yml` を流し直せば、マネージドノード側も書き換わる。
Windows側(`patch-test-win`等)も同じ仕組みで、`PatchGroup=win2025-test`になる。

4. **wsus**(SSH、Windows)
   - SSH鍵の登録、パスワードでのSSHログインの停止、タイムゾーン
   - SSM Agentのインストールと登録(MSIインストーラ、`ssm-agent-windows.yml`)、タグの同期
   - WSUSロールのインストール・コンテンツディレクトリの初期化・同期対象(Windows Server 2025の
     Critical/Security)の設定・全コンピュータ自動承認ルールの作成(`wsus.yml`)
5. **test-win / stg-win / prod-win**(SSH、Windows)
   - Windows UpdateのサーバーをWSUS(`wsus_workload_ip`)に向ける(`workload-windows.yml`)
   - SSM Agentのインストールと登録、タグの同期

## 前提

家のサーバ(KVMホスト)に必要なもの:

- `libvirt` / `qemu-kvm` / `virt-install` / `qemu-img` / `aws`(AWS CLI v2)/ `ansible-core`
- `sshpass`(初回だけ、VMにパスワードでSSHするため)
- CPU が x86-64-v3 に対応していること(RHEL 10 の要件。AVX2 など。playbook で確認する)
- メモリ: RHEL 4GB × 2(repository / infra)+ 2GB × 3(test/stg/prod)、Windows 4GB × 4
  (wsus / test-win / stg-win / prod-win) = 30GB
- ディスク: RHELルート 20GB × 5 + ミラー用データディスク 150GB × 2、Windowsルート 40GB × 4 +
  WSUSコンテンツ用データディスク 100GB × 1(いずれも使った分だけ増える qcow2)
- Image Builder で作った RHEL 10.2 のISO(Red Hat への自動登録あり、ユーザー `sho`(wheel))。
  これは `vars.yml` ではなく、[`packer/`](packer/README.md) でゴールデンイメージを
  ビルドする時にだけ使う(ISO自体はPackerの変数で渡す)
- Windows Server 2025評価版のISO、virtio-win.iso(いずれもWindows版ゴールデンイメージの
  ビルド時にだけ使う。ディスクはide、NICはvirtio-net(NetKVMドライバをautounattend.xmlと
  同じCD-ROMに同梱)。[`packer/README.md`](packer/README.md)の「Windows側の構築方針」参照)
- `osinfo-query os | grep rhel10` で `os_variant` の値が使えることを確認する(古い osinfo-db だと
  `rhel10.0` が無いので、その場合はホストの osinfo-db を更新するか一番近い値にする)。
  Windowsの`os_variant_windows`も同様に`osinfo-query os | grep -i "server 2025"`で確認する
- `hivex` / `ntfs-3g` / `ntfs-3g-libs`(クローンしたWindowsディスクにqemu-nbd経由で
  firstbootスクリプトを注入するのに必要。guestfs-winsupportがRHEL 10向けに無いため、
  virt-customizeは使わずこれらを直接使っている。`tasks/kvm-install-windows.yml`参照)
- playbook を実行するユーザーの SSH 鍵(`vars.yml` の `ssh_public_key_file`)
- `packer`(ゴールデンイメージのビルドに使う。[`packer/README.md`](packer/README.md)参照)

先に Terraform 側を apply しておく(VM が引き受ける IAM ロール `iac-poc-patch-hybrid-node-role` が要る)。

## ISOの置き場所

家のサーバ(KVMホスト)の **`/var/lib/libvirt/images/rhel-10.2-patch-mgmt.iso`** に置く
([`packer/README.md`](packer/README.md)で指定するパス)。

VM を動かすプロセス(qemu)が読めて、SELinux のラベル(`virt_image_t`)も最初から合っている場所なので、
ここに置くのが一番トラブルが少ない。ホームディレクトリなどに置くと、qemu から読めなかったり
SELinux に拒否されたりして、インストールが始まらない。

```bash
# 手元のPCに Image Builder からダウンロードした場合
scp ~/Downloads/<ダウンロードしたISO>.iso home:/tmp/
ssh home
sudo install -o root -g root -m 0644 /tmp/<ダウンロードしたISO>.iso /var/lib/libvirt/images/rhel-10.2-patch-mgmt.iso
sudo restorecon -v /var/lib/libvirt/images/rhel-10.2-patch-mgmt.iso   # SELinuxが有効なホストの場合
rm /tmp/<ダウンロードしたISO>.iso
```

- ファイル名を変えたくない場合は、`vars.yml` の `rhel_install_iso` を実際のパスに直す
- ISO には自動登録用の org ID と activation key、ユーザーのパスワードが入っているので、
  Git にコミットしたり共有フォルダに置いたりしない
- インストールが終わると playbook が VM から ISO を外すので、作り終わったあとは ISO を移動・削除しても
  VM は起動できる(VM を作り直すときにまた必要)

## 実行

```bash
# SSMのアクティベーションを作れるAWSの認証情報(ssm:CreateActivation、ssm:AddTagsToResource、
# iac-poc-patch-hybrid-node-role への iam:PassRole が要る)
export AWS_PROFILE=<管理者のプロファイル>
# ゴールデンイメージは未登録の状態なので、repository/infraの新規作成には必須
# (無いとRHSM登録のタスクで失敗する)。業務VM(test/stg/prod)は無くても進める
# (警告だけ出し、ミラーからのパッチ適用自体はRHSM登録無しでもできる)
export RHEL_ORG_ID='<Org ID>'
export RHEL_ACTIVATION_KEY='<activation key の名前>'

cd ansible/patch-mgmt
ansible-playbook -k -K site.yml   # 初回: -k でVMのSSHパスワード、-K でsudoのパスワードを聞かれる
ansible-playbook -K site.yml      # 2回目以降: 初回に登録したSSH鍵で入る
```

- AWS CLI は playbook を実行したユーザーの認証情報で動かし、`become` しない。root の
  `/root/.aws/credentials` は家のサーバ自身の Hybrid Activation の一時クレデンシャル
  (Route53 などの権限を持つロール)なので、VM の登録には使わない。最初のタスクで
  どの IAM で作成するかを表示するので、意図したものか確認する。
- ISO のパスワードはリポジトリに書かない(`-k` / `-K` で毎回入力する)。
- 鍵を登録したあとは、VM へのパスワードでの SSH ログインを止めている(`ssh_password_authentication: false`)。
  パスワードは `virsh console` からのログインと sudo にだけ使う。

インストール中の画面を見たい場合は、VNC が KVM ホストの 127.0.0.1 で待ち受けているので、
`virsh vncdisplay <VM名>` でポートを確認して SSH トンネル越しに見る。

## SSHで入る

VM は家のサーバの中のネットワークにしか無いので、家のサーバを踏み台にする。
外出先からは Tailscale で家のサーバに入れれば、そのまま VM にも届く。`~/.ssh/config` の例:

```
Host home
  HostName <家のサーバのTailscaleのホスト名>
  User <家のサーバのユーザー>

Host patch-repository
  HostName 192.168.150.10
Host patch-infra
  HostName 192.168.150.11
Host patch-test
  HostName 192.168.151.21
Host patch-stg
  HostName 192.168.151.22
Host patch-prod
  HostName 192.168.151.23
Host patch-wsus
  HostName 192.168.150.12
Host patch-test-win
  HostName 192.168.151.24
Host patch-stg-win
  HostName 192.168.151.25
Host patch-prod-win
  HostName 192.168.151.26

Host patch-wsus patch-test-win patch-stg-win patch-prod-win
  User Administrator

Host patch-*
  User sho
  ProxyJump home
  UserKnownHostsFile ~/.ssh/known_hosts_patch_mgmt
```

(SSH configは上から順に最初にマッチした値を使うので、Windows機の`User Administrator`指定は
`Host patch-*`の`User sho`より前に書くこと)

```bash
ssh patch-test
```

## 脆弱性スキャン(trivy + Athena)

> **現状、trivyのスキャン自体は保留中。** trivyがRHEL 10の脆弱性検知に未対応で、
> `unable to find CPE indices`で失敗する(trivyのメンテナーいわく
> "Trivy currently doesn't support vulnerability detection for Red Hat 10"、
> [trivy-db#435](https://github.com/aquasecurity/trivy-db/issues/435))。
> 対応状況は[trivy#7452](https://github.com/aquasecurity/trivy/issues/7452)で追える。
> trivy本体・スクリプト・SSM Inventory/Resource Data Sync/Glue/Athenaの基盤は
> 用意済みで、`patch-trivy-scan.timer`だけ止めてある。対応されたら
> `tasks/trivy.yml`最後のタスクを`enabled: true`/`state: started`に戻すだけでよい。

全VMのインストール済みパッケージ一覧(SSM Inventory)を、infra上のtrivyで毎日スキャンし、
結果をS3へアップロードする(terraform/environments/patch-mgmtの`inventory.tf`参照)。

- Amazon Inspectorは使わない(オンプレのハイブリッドノードが対象外の可能性があるため)
- 収集: SSM Inventory(`AWS-GatherSoftwareInventory`、全VM対象、毎日)
- スキャン: infra上の`trivy-scan.py`(`patch-trivy-scan.timer`、毎日) が、各VMのInventoryから
  CycloneDX SBOMを組み立てて`trivy sbom`でスキャンし、結果をS3(`s3://<inventory_bucket>/trivy-results/`)へ
- 生のInventoryデータも、AWS標準機能のResource Data SyncでS3(`.../inventory/`)へ自動同期される
- Glueクローラが両方のS3データを毎日クロールしてAthenaから使えるテーブルにする

前提として、Terraform適用後に`terraform output -raw inventory_bucket_name`の値を
`ansible/patch-mgmt/vars.yml`の`inventory_bucket`へ反映してから`site.yml`を流すこと。

### Athenaで見る

```sql
-- 2026年11月2日時点のpatch-repositoryの脆弱性一覧
SELECT vulnerability_id, pkg_name, installed_version, severity
FROM "<terraformのinventory_glue_database>"."trivy_results"
WHERE dt = '2026-11-02' AND instance_id = 'mi-...'
```

(Glueクローラが実行されるまでテーブルは現れない。`terraform apply`直後は
コンソールの「クローラを今すぐ実行」で待たずに試せる)

### QuickSightで見る

QuickSightのTerraform対応は薄いため、コンソールで手動設定する想定:

1. QuickSight → データセット → 新規データセット → Athena
2. Terraformのoutput`inventory_glue_database`のデータベースを選択
3. `trivy_results`テーブルを選び、重大度(severity)別の件数や、インスタンス別の推移をグラフ化する

## 業務VMの起動・停止スケジュール

業務VM(test/stg/prod、RHEL+Windows)は毎日の日中だけ動かし、夜間は停止して
電気代・リソースを節約する(`site.yml`の"Configure the scheduled start/stop of
workload VMs"タスク、`tasks/vm-schedule.yml`)。repository/infra/wsusはミラー同期・SSM中継役
なので対象外とし、常時稼働のままにする。

曜日を問わず毎日動かしているのは、`terraform/environments/patch-mgmt/variables.tf`の
`maintenance_windows`(パッチ適用)も曜日を問わず毎日実行する設定になっており、この稼働時間帯と
必ず重ならせる必要があるため(片方だけ曜日を限定すると、メンテナンスウィンドウが実行される
はずの時間にVMが止まっていて何も起きない、という事態になる)。

実体はKVMホスト自身に仕込まれるsystemdタイマー2つで、ゲストVMの中には一切手を入れない:

- `patch-mgmt-vms-start.timer`(デフォルト毎日7:00): 停止中の対象VMを`virsh start`
- `patch-mgmt-vms-stop.timer`(デフォルト毎日23:00): 稼働中の対象VMを`virsh shutdown`(ACPI正常停止)

対象VM・時刻は`vars.yml`の`vm_schedule_roles`/`vm_schedule_start_calendar`/
`vm_schedule_stop_calendar`で変更できる(`OnCalendar`はKVMホストのタイムゾーン基準)。
スケジュール外で臨時に使いたいときは普段通り`virsh start <VM名>`すればよく、次の
`patch-mgmt-vms-stop.timer`発火時に止められる。状態確認:

```bash
systemctl list-timers 'patch-mgmt-vms-*'
```

## 作り直す・消す

`site.yml` は既にある VM を作り直さない。VM ごと作り直したいときは、その VM を消してから流し直す:

```bash
ansible-playbook -K destroy.yml -e '{"only": ["patch-test"]}'
ansible-playbook -k -K site.yml
```

全部消す:

```bash
ansible-playbook -K destroy.yml                      # VMだけ消す(ミラー用データディスクは残す)
ansible-playbook -K destroy.yml -e wipe_data=true -e remove_networks=true   # 全部消す
```

`destroy.yml` は、VM が動いているうちに Run Command で `subscription-manager unregister` を実行してから
VM を消し、最後に SSM のマネージドノード登録を解除する(known_hosts の古い鍵も消す)。
playbook を使わずに VM を消すと、RHSM のシステムと SSM の `mi-...` が残り続けるので注意。

## うまくいかないとき

| 症状 | 見るところ |
|---|---|
| ゴールデンイメージのビルド(`packer build`)でインストールが終わらず止まる | [`packer/README.md`](packer/README.md)の「前提」を参照。ISO のキックスタートに `reboot` / `poweroff` が無いと、最後に Enter 待ちで止まる |
| SSH がつながらない | `virsh domifaddr <VM名>` で固定IPが見えているか。無ければ `virt-customize`での静的IP書き込み(kvm-install.yml)がVM起動前に済んでいるか確認 |
| repository で EUS のリポジトリを有効にできない | サブスクリプションに EUS が無い可能性(Terraform 側 README の「前提 4.」) |
| 業務VMの SSM 登録・RHSM 登録が失敗する | KVMホストで `journalctl -k \| grep 'patch-mgmt-fw drop:'`(必要な宛先を落としていないか)と `nft list set inet patch_mgmt_fw https_v4`(許可リストに IP が入っているか) |
| 許可リストが空のまま増えない | dnsmasq が SELinux に止められていないか(`ausearch -m avc -ts recent -c dnsmasq`)。playbook は `dnsmasq_use_ipset` を有効にしている |
| SSM の操作が `InvalidSignatureException` などで失敗する | VM の時刻ずれ(`chronyc tracking`)。業務VMは仮想FWで許可した `rhel.pool.ntp.org` に合わせている |
| Windows VMにSSHできない(クローン直後) | firstbootスクリプト(IP設定・コンピュータ名変更)の途中で再起動がかかるタイミングなので、数分待ってから再試行する。`virsh domifaddr <VM名>`でIPが変わっていないか、`virsh console <VM名>`でコンソールから起動状況を確認する |
| Windows VMへのSSHが`Permission denied (publickey,password,keyboard-interactive)`で弾かれる(IPは合っている) | SSH公開鍵の登録(本来はクローン後に`common-windows.yml`がSSH経由で行う想定)は、ゴールデンイメージ自体に鍵を焼き込んでいないと「鍵が無いので最初のSSH接続自体ができない」鶏と卵になる。`templates/windows-firstboot.ps1.j2`がオフライン注入されたfirstbootスクリプトの中で先に鍵を登録するようにしているので、このエラーが出る場合はゴールデンイメージを作り直した直後など、まだこの修正を含むfirstbootスクリプトで起動していない可能性がある |
| Windowsクローンへのfirstboot注入(`kvm-install-windows.yml`)が失敗する | `hivex`/`ntfs-3g`/`ntfs-3g-libs`がKVMホストに入っているか確認する。`qemu-nbd --disconnect /dev/nbd0`で前回の接続が残っていないか確認する(`lsof /dev/nbd0`や`qemu-nbd -c`の多重接続エラーで気づける) |
| WSUSのPowerShellコマンドレットでエラーになる | `UpdateServices`モジュールのAPI(`wsus.yml`)は実機未検証。コマンドレット名・プロパティ名がずれている可能性があるため、WSUS管理コンソール(リモートデスクトップ経由)で該当箇所を手動設定しても進められる |
