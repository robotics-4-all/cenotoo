# Cenotoo Example Notebooks

Two tracks, picked by the credentials you hold:

| Track | Notebooks | Credential | Use when |
|---|---|---|---|
| **Key-only** | `10` - `14` | project UUID + `X-API-Key` (`master`/`write`/`read`) | you have API keys but no admin password |
| **Admin / JWT** | `01` - `09` | username + password (JWT) plus API keys | you can provision projects and mint keys |

IoTO (Nostradamus IoT Observatory) is a time-series IoT platform: devices
publish telemetry over REST, MQTT, or CoAP; the platform stores it in Cassandra
and exposes queries, aggregations, devices, shadows, and alert rules.

Plain `requests` is used throughout the key-only set. The admin set uses
`nostradamus-ioto-sdk` and the same REST surface.

## Why two tracks exist

Cenotoo's REST API has two auth planes:

| Plane | Credential | Operations |
|---|---|---|
| Management | `POST /api/v1/token` (username/password -> JWT) | create/delete **projects**, mint/list **API keys**, user admin |
| Data plane | `X-API-Key` scoped `read` / `write` / `master` | collections, ingest, query, statistics, stream, export, devices, shadow, rules |

A project-scoped key cannot create a project or mint another key - those are
management-plane operations. So notebooks `01`-`09`
stop at their first provisioning cell when run with keys only; that is not a
policy against password auth, it is the boundary of the data plane. The key-only
notebooks start from a project and a master key that already exist (dashboard or
admin), and never ask for a password.

## Key-only notebooks (no password)

Prerequisites:

1. a project UUID (visible in the dashboard URL),
2. a `master` API key for that project (shown once when created),
3. optional `write` / `read` keys - if omitted, the master key is used.

| # | Notebook | Covers |
|---|----------|--------|
| 10 | `10_key_only_quickstart.ipynb` | auth model, key check, scratch collection, one ingest, read-back, avg stat, cleanup |
| 11 | `11_key_only_rest_pipeline.ipynb` | batch ingest, projections, `eq`/`gt`/`in`/`or` filters, ordering, pagination, avg/count/max/distinct over intervals, metrics, CSV export, SSE stream, delete-by-key |
| 12 | `12_key_only_mqtt_device.ipynb` | MQTT device auth (`username=project UUID`, `password=write key`), QoS 1 publish, batch publish, wrong-topic failure |
| 13 | `13_key_only_coap_device.ipynb` | CoAP `POST /{org}/{project}/{collection}?key=`, size/key negatives, read-back |
| 14 | `14_key_only_devices_shadow_rules.ipynb` | device registry, `desired`/`reported`/`delta` shadow, alert rules with a disabled webhook |

Run order: **10 -> 11 -> 12 / 13 -> 14**. Notebook 14 is independent of the
others; 12 and 13 need a reachable broker/bridge.

Every key-only notebook creates a uniquely named scratch collection and deletes
it at the end. Set `CENOTOO_COLLECTION_ID` to reuse an existing collection
instead - it is then never deleted.

## Admin / JWT notebooks

| # | Notebook | Covers |
|---|----------|--------|
| 01 | `01_rest_setup_projects_collections.ipynb` | auth, org guard, project + collection CRUD, 404 negative |
| 02 | `02_api_keys_data_lifecycle.ipynb` | keys lifecycle, raw-key auth, send/get/statistics/delete + vanish |
| 03 | `03_mqtt_ingestion.ipynb` | MQTT QoS 1 publish `{org}/{project}/{collection}` + SDK verify |
| 04 | `04_coap_ingestion.ipynb` | CoAP `POST /{org}/{project}/{collection}?key=` + SDK verify |
| 05 | `05_flink_aggregation_pipeline.ipynb` | avg(temperature) 1-min tumbling window + DELETE 404 proof |
| 06 | `06_async_client_smoke.ipynb` | async client parity + no-leakage audit |
| 07 | `07_rest_api_plain_http_soil_demo.ipynb` | plain-`requests` REST walkthrough (JWT + API keys) |
| 08 | `08_rest_sdk_ingest_aggregate_retrieve.ipynb` | REST end-to-end, SDK only |
| 09 | `09_mqtt_ingest_simple_readback.ipynb` | MQTT end-to-end (simple) with SDK read-back |

These need `CENOTOO_USERNAME` + `CENOTOO_PASSWORD` (or the values from
`.secrets/credentials.txt`) for the management cells.

## Setup

```bash
pip install -r examples/notebooks/requirements.txt
cp examples/notebooks/env.example .env
```

### Key-only environment

| Variable | Required | Meaning |
|---|---|---|
| `CENOTOO_BASE_URL` | yes | API origin, without `/api/v1` (a suffix is stripped) |
| `CENOTOO_PROJECT_ID` | yes | project UUID |
| `CENOTOO_MASTER_KEY` | yes | `master` key for that project |
| `CENOTOO_WRITE_KEY` | no | defaults to the master key |
| `CENOTOO_READ_KEY` | no | defaults to the write key |
| `CENOTOO_COLLECTION_ID` | no | reuse an existing collection; never deleted |
| `CENOTOO_CA_BUNDLE` | no | PEM bundle for a private CA (auto-detects `cenotoo-local-ca.crt`) |
| `CENOTOO_VERIFY_TLS` | no | `false` disables TLS verification (dev only) |

### MQTT and CoAP

| Variable | Default | Meaning |
|---|---|---|
| `MQTT_HOST` | `mqtt.cenotoo.local` | broker host |
| `MQTT_PORT` | `8883` | broker port |
| `MQTT_USE_TLS` | `true` | enable TLS |
| `MQTT_CA_CERT` | `CENOTOO_CA_BUNDLE` | broker CA |
| `COAP_HOST` | `localhost` | CoAP bridge host |
| `COAP_PORT` | `5683` | CoAP bridge port |

CoAP is cluster-internal. Port-forward it before running notebook 13:

```bash
kubectl -n cenotoo port-forward svc/cenotoo-coap-bridge 5683:5683
```

### Exposed TLS interfaces (current deployment)

| Service | URL |
|---|---|
| REST API | `https://api.cenotoo.local` |
| Dashboard | `https://dashboard.cenotoo.local` |
| MQTT | `mqtts://mqtt.cenotoo.local:8883` |

Ensure DNS (or `/etc/hosts`) resolves the three names to the ingress IP:

```
172.16.63.190 api.cenotoo.local dashboard.cenotoo.local mqtt.cenotoo.local
```

For the self-signed local deployment, point `CENOTOO_CA_BUNDLE` / `MQTT_CA_CERT`
at `cenotoo-local-ca.crt` (the notebooks also auto-detect it in the repo root and
two directories up). For public ACME/Let's Encrypt certificates, leave the CA
variables unset.

## API behaviour the notebooks rely on

- **Ingest is asynchronous**: `REST -> Kafka -> consumer -> Cassandra`. A `200`
  from `send_data` means accepted; reads poll until the row is visible.
- **`statistics` needs `interval` for real aggregation**. Without it the endpoint
  returns raw rows. Supported stats: `avg`, `min`, `max`, `sum`, `count`,
  `distinct`. `p50`/`p90`/`p95`/`p99` pass validation but are not implemented by
  the aggregation path.
- **`order_by`** is applied after the DB fetch and before `offset`/`limit`; for
  stable pagination over large collections, narrow with time filters first.
- **`delete_data` needs `master`** and accepts `key`, `timestamp_from`,
  `timestamp_to`, or both.
- **Deleting a collection** drops its Cassandra table and Kafka topic.
- **A key cannot mint keys or create projects** - use the dashboard or a JWT.
- **List endpoints are paginated**: `/projects`, `/collections`, and `/devices`
  return `{"items": [...], "total": N, "offset": N, "limit": N}`. `/rules`
  returns a bare list.
- **Configuration** is loaded from the nearest `.env`; the setup cell prints the
  resolved path and a short fingerprint of the key actually used. For a one-off
  in-notebook override, define `MASTER_KEY_OVERRIDE` before the setup cell.

## Troubleshooting 403: "Invalid API key"

The API stores only `sha256(raw_key)` in `api_keys`. The dashboard's API Keys
table returns and copies that stored **hash**, not the raw key, so a value copied
from the table will always fail with `403 Invalid API key`. The raw key is
returned only once, by the create/regenerate response.

Get a usable key by creating or regenerating one:

```bash
TOKEN=$(curl -s -X POST "$BASE/api/v1/token" \
  -d "username=$CENOTOO_USERNAME&password=$CENOTOO_PASSWORD" | jq -r .access_token)

curl -s -X POST "$BASE/api/v1/projects/$CENOTOO_PROJECT_ID/keys" \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"key_type":"master"}' | jq -r .api_key
```

Put that value in `CENOTOO_MASTER_KEY`. Also confirm the key belongs to the same
project UUID you put in `CENOTOO_PROJECT_ID`; the lookup matches both.

## Troubleshooting TLS: "unable to get local issuer certificate"

This means `requests` is trusting a private CA that did not issue the server
certificate. Public Let's Encrypt deployments must not point at
`cenotoo-local-ca.crt`. Blank all of these in `.env`:

```dotenv
CENOTOO_CA_BUNDLE=
REQUESTS_CA_BUNDLE=
SSL_CERT_FILE=
MQTT_CA_CERT=
```

`REQUESTS_CA_BUNDLE` and `SSL_CERT_FILE` are read by `requests`/OpenSSL directly
and override the notebook's `verify=` argument. Restart the kernel (or Jupyter)
after editing `.env`; `load_dotenv()` does not overwrite variables already in the
kernel environment. The notebooks now auto-detect `cenotoo-local-ca.crt` only for
`localhost`, `*.local`, and private IPs.

Verify from the same shell that starts Jupyter:

```bash
curl -sS -o /dev/null -w '%{http_code} %{ssl_verify_result}\n' https://api.<domain>/health
```

## Troubleshooting a notebook that looks stuck

Ingest is asynchronous. After `send_data` returns 200, the notebook polls the read
endpoint for up to 90 s and prints `poll N: rows=...` every ~10 s. If it times out:

1. check the `cwd`, `API`, and `project` printed in the setup cell — the notebook
   must run where `load_dotenv()` can find your `.env`;
2. `curl -k https://<api-host>/api/v1/health`;
3. `kubectl -n cenotoo logs deploy/kafka-cassandra-consumer --tail=100`;
4. call `GET .../metrics`: `record_count` stays 0 while the consumer is down;
5. confirm the consumer pod is running in the `cenotoo` namespace.

A `200` from `send_data` only means Kafka accepted the record; it does not mean
Cassandra has it yet.

## Skip behaviour (never fail on environment gaps)

| Situation | Behaviour |
|-----------|-----------|
| Missing key-only variables | Print SKIP with the missing names, stop |
| Master key cannot create collections (403) | Print dashboard instructions, stop |
| MQTT broker unreachable | Print SKIP, stop |
| CoAP bridge unreachable | Print SKIP with the port-forward command |
| No Flink Gateway (503) | Notebook 05 skips |
| Per-key stats 500 | Skip that cell (known server GROUP BY issue) |

Each notebook deletes only what it created.
