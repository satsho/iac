-- 1回の収集 = 1スナップショット。過去分を残して前日比を出す
CREATE TABLE snapshots (
    id          BIGSERIAL PRIMARY KEY,
    started_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    finished_at TIMESTAMPTZ,
    status      TEXT NOT NULL,          -- running / ok / error
    message     TEXT
);

CREATE TABLE subnets (
    snapshot_id   BIGINT NOT NULL REFERENCES snapshots(id) ON DELETE CASCADE,
    subnet_id     TEXT   NOT NULL,
    region        TEXT   NOT NULL,
    vpc_id        TEXT   NOT NULL,
    vpc_name      TEXT,
    name          TEXT,
    az            TEXT,
    cidr          CIDR   NOT NULL,
    total         INT    NOT NULL,
    reserved      INT    NOT NULL,
    used          INT    NOT NULL,
    free          INT    NOT NULL,
    aws_available INT,
    PRIMARY KEY (snapshot_id, subnet_id)
);

CREATE TABLE ip_usage (
    snapshot_id BIGINT NOT NULL,
    subnet_id   TEXT   NOT NULL,
    ip          INET   NOT NULL,
    eni_id      TEXT,
    eni_name    TEXT,
    eni_type    TEXT,
    kind        TEXT,                   -- プライマリ / セカンダリ / プレフィックス委任
    attached    TEXT,                   -- インスタンスIDと名前、または RequesterId
    description TEXT,
    public_ip   TEXT,
    eni_status  TEXT,
    PRIMARY KEY (snapshot_id, subnet_id, ip),
    FOREIGN KEY (snapshot_id, subnet_id)
        REFERENCES subnets (snapshot_id, subnet_id) ON DELETE CASCADE
);

CREATE INDEX ip_usage_ip_idx ON ip_usage (ip);
