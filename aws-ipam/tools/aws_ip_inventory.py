#!/usr/bin/env python3
"""
AWS のサブネットと ENI から IP の使用状況を集計し、Excel の管理表を作る。

出力シート:
  サマリ     … サブネットごとの総数 / AWS予約 / 使用中 / 空き / 使用率
  使用中IP   … 使われている IP と、その ENI・接続先・用途
  空き範囲   … 空いている IP を連続範囲にまとめたもの
  IP一覧     … サブネット内の全 IP と状態（--max-prefix 以下の小さいサブネットだけ）

必要な権限: ec2:DescribeSubnets, ec2:DescribeNetworkInterfaces,
            ec2:DescribeInstances, ec2:DescribeVpcs
使い方:
  pip install boto3 openpyxl
  python aws_ip_inventory.py --profile prod --regions ap-northeast-1 -o ip_inventory.xlsx
"""
import argparse
import datetime
import ipaddress
from collections import defaultdict

from openpyxl import Workbook
from openpyxl.formatting.rule import CellIsRule, FormulaRule
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

# サブネットの先頭 4 個と末尾 1 個は AWS が予約している
RESERVED_LABELS = {0: "ネットワークアドレス", 1: "VPCルーター", 2: "DNS", 3: "将来用"}


# ---------------------------------------------------------------- 収集
def tag_name(tags):
    for t in tags or []:
        if t.get("Key") == "Name":
            return t.get("Value", "")
    return ""


def collect(session, region):
    """1 リージョン分のサブネット・ENI・インスタンス名を取得する"""
    ec2 = session.client("ec2", region_name=region)

    vpcs = {}
    for page in ec2.get_paginator("describe_vpcs").paginate():
        for v in page["Vpcs"]:
            vpcs[v["VpcId"]] = tag_name(v.get("Tags"))

    subnets = []
    for page in ec2.get_paginator("describe_subnets").paginate():
        for s in page["Subnets"]:
            s["_Region"] = region
            s["_VpcName"] = vpcs.get(s["VpcId"], "")
            subnets.append(s)

    enis = []
    for page in ec2.get_paginator("describe_network_interfaces").paginate():
        enis.extend(page["NetworkInterfaces"])

    instance_names = {}
    for page in ec2.get_paginator("describe_instances").paginate():
        for r in page["Reservations"]:
            for i in r["Instances"]:
                instance_names[i["InstanceId"]] = tag_name(i.get("Tags"))

    return subnets, enis, instance_names


# ---------------------------------------------------------------- 集計
def attached_to(eni, instance_names):
    """ENI が何に使われているかを人が読める形にする"""
    att = eni.get("Attachment") or {}
    iid = att.get("InstanceId")
    if iid:
        name = instance_names.get(iid, "")
        return f"{iid} ({name})" if name else iid
    # NAT GW / ELB / Lambda / VPC エンドポイントなどはインスタンスがない
    return eni.get("RequesterId", "") or ""


def analyze(subnets, enis, instance_names):
    """サブネットごとに IP → 使用情報 の辞書を作る"""
    used_by_subnet = defaultdict(dict)
    for eni in enis:
        sid = eni["SubnetId"]
        common = {
            "eni": eni["NetworkInterfaceId"],
            "type": eni.get("InterfaceType", "interface"),
            "attached": attached_to(eni, instance_names),
            "desc": eni.get("Description", ""),
            "status": eni.get("Status", ""),
            "eni_name": tag_name(eni.get("TagSet")),
        }
        for p in eni.get("PrivateIpAddresses", []):
            ip = ipaddress.ip_address(p["PrivateIpAddress"])
            used_by_subnet[sid][ip] = {
                **common,
                "kind": "プライマリ" if p.get("Primary") else "セカンダリ",
                "public": (p.get("Association") or {}).get("PublicIp", ""),
            }
        # プレフィックス委任（EKS の VPC CNI などで使う /28）は丸ごと使用中扱い
        for pre in eni.get("Ipv4Prefixes", []):
            net = ipaddress.ip_network(pre["Ipv4Prefix"])
            for ip in net:
                used_by_subnet[sid].setdefault(
                    ip, {**common, "kind": f"プレフィックス委任 {net}", "public": ""}
                )

    results = []
    for s in sorted(subnets, key=lambda x: (x["_Region"], x["VpcId"],
                                          ipaddress.ip_network(x["CidrBlock"]))):
        net = ipaddress.ip_network(s["CidrBlock"])
        first, last = int(net.network_address), int(net.broadcast_address)
        reserved = {ipaddress.ip_address(first + k): v for k, v in RESERVED_LABELS.items()}
        reserved[net.broadcast_address] = "ブロードキャスト"
        used = used_by_subnet.get(s["SubnetId"], {})
        free_count = net.num_addresses - len(reserved) - len(used)
        results.append({
            "subnet": s, "net": net, "reserved": reserved, "used": used,
            "free_count": free_count,
        })
    return results


def free_ranges(r):
    """空いている IP を (開始, 終了, 個数) の連続範囲にまとめる"""
    net, taken = r["net"], set(r["reserved"]) | set(r["used"])
    ranges, start, prev = [], None, None
    for n in range(int(net.network_address), int(net.broadcast_address) + 1):
        ip = ipaddress.ip_address(n)
        if ip in taken:
            if start is not None:
                ranges.append((start, prev, int(prev) - int(start) + 1))
                start = None
            continue
        if start is None:
            start = ip
        prev = ip
    if start is not None:
        ranges.append((start, prev, int(prev) - int(start) + 1))
    return ranges


# ---------------------------------------------------------------- 出力
HEAD_FILL = PatternFill("solid", fgColor="1F3864")
HEAD_FONT = Font(bold=True, color="FFFFFF")
FILL_USED = PatternFill("solid", fgColor="FCE4D6")
FILL_RSV = PatternFill("solid", fgColor="E7E6E6")
FILL_FREE = PatternFill("solid", fgColor="E2EFDA")
FILL_WARN = PatternFill("solid", fgColor="FFC7CE")


def write_sheet(ws, headers, rows, widths):
    ws.append(headers)
    for c in ws[1]:
        c.fill, c.font = HEAD_FILL, HEAD_FONT
        c.alignment = Alignment(horizontal="center", vertical="center")
    for row in rows:
        ws.append(row)
    for i, w in enumerate(widths, 1):
        ws.column_dimensions[get_column_letter(i)].width = w
    ws.freeze_panes = "A2"
    ws.auto_filter.ref = ws.dimensions


def build_workbook(results, path, max_prefix):
    wb = Workbook()

    # サマリ
    ws = wb.active
    ws.title = "サマリ"
    rows = []
    for r in results:
        s, total = r["subnet"], r["net"].num_addresses
        used = len(r["used"])
        usable = total - len(r["reserved"])
        rows.append([
            s["_Region"], s["VpcId"], s["_VpcName"], tag_name(s.get("Tags")),
            s["SubnetId"], s["AvailabilityZone"], s["CidrBlock"],
            total, len(r["reserved"]), used, r["free_count"],
            used / usable if usable else 0,
            s.get("AvailableIpAddressCount"),
        ])
    write_sheet(ws, ["リージョン", "VPC ID", "VPC名", "サブネット名", "サブネットID", "AZ",
                     "CIDR", "総IP数", "AWS予約", "使用中", "空き", "使用率",
                     "AWS上の空き数"],
                rows, [15, 23, 18, 26, 26, 17, 18, 9, 9, 9, 9, 9, 14])
    n = len(rows) + 1
    for row in range(2, n + 1):
        ws[f"L{row}"].number_format = "0.0%"
    if rows:
        # 使用率 80% 超えを赤、算出した空き数と AWS の値がずれたら赤
        ws.conditional_formatting.add(f"L2:L{n}", CellIsRule(
            operator="greaterThan", formula=["0.8"], fill=FILL_WARN))
        ws.conditional_formatting.add(f"M2:M{n}", FormulaRule(
            formula=["$M2<>$K2"], fill=FILL_WARN))
    ws.append([])
    ws.append([f"取得日時: {datetime.datetime.now():%Y-%m-%d %H:%M}"])
    ws.append(["使用率が80%を超えた行は赤。「AWS上の空き数」が「空き」とずれた行も赤"
               "（取得中にIPが増減したか、集計できていない使い方がある）。"])

    # 使用中IP
    rows = []
    for r in results:
        s = r["subnet"]
        for ip in sorted(r["used"]):
            u = r["used"][ip]
            rows.append([str(ip), tag_name(s.get("Tags")), s["SubnetId"], s["CidrBlock"],
                         u["eni"], u["eni_name"], u["type"], u["kind"], u["attached"],
                         u["desc"], u["public"], u["status"]])
    write_sheet(wb.create_sheet("使用中IP"),
                ["IP", "サブネット名", "サブネットID", "CIDR", "ENI ID", "ENI名", "ENI種別",
                 "割り当て", "接続先", "説明", "パブリックIP", "ENI状態"],
                rows, [16, 24, 26, 18, 24, 18, 16, 22, 34, 40, 16, 10])

    # 空き範囲
    rows = []
    for r in results:
        s = r["subnet"]
        for a, b, cnt in free_ranges(r):
            rows.append([tag_name(s.get("Tags")), s["SubnetId"], s["CidrBlock"],
                         str(a), str(b), cnt])
    write_sheet(wb.create_sheet("空き範囲"),
                ["サブネット名", "サブネットID", "CIDR", "開始IP", "終了IP", "個数"],
                rows, [24, 26, 18, 16, 16, 9])

    # IP一覧（大きいサブネットは行数が膨れるので除外）
    ws = wb.create_sheet("IP一覧")
    rows, skipped = [], []
    for r in results:
        s, net = r["subnet"], r["net"]
        if net.prefixlen < max_prefix:
            skipped.append(f"{s['SubnetId']} {s['CidrBlock']}")
            continue
        for ip in net:
            if ip in r["reserved"]:
                state, eni, att, desc = "AWS予約", "", "", r["reserved"][ip]
            elif ip in r["used"]:
                u = r["used"][ip]
                state, eni, att, desc = "使用中", u["eni"], u["attached"], u["desc"]
            else:
                state, eni, att, desc = "空き", "", "", ""
            rows.append([str(ip), tag_name(s.get("Tags")), s["SubnetId"], state,
                         eni, att, desc])
    write_sheet(ws, ["IP", "サブネット名", "サブネットID", "状態", "ENI ID", "接続先", "説明"],
                rows, [16, 24, 26, 10, 24, 34, 40])
    n = len(rows) + 1
    if rows:
        for val, fill in (("使用中", FILL_USED), ("AWS予約", FILL_RSV), ("空き", FILL_FREE)):
            ws.conditional_formatting.add(f"A2:G{n}", FormulaRule(
                formula=[f'$D2="{val}"'], fill=fill))
    if skipped:
        ws.append([])
        ws.append([f"/{max_prefix} より大きいため省略: " + ", ".join(skipped)])

    wb.save(path)


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--profile", help="AWS CLI のプロファイル名")
    ap.add_argument("--regions", nargs="+", default=["ap-northeast-1"],
                    help="対象リージョン（複数可）")
    ap.add_argument("--max-prefix", type=int, default=22,
                    help="IP一覧に全件を出すサブネットの最小プレフィックス長（既定 /22 = 1024個まで）")
    ap.add_argument("-o", "--output", default="ip_inventory.xlsx")
    args = ap.parse_args()

    import boto3
    session = boto3.Session(profile_name=args.profile)
    subnets, enis, names = [], [], {}
    for region in args.regions:
        s, e, n = collect(session, region)
        subnets += s
        enis += e
        names.update(n)
        print(f"{region}: サブネット {len(s)} / ENI {len(e)}")

    results = analyze(subnets, enis, names)
    build_workbook(results, args.output, args.max_prefix)
    print(f"出力しました: {args.output}")


if __name__ == "__main__":
    main()
