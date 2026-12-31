"""IP 使用状況の閲覧画面（読み取り専用）"""
import base64
import ipaddress
import os
import secrets
from zoneinfo import ZoneInfo

import psycopg
from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import PlainTextResponse, Response
from fastapi.templating import Jinja2Templates
from psycopg.rows import dict_row

from inventory import free_ranges, reserved_ips
from schema import ensure_schema

DSN = os.environ.get("DATABASE_URL", "postgresql://ipam:ipam@localhost:5432/ipam")
TZ = ZoneInfo(os.environ.get("TZ_NAME", "Asia/Tokyo"))
GRID_MAX_PREFIX = int(os.environ.get("GRID_MAX_PREFIX", "22"))   # /22 = 1024 個まで 1 マス 1 IP で描く
AUTH_USER = os.environ.get("BASIC_AUTH_USER")
AUTH_PASS = os.environ.get("BASIC_AUTH_PASS")
COOKIE = "ipam_account"

app = FastAPI(title="AWS IP 管理表")
templates = Jinja2Templates(directory=os.path.join(os.path.dirname(__file__), "templates"))
templates.env.filters["jst"] = lambda d: d.astimezone(TZ).strftime("%Y-%m-%d %H:%M") if d else "-"

# アカウントごとに「成功した収集」を新しい順に番号付けする（rn=1 が最新、rn=2 が前回）
RANKED = """
WITH ranked AS (
    SELECT sa.account_id, sa.account_name, sa.snapshot_id, sn.finished_at,
           row_number() OVER (PARTITION BY sa.account_id ORDER BY sa.snapshot_id DESC) AS rn
      FROM snapshot_accounts sa JOIN snapshots sn ON sn.id = sa.snapshot_id
     WHERE sa.status = 'ok'
)
"""


@app.on_event("startup")
def migrate():
    with psycopg.connect(DSN) as conn:
        ensure_schema(conn)


@app.middleware("http")
async def basic_auth(request: Request, call_next):
    """BASIC_AUTH_USER / BASIC_AUTH_PASS を設定したときだけ Basic 認証をかける"""
    if AUTH_USER and request.url.path != "/healthz":
        header = request.headers.get("authorization", "")
        ok = False
        if header.startswith("Basic "):
            try:
                user, _, pw = base64.b64decode(header[6:]).decode().partition(":")
                ok = secrets.compare_digest(user, AUTH_USER) and secrets.compare_digest(pw, AUTH_PASS or "")
            except Exception:
                ok = False
        if not ok:
            return Response(status_code=401, headers={"WWW-Authenticate": 'Basic realm="ipam"'})
    return await call_next(request)


def db():
    return psycopg.connect(DSN, row_factory=dict_row)


def selected_account(request):
    """?account= があればそれ（空なら全アカウント）、なければ Cookie の値"""
    if "account" in request.query_params:
        return request.query_params["account"], True
    return request.cookies.get(COOKIE, ""), False


def accounts(conn):
    """プルダウン用。最後に成功した収集があるアカウントの一覧"""
    return conn.execute(RANKED + """
        SELECT account_id, account_name, finished_at FROM ranked WHERE rn = 1
        ORDER BY account_name, account_id""").fetchall()


def render(request, name, ctx, conn):
    account, from_query = selected_account(request)
    accts = accounts(conn)
    if account and account not in {a["account_id"] for a in accts}:
        account = ""          # Cookie に残った、もう存在しないアカウント
    resp = templates.TemplateResponse(request, name, {
        **ctx, "accounts": accts, "account": account,
        "account_label": next((a["account_name"] for a in accts if a["account_id"] == account), ""),
    })
    if from_query:
        resp.set_cookie(COOKIE, account, max_age=60 * 60 * 24 * 365, samesite="lax")
    return resp


@app.get("/healthz", response_class=PlainTextResponse)
def healthz():
    with db() as conn:
        conn.execute("SELECT 1")
    return "ok"


@app.get("/")
def index(request: Request):
    account, _ = selected_account(request)
    with db() as conn:
        rows = conn.execute(RANKED + """
            SELECT s.*, s.cidr::text AS cidr_text, l.finished_at, p.used AS prev_used
              FROM ranked l
              JOIN subnets s ON s.snapshot_id = l.snapshot_id AND s.account_id = l.account_id
              LEFT JOIN ranked pr ON pr.account_id = l.account_id AND pr.rn = 2
              LEFT JOIN subnets p ON p.snapshot_id = pr.snapshot_id AND p.subnet_id = s.subnet_id
             WHERE l.rn = 1 AND (%(a)s = '' OR l.account_id = %(a)s)
             ORDER BY s.account_name, s.region, s.vpc_id, s.cidr""", {"a": account}).fetchall()
        # 実行環境の認証情報でスキップした回（全アカウント共通）
        last_try = conn.execute(
            "SELECT * FROM snapshots ORDER BY started_at DESC LIMIT 1").fetchone()
        # アカウントごとの直近の試行が失敗しているもの
        failed = conn.execute("""
            SELECT * FROM (
                SELECT DISTINCT ON (sa.account_id) sa.account_id, sa.account_name, sa.status,
                       sa.message, sn.started_at
                  FROM snapshot_accounts sa JOIN snapshots sn ON sn.id = sa.snapshot_id
                 ORDER BY sa.account_id, sa.snapshot_id DESC) t
             WHERE status = 'error' AND (%(a)s = '' OR account_id = %(a)s)
             ORDER BY account_name""", {"a": account}).fetchall()
        for r in rows:
            usable = r["total"] - r["reserved"]
            r["rate"] = r["used"] / usable * 100 if usable else 0
            r["diff"] = None if r["prev_used"] is None else r["used"] - r["prev_used"]
            r["mismatch"] = r["aws_available"] is not None and r["aws_available"] != r["free"]
        totals = {k: sum(r[k] for r in rows) for k in ("total", "reserved", "used", "free")}
        times = [r["finished_at"] for r in rows]
        return render(request, "index.html", {
            "rows": rows, "totals": totals, "last_try": last_try, "failed": failed,
            "newest": max(times) if times else None, "oldest": min(times) if times else None,
            "multi": len({r["account_id"] for r in rows}) > 1,
        }, conn)


@app.get("/subnet/{subnet_id}")
def subnet_detail(request: Request, subnet_id: str):
    with db() as conn:
        sub = conn.execute(RANKED + """
            SELECT s.*, s.cidr::text AS cidr_text, l.finished_at
              FROM ranked l
              JOIN subnets s ON s.snapshot_id = l.snapshot_id AND s.account_id = l.account_id
             WHERE l.rn = 1 AND s.subnet_id = %s""", (subnet_id,)).fetchone()
        if not sub:
            raise HTTPException(404, "サブネットが見つかりません")
        used = conn.execute(
            """SELECT host(ip) AS ip, eni_id, eni_name, eni_type, kind, attached,
                      description, public_ip, eni_status
                 FROM ip_usage WHERE snapshot_id=%s AND subnet_id=%s
                ORDER BY ip_usage.ip""",   # 別名 ip（文字列）ではなく inet 型の列で並べる
            (sub["snapshot_id"], subnet_id)).fetchall()
        ctx = build_subnet_view(sub, used)
        return render(request, "subnet.html", ctx, conn)


def build_subnet_view(sub, used):
    net = ipaddress.ip_network(sub["cidr_text"])
    used_map = {ipaddress.ip_address(u["ip"]): u for u in used}
    ranges = [{"start": str(a), "end": str(b), "count": c}
              for a, b, c in free_ranges(net, used_map.keys())]

    grid, block_prefix = None, None
    reserved = reserved_ips(net)
    if net.prefixlen < GRID_MAX_PREFIX:
        # 大きいサブネットは 1 マス = 複数 IP のブロックにまとめ、最大 256 マスに収める
        block_prefix = min(net.prefixlen + 8, 32)
        grid = []
        for block in net.subnets(new_prefix=block_prefix):
            lo, hi = int(block.network_address), int(block.broadcast_address)
            n_used = sum(1 for ip in used_map if lo <= int(ip) <= hi)
            n_rsv = sum(1 for ip in reserved if lo <= int(ip) <= hi)
            n_free = block.num_addresses - n_used - n_rsv
            state = "free" if n_used == 0 else ("used" if n_free == 0 else "part")
            if n_used == 0 and n_free == 0:
                state = "rsv"
            grid.append({"ip": str(block), "state": state,
                         "title": f"{block}  使用 {n_used} / 空き {n_free}"
                                  + (f" / 予約 {n_rsv}" if n_rsv else "")})
    else:
        grid = []
        for ip in net:
            if ip in reserved:
                grid.append({"ip": str(ip), "state": "rsv", "title": f"{ip} AWS予約（{reserved[ip]}）"})
            elif ip in used_map:
                u = used_map[ip]
                grid.append({"ip": str(ip), "state": "used",
                             "title": f"{ip} {u['eni_id']} {u['attached']} {u['description']}".strip()})
            else:
                grid.append({"ip": str(ip), "state": "free", "title": f"{ip} 空き"})

    # マスに第4オクテット、行の先頭にその行の開始 IP を出す
    cols = 16 if len(grid) <= 256 else 32
    for g in grid:
        start = g["ip"].split("/")[0]
        g["label"] = start.split(".")[-1]
        g["start"] = start
    rows = [{"label": grid[i]["start"], "cells": grid[i:i + cols]}
            for i in range(0, len(grid), cols)]

    return {
        "snap": {"finished_at": sub["finished_at"]}, "sub": sub, "used": used,
        "ranges": ranges, "rows": rows, "cols": cols, "block_prefix": block_prefix,
        "rate": sub["used"] / (sub["total"] - sub["reserved"]) * 100,
    }


@app.get("/search")
def search(request: Request, q: str = ""):
    """IP または ENI ID / インスタンス ID / 説明の部分一致で探す（選択中のアカウント内）"""
    account, _ = selected_account(request)
    q = q.strip()
    with db() as conn:
        rows = []
        if q:
            rows = conn.execute(RANKED + """
                SELECT host(u.ip) AS ip, u.subnet_id, u.eni_id, u.eni_type, u.kind,
                       u.attached, u.description, u.public_ip,
                       s.name AS subnet_name, s.cidr::text AS cidr_text, s.account_name
                  FROM ranked l
                  JOIN subnets s ON s.snapshot_id = l.snapshot_id AND s.account_id = l.account_id
                  JOIN ip_usage u ON u.snapshot_id = s.snapshot_id AND u.subnet_id = s.subnet_id
                 WHERE l.rn = 1 AND (%(a)s = '' OR l.account_id = %(a)s)
                   AND (host(u.ip) LIKE %(p)s OR u.eni_id ILIKE %(c)s OR u.attached ILIKE %(c)s
                        OR u.description ILIKE %(c)s OR u.public_ip LIKE %(p)s)
                 ORDER BY s.account_name, u.ip LIMIT 500""",
                {"a": account, "p": f"{q}%", "c": f"%{q}%"}).fetchall()
        return render(request, "search.html", {"q": q, "rows": rows}, conn)
