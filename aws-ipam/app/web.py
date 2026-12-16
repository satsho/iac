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

DSN = os.environ.get("DATABASE_URL", "postgresql://ipam:ipam@localhost:5432/ipam")
TZ = ZoneInfo(os.environ.get("TZ_NAME", "Asia/Tokyo"))
GRID_MAX_PREFIX = int(os.environ.get("GRID_MAX_PREFIX", "22"))   # /22 = 1024 個まで IP マップを描く
AUTH_USER = os.environ.get("BASIC_AUTH_USER")
AUTH_PASS = os.environ.get("BASIC_AUTH_PASS")

app = FastAPI(title="AWS IP 管理表")
templates = Jinja2Templates(directory=os.path.join(os.path.dirname(__file__), "templates"))
templates.env.filters["jst"] = lambda d: d.astimezone(TZ).strftime("%Y-%m-%d %H:%M") if d else "-"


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


def latest_two(conn):
    return conn.execute(
        "SELECT * FROM snapshots WHERE status='ok' ORDER BY started_at DESC LIMIT 2").fetchall()


@app.get("/healthz", response_class=PlainTextResponse)
def healthz():
    with db() as conn:
        conn.execute("SELECT 1")
    return "ok"


@app.get("/")
def index(request: Request):
    with db() as conn:
        snaps = latest_two(conn)
        last_try = conn.execute(
            "SELECT * FROM snapshots ORDER BY started_at DESC LIMIT 1").fetchone()
        rows = []
        if snaps:
            prev_id = snaps[1]["id"] if len(snaps) > 1 else None
            rows = conn.execute(
                """SELECT s.*, s.cidr::text AS cidr_text, p.used AS prev_used
                     FROM subnets s
                     LEFT JOIN subnets p ON p.snapshot_id = %s AND p.subnet_id = s.subnet_id
                    WHERE s.snapshot_id = %s
                    ORDER BY s.region, s.vpc_id, s.cidr""",
                (prev_id, snaps[0]["id"])).fetchall()
    for r in rows:
        usable = r["total"] - r["reserved"]
        r["rate"] = r["used"] / usable * 100 if usable else 0
        r["diff"] = None if r["prev_used"] is None else r["used"] - r["prev_used"]
        r["mismatch"] = r["aws_available"] is not None and r["aws_available"] != r["free"]
    totals = {k: sum(r[k] for r in rows) for k in ("total", "reserved", "used", "free")}
    return templates.TemplateResponse(request, "index.html", {
        "snap": snaps[0] if snaps else None, "last_try": last_try,
        "rows": rows, "totals": totals,
    })


@app.get("/subnet/{subnet_id}")
def subnet_detail(request: Request, subnet_id: str):
    with db() as conn:
        snaps = latest_two(conn)
        if not snaps:
            raise HTTPException(404, "まだデータがありません")
        sub = conn.execute(
            "SELECT *, cidr::text AS cidr_text FROM subnets WHERE snapshot_id=%s AND subnet_id=%s",
            (snaps[0]["id"], subnet_id)).fetchone()
        if not sub:
            raise HTTPException(404, "サブネットが見つかりません")
        used = conn.execute(
            """SELECT host(ip) AS ip, eni_id, eni_name, eni_type, kind, attached,
                      description, public_ip, eni_status
                 FROM ip_usage WHERE snapshot_id=%s AND subnet_id=%s
                ORDER BY ip_usage.ip""",   # 別名 ip（文字列）ではなく inet 型の列で並べる
            (snaps[0]["id"], subnet_id)).fetchall()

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

    return templates.TemplateResponse(request, "subnet.html", {
        "snap": snaps[0], "sub": sub, "used": used, "ranges": ranges, "rows": rows,
        "cols": cols,
        "block_prefix": block_prefix,
        "rate": sub["used"] / (sub["total"] - sub["reserved"]) * 100,
    })


@app.get("/search")
def search(request: Request, q: str = ""):
    """IP または ENI ID / インスタンス ID / 説明の部分一致で探す"""
    rows = []
    q = q.strip()
    if q:
        with db() as conn:
            snaps = latest_two(conn)
            if snaps:
                rows = conn.execute(
                    """SELECT host(u.ip) AS ip, u.subnet_id, u.eni_id, u.eni_type, u.kind,
                              u.attached, u.description, u.public_ip,
                              s.name AS subnet_name, s.cidr::text AS cidr_text
                         FROM ip_usage u JOIN subnets s USING (snapshot_id, subnet_id)
                        WHERE u.snapshot_id = %s
                          AND (host(u.ip) LIKE %s OR u.eni_id ILIKE %s OR u.attached ILIKE %s
                               OR u.description ILIKE %s OR u.public_ip LIKE %s)
                        ORDER BY u.ip LIMIT 500""",
                    (snaps[0]["id"], f"{q}%", f"%{q}%", f"%{q}%", f"%{q}%", f"{q}%")).fetchall()
    return templates.TemplateResponse(request, "search.html", {"q": q, "rows": rows})
