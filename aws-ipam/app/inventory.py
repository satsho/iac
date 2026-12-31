"""AWS からサブネットと ENI を集め、IP ごとの使用状況に変換する"""
import ipaddress
from collections import defaultdict

# サブネットの先頭 4 個と末尾 1 個は AWS が予約している
RESERVED_LABELS = {0: "ネットワークアドレス", 1: "VPCルーター", 2: "DNS", 3: "将来用"}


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


def attached_to(eni, instance_names):
    att = eni.get("Attachment") or {}
    iid = att.get("InstanceId")
    if iid:
        name = instance_names.get(iid, "")
        return f"{iid} ({name})" if name else iid
    # NAT GW / ELB / Lambda / VPC エンドポイントなどはインスタンスがない
    return eni.get("RequesterId", "") or ""


def reserved_ips(net):
    first = int(net.network_address)
    res = {ipaddress.ip_address(first + k): v for k, v in RESERVED_LABELS.items()}
    res[net.broadcast_address] = "ブロードキャスト"
    return res


def analyze(subnets, enis, instance_names):
    """サブネットごとに {IP: 使用情報} を作る"""
    used_by_subnet = defaultdict(dict)
    for eni in enis:
        common = {
            "eni": eni["NetworkInterfaceId"],
            "eni_name": tag_name(eni.get("TagSet")),
            "type": eni.get("InterfaceType", "interface"),
            "attached": attached_to(eni, instance_names),
            "desc": eni.get("Description", ""),
            "status": eni.get("Status", ""),
        }
        sid = eni["SubnetId"]
        for p in eni.get("PrivateIpAddresses", []):
            ip = ipaddress.ip_address(p["PrivateIpAddress"])
            used_by_subnet[sid][ip] = {
                **common,
                "kind": "プライマリ" if p.get("Primary") else "セカンダリ",
                "public": (p.get("Association") or {}).get("PublicIp", ""),
            }
        # プレフィックス委任（EKS の VPC CNI などの /28）は丸ごと使用中扱い
        for pre in eni.get("Ipv4Prefixes", []):
            net = ipaddress.ip_network(pre["Ipv4Prefix"])
            for ip in net:
                used_by_subnet[sid].setdefault(
                    ip, {**common, "kind": f"プレフィックス委任 {net}", "public": ""})

    results = []
    for s in subnets:
        net = ipaddress.ip_network(s["CidrBlock"])
        reserved = reserved_ips(net)
        used = used_by_subnet.get(s["SubnetId"], {})
        results.append({
            "subnet": s, "net": net, "reserved": reserved, "used": used,
            "free_count": net.num_addresses - len(reserved) - len(used),
        })
    return results


def free_ranges(net, used_ips):
    """空いている IP を (開始, 終了, 個数) の連続範囲にまとめる"""
    taken = set(reserved_ips(net)) | set(used_ips)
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
