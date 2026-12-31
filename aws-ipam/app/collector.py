"""
AWS から集計して DB に保存する。

  python collector.py --once   … 1回だけ実行
  python collector.py          … 毎日 RUN_AT（既定 03:00）に実行し続ける

環境変数:
  DATABASE_URL     postgresql://ipam:ipam@db:5432/ipam
  AWS_REGIONS      ap-northeast-1,us-east-1（カンマ区切り。全アカウント共通）
  ASSUME_ROLES     収集先アカウントの作業用ロール（カンマ区切り。「表示名=ロールARN」または「ロールARN」）
                   例: prod=arn:aws:iam::111111111111:role/ipam-reader,dev=arn:aws:iam::222222222222:role/ipam-reader
                   未設定なら、実行環境の認証情報のアカウントだけを収集する（従来どおり）
  ASSUME_ROLE_EXTERNAL_ID  信頼ポリシーで外部 ID を要求している場合に指定
  ASSUME_ROLE_SESSION_NAME  既定 ipam-collector（CloudTrail に残る名前）
  RUN_AT           03:00
  TZ_NAME          Asia/Tokyo
  RETENTION_DAYS   30（これより古いスナップショットは削除）
  MIN_INTERVAL_HOURS  0（前回の成功からこの時間が経つまでは取り直さない。0 なら毎回取る）

実行環境の認証情報がない・期限切れのときは失敗にせず「スキップ」として記録し、終了コード 0 で終わる。
一部のアカウントで AssumeRole や収集に失敗しても、他のアカウントは保存する。
画面はアカウントごとに「最後に成功した収集」を表示するので、失敗したアカウントは前回の値のまま残る。
"""
import datetime as dt
import os
import sys
import time
import traceback
from zoneinfo import ZoneInfo

import boto3
import psycopg
from botocore.exceptions import (ClientError, NoCredentialsError,
                                 PartialCredentialsError, ProfileNotFound)

from inventory import analyze, collect, tag_name
from schema import ensure_schema

DSN = os.environ.get("DATABASE_URL", "postgresql://ipam:ipam@localhost:5432/ipam")
REGIONS = [r.strip() for r in os.environ.get("AWS_REGIONS", "ap-northeast-1").split(",") if r.strip()]
RUN_AT = os.environ.get("RUN_AT", "03:00")
TZ = ZoneInfo(os.environ.get("TZ_NAME", "Asia/Tokyo"))
RETENTION_DAYS = int(os.environ.get("RETENTION_DAYS", "30"))
MIN_INTERVAL_HOURS = float(os.environ.get("MIN_INTERVAL_HOURS", "0"))
ASSUME_ROLES = os.environ.get("ASSUME_ROLES", "")
EXTERNAL_ID = os.environ.get("ASSUME_ROLE_EXTERNAL_ID", "")
SESSION_NAME = os.environ.get("ASSUME_ROLE_SESSION_NAME", "ipam-collector")

# 「認証情報が使えない」とみなすエラー。これらは失敗ではなくスキップにする
CRED_ERROR_CODES = {"ExpiredToken", "ExpiredTokenException", "RequestExpired",
                    "InvalidClientTokenId", "UnrecognizedClientException",
                    "SignatureDoesNotMatch"}


def log(msg):
    print(f"{dt.datetime.now(TZ):%Y-%m-%d %H:%M:%S} {msg}", flush=True)


def parse_roles(text):
    """「表示名=ARN」または「ARN」のカンマ区切りを [(表示名, アカウントID, ARN)] にする"""
    roles = []
    for item in (x.strip() for x in text.split(",")):
        if not item:
            continue
        name, _, arn = item.rpartition("=") if "=" in item else ("", "", item)
        parts = arn.split(":")
        if len(parts) < 6 or parts[2] != "iam":
            raise ValueError(f"ASSUME_ROLES のロール ARN が不正です: {item}")
        account_id = parts[4]
        roles.append((name.strip() or account_id, account_id, arn.strip()))
    return roles


def base_identity(session):
    """実行環境の認証情報を確かめる。使えなければ (None, 理由)、使えれば (identity, None)"""
    try:
        ident = session.client("sts", region_name=REGIONS[0]).get_caller_identity()
        log(f"認証OK: {ident['Arn']}")
        return ident, None
    except (NoCredentialsError, PartialCredentialsError, ProfileNotFound) as e:
        return None, f"認証情報がありません（{type(e).__name__}）"
    except ClientError as e:
        code = e.response.get("Error", {}).get("Code", "")
        if code in CRED_ERROR_CODES:
            return None, f"認証情報が期限切れか無効です（{code}）"
        raise


def assume_role(base_session, arn):
    """作業用ロールに切り替えたセッションを返す"""
    kwargs = {"RoleArn": arn, "RoleSessionName": SESSION_NAME, "DurationSeconds": 3600}
    if EXTERNAL_ID:
        kwargs["ExternalId"] = EXTERNAL_ID
    c = base_session.client("sts", region_name=REGIONS[0]).assume_role(**kwargs)["Credentials"]
    return boto3.Session(aws_access_key_id=c["AccessKeyId"],
                         aws_secret_access_key=c["SecretAccessKey"],
                         aws_session_token=c["SessionToken"])


def targets(base_session, ident, assume_fn):
    """(表示名, アカウントID, セッション or None, エラー) を収集先ごとに返す"""
    roles = parse_roles(ASSUME_ROLES)
    if not roles:
        yield ident["Account"], ident["Account"], base_session, None
        return
    for name, account_id, arn in roles:
        try:
            yield name, account_id, assume_fn(base_session, arn), None
        except ClientError as e:
            err = e.response.get("Error", {})
            yield name, account_id, None, f"AssumeRole 失敗: {err.get('Code')} {err.get('Message', '')}"


def recently_collected(conn):
    if MIN_INTERVAL_HOURS <= 0:
        return False
    row = conn.execute(
        "SELECT max(started_at) > now() - make_interval(secs => %s) FROM snapshots WHERE status='ok'",
        (MIN_INTERVAL_HOURS * 3600,)).fetchone()
    return bool(row[0])


def save(conn, snapshot_id, results, account_id, account_name):
    with conn.cursor() as cur:
        for r in results:
            s = r["subnet"]
            cur.execute(
                """INSERT INTO subnets (snapshot_id, subnet_id, account_id, account_name, region,
                       vpc_id, vpc_name, name, az, cidr, total, reserved, used, free, aws_available)
                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (snapshot_id, s["SubnetId"], account_id, account_name, s["_Region"],
                 s["VpcId"], s["_VpcName"], tag_name(s.get("Tags")), s["AvailabilityZone"],
                 s["CidrBlock"], r["net"].num_addresses, len(r["reserved"]), len(r["used"]),
                 r["free_count"], s.get("AvailableIpAddressCount")))
            rows = [(snapshot_id, s["SubnetId"], str(ip), u["eni"], u["eni_name"], u["type"],
                     u["kind"], u["attached"], u["desc"], u["public"], u["status"])
                    for ip, u in r["used"].items()]
            if rows:
                cur.executemany(
                    """INSERT INTO ip_usage (snapshot_id, subnet_id, ip, eni_id, eni_name,
                           eni_type, kind, attached, description, public_ip, eni_status)
                       VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""", rows)


def collect_account(session, account_id, collect_fn):
    subnets, enis, names = [], [], {}
    for region in REGIONS:
        s, e, n = collect_fn(session, region)
        # 共有 VPC（RAM）で他アカウントから共有されたサブネットは、所有アカウント側で数える
        own = [x for x in s if x.get("OwnerId", account_id) == account_id]
        subnets += own
        enis += e
        names.update(n)
        shared = len(s) - len(own)
        log(f"  {region}: サブネット {len(own)}" + (f"（共有 {shared} は除外）" if shared else "")
            + f" / ENI {len(e)}")
    return analyze(subnets, enis, names), len(subnets), len(enis)


def run_once(session_factory=None, collect_fn=collect, assume_fn=assume_role):
    session = (session_factory or boto3.Session)()
    with psycopg.connect(DSN, autocommit=True) as conn:
        ensure_schema(conn)
        if recently_collected(conn):
            log(f"前回の成功から {MIN_INTERVAL_HOURS} 時間経っていないのでスキップ")
            return "recent"
        ident, problem = base_identity(session)
        if problem:
            conn.execute(
                """INSERT INTO snapshots (status, finished_at, message)
                   VALUES ('skipped', now(), %s)""", (problem,))
            # スキップの記録は毎時たまるので、2日より古いものは消す
            conn.execute("DELETE FROM snapshots WHERE status='skipped' "
                         "AND started_at < now() - interval '2 days'")
            log(f"スキップ: {problem}")
            return "skipped"

        snapshot_id = conn.execute(
            "INSERT INTO snapshots (status) VALUES ('running') RETURNING id").fetchone()[0]
        ok, failed = [], []
        try:
            for name, account_id, acct_session, error in targets(session, ident, assume_fn):
                log(f"[{name} / {account_id}]")
                if error is None:
                    try:
                        results, n_sub, n_eni = collect_account(acct_session, account_id, collect_fn)
                        with conn.transaction():
                            save(conn, snapshot_id, results, account_id, name)
                            conn.execute(
                                """INSERT INTO snapshot_accounts VALUES (%s,%s,%s,'ok',%s)""",
                                (snapshot_id, account_id, name, f"サブネット {n_sub} / ENI {n_eni}"))
                        ok.append(name)
                        continue
                    except ClientError as e:
                        err = e.response.get("Error", {})
                        error = f"{err.get('Code')}: {err.get('Message', '')}"
                    except Exception as e:      # 1 アカウントの失敗で全体を止めない
                        error = f"{type(e).__name__}: {e}"
                log(f"  失敗: {error}")
                conn.execute(
                    """INSERT INTO snapshot_accounts VALUES (%s,%s,%s,'error',%s)""",
                    (snapshot_id, account_id, name, error[:2000]))
                failed.append(name)

            msg = f"成功 {len(ok)} / 失敗 {len(failed)} アカウント"
            if failed:
                msg += f"（失敗: {', '.join(failed)}）"
            conn.execute(
                "UPDATE snapshots SET status=%s, finished_at=now(), message=%s WHERE id=%s",
                ("ok" if ok else "error", msg, snapshot_id))
            conn.execute(
                "DELETE FROM snapshots WHERE started_at < now() - make_interval(days => %s)",
                (RETENTION_DAYS,))
            log(f"スナップショット {snapshot_id} を保存しました: {msg}")
            return "ok" if ok else "error"
        except Exception as exc:
            conn.execute(
                "UPDATE snapshots SET status='error', finished_at=now(), message=%s WHERE id=%s",
                (f"{type(exc).__name__}: {exc}"[:2000], snapshot_id))
            raise


def seconds_until_next_run():
    now = dt.datetime.now(TZ)
    h, m = map(int, RUN_AT.split(":"))
    nxt = now.replace(hour=h, minute=m, second=0, microsecond=0)
    if nxt <= now:
        nxt += dt.timedelta(days=1)
    return (nxt - now).total_seconds(), nxt


def has_today_snapshot():
    with psycopg.connect(DSN) as conn:
        row = conn.execute(
            "SELECT max(started_at) FROM snapshots WHERE status='ok'").fetchone()
    return row[0] is not None and row[0].astimezone(TZ).date() == dt.datetime.now(TZ).date()


def main():
    if "--once" in sys.argv:
        # 全アカウント失敗なら終了コード 1（systemd 上で failed になる）
        sys.exit(1 if run_once() == "error" else 0)
    # 起動直後に今日の分がなければ、まず1回取る
    if not has_today_snapshot():
        try:
            run_once()
        except Exception:
            traceback.print_exc()
    while True:
        wait, nxt = seconds_until_next_run()
        log(f"次回は {nxt:%Y-%m-%d %H:%M}")
        time.sleep(wait)
        try:
            run_once()
        except Exception:
            traceback.print_exc()   # 失敗しても次回また試す。画面にはエラーが出る


if __name__ == "__main__":
    main()
