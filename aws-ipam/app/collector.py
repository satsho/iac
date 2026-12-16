"""
AWS から集計して DB に保存する。

  python collector.py --once   … 1回だけ実行
  python collector.py          … 毎日 RUN_AT（既定 03:00）に実行し続ける

環境変数:
  DATABASE_URL     postgresql://ipam:ipam@db:5432/ipam
  AWS_REGIONS      ap-northeast-1,us-east-1（カンマ区切り）
  AWS_PROFILE      省略時はインスタンスプロファイルなど既定の認証情報
  RUN_AT           03:00
  TZ_NAME          Asia/Tokyo
  RETENTION_DAYS   30（これより古いスナップショットは削除）
  MIN_INTERVAL_HOURS  0（前回の成功からこの時間が経つまでは取り直さない。0 なら毎回取る）

認証情報がない・期限切れ（MFA セッション切れなど）のときは失敗にせず「スキップ」として記録し、
終了コード 0 で終わる。次の実行で認証情報が有効になっていれば収集する。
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

DSN = os.environ.get("DATABASE_URL", "postgresql://ipam:ipam@localhost:5432/ipam")
REGIONS = [r.strip() for r in os.environ.get("AWS_REGIONS", "ap-northeast-1").split(",") if r.strip()]
RUN_AT = os.environ.get("RUN_AT", "03:00")
TZ = ZoneInfo(os.environ.get("TZ_NAME", "Asia/Tokyo"))
RETENTION_DAYS = int(os.environ.get("RETENTION_DAYS", "30"))
MIN_INTERVAL_HOURS = float(os.environ.get("MIN_INTERVAL_HOURS", "0"))

# 「認証情報が使えない」とみなすエラー。これらは失敗ではなくスキップにする
CRED_ERROR_CODES = {"ExpiredToken", "ExpiredTokenException", "RequestExpired",
                    "InvalidClientTokenId", "UnrecognizedClientException",
                    "SignatureDoesNotMatch"}


def log(msg):
    print(f"{dt.datetime.now(TZ):%Y-%m-%d %H:%M:%S} {msg}", flush=True)


def credentials_problem(session):
    """認証情報が使えるかを STS で確かめる。使えなければ理由を返し、使えれば None"""
    try:
        ident = session.client("sts", region_name=REGIONS[0]).get_caller_identity()
        log(f"認証OK: {ident['Arn']}")
        return None
    except (NoCredentialsError, PartialCredentialsError, ProfileNotFound) as e:
        return f"認証情報がありません（{type(e).__name__}）"
    except ClientError as e:
        code = e.response.get("Error", {}).get("Code", "")
        if code in CRED_ERROR_CODES:
            return f"認証情報が期限切れか無効です（{code}）"
        raise


def recently_collected(conn):
    if MIN_INTERVAL_HOURS <= 0:
        return False
    row = conn.execute(
        "SELECT max(started_at) > now() - make_interval(secs => %s) FROM snapshots WHERE status='ok'",
        (MIN_INTERVAL_HOURS * 3600,)).fetchone()
    return bool(row[0])


def save(conn, snapshot_id, results):
    with conn.cursor() as cur:
        for r in results:
            s = r["subnet"]
            cur.execute(
                """INSERT INTO subnets (snapshot_id, subnet_id, region, vpc_id, vpc_name, name,
                       az, cidr, total, reserved, used, free, aws_available)
                   VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                (snapshot_id, s["SubnetId"], s["_Region"], s["VpcId"], s["_VpcName"],
                 tag_name(s.get("Tags")), s["AvailabilityZone"], s["CidrBlock"],
                 r["net"].num_addresses, len(r["reserved"]), len(r["used"]),
                 r["free_count"], s.get("AvailableIpAddressCount")))
            rows = [(snapshot_id, s["SubnetId"], str(ip), u["eni"], u["eni_name"], u["type"],
                     u["kind"], u["attached"], u["desc"], u["public"], u["status"])
                    for ip, u in r["used"].items()]
            if rows:
                cur.executemany(
                    """INSERT INTO ip_usage (snapshot_id, subnet_id, ip, eni_id, eni_name,
                           eni_type, kind, attached, description, public_ip, eni_status)
                       VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)""", rows)


def run_once(session_factory=None, collect_fn=collect):
    session = (session_factory or boto3.Session)()
    with psycopg.connect(DSN, autocommit=True) as conn:
        if recently_collected(conn):
            log(f"前回の成功から {MIN_INTERVAL_HOURS} 時間経っていないのでスキップ")
            return "recent"
        problem = credentials_problem(session)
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
        try:
            subnets, enis, names = [], [], {}
            for region in REGIONS:
                s, e, n = collect_fn(session, region)
                subnets += s
                enis += e
                names.update(n)
                log(f"{region}: サブネット {len(s)} / ENI {len(e)}")
            results = analyze(subnets, enis, names)
            with conn.transaction():
                save(conn, snapshot_id, results)
                conn.execute(
                    "UPDATE snapshots SET status='ok', finished_at=now(), message=%s WHERE id=%s",
                    (f"サブネット {len(subnets)} / ENI {len(enis)}", snapshot_id))
            conn.execute(
                "DELETE FROM snapshots WHERE started_at < now() - make_interval(days => %s)",
                (RETENTION_DAYS,))
            log(f"スナップショット {snapshot_id} を保存しました")
            return "ok"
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
        run_once()
        return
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
            traceback.print_exc()   # 失敗しても翌日また試す。画面にはエラーが出る


if __name__ == "__main__":
    main()
