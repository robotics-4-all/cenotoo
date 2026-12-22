# Cenotoo Example Notebooks

All notebooks use **API-key authentication**. There is no username/password or
JWT step. You need an existing project UUID and at least its `master` API key;
optional `write`/`read` keys demonstrate least privilege.

IoTO (Nostradamus IoT Observatory) is a time-series IoT platform: devices publish
telemetry over REST, MQTT, or CoAP; the platform stores it in Cassandra and
exposes queries, aggregations, devices, shadows, and alert rules.

## Auth model

Cenotoo has two auth planes:

| Plane | Credential | Operations |
|---|---|---|
| Management | dashboard (or JWT) | create/delete **projects**, mint/list **API keys**, user admin |
| Data plane | `X-API-Key` scoped `read` / `write` / `master` | collections, ingest, query, statistics, stream, export, devices, shadow, rules |

A project-scoped key cannot create a project or mint another key. Those stay in
the dashboard.

> **Who can create keys:** only superadmins. Org admins can no longer create
> API keys, so ask a superadmin (Users, API Keys in the dashboard). Legacy keys
> you already use keep working until someone revokes them. Everything the notebooks do is data-plane, so they never ask for a
password.

## What you need

1. `CENOTOO_BASE_URL` — API origin, without `/api/v1`.
2. `CENOTOO_PROJECT_ID` — project UUID from the dashboard.
3. `CENOTOO_MASTER_KEY` — master key for that project, shown once on create.
4. Optional `CENOTOO_WRITE_KEY` / `CENOTOO_READ_KEY`; when omitted they fall back
   to the master key.

Create the key in the dashboard's **API Keys** tab. The raw value is revealed
once in the create/regenerate dialog; copy it then. The table shows only a
fingerprint (`first8…last4`) afterwards.

## Notebooks

| # | Notebook | Covers |
|---|----------|--------|
| 01 | `01_rest_setup_projects_collections.ipynb` | key identity check, collection create/list/get/404, cleanup |
| 02 | `02_api_keys_data_lifecycle.ipynb` | scope boundaries, write ingest, read query, master delete, vanish proof |
| 03 | `03_mqtt_ingestion.ipynb` | MQTT auth (`username=<project UUID>`, `password=<write key>`), QoS 1 publish, REST read-back |
| 04 | `04_coap_ingestion.ipynb` | CoAP `POST /{org}/{project}/{collection}?key=`, size/key negatives, REST read-back |
| 05 | `05_flink_aggregation_pipeline.ipynb` | collection-scoped Flink avg job, burst ingest, delete-404 proof |
| 06 | `06_async_client_smoke.ipynb` | `AsyncNostradamusClient(api_key=...)` parity with the sync client |
| 07 | `07_rest_api_plain_http_soil_demo.ipynb` | the same data plane with plain `requests`, no SDK |
| 08 | `08_rest_sdk_ingest_aggregate_retrieve.ipynb` | SDK end-to-end: batch ingest, filters, ordering, avg/max/count/distinct, delete |
| 09 | `09_mqtt_ingest_simple_readback.ipynb` | MQTT publish + SDK read-back and aggregation |
| 10 | `10_key_only_quickstart.ipynb` | shortest REST quickstart: one reading, read-back, `avg` |
| 11 | `11_key_only_rest_pipeline.ipynb` | filters, ordering, pagination, metrics, CSV export, SSE stream |
| 12 | `12_key_only_mqtt_device.ipynb` | MQTT device flow with a wrong-topic negative |
| 13 | `13_key_only_coap_device.ipynb` | CoAP device flow with size/key negatives |
| 14 | `14_key_only_devices_shadow_rules.ipynb` | device registry, desired/reported/delta shadow, alert rules |

Run order: **01 -> 02 -> 03/04 -> 05 -> 06 -> 07 -> 08 -> 09 -> 10 -> 11 -> 12/13 -> 14**.
Notebooks are independent; the order is only a learning path.

Every notebook creates a uniquely named scratch collection and deletes only that
collection. Set `CENOTOO_COLLECTION_ID` to reuse an existing collection instead;
it is then never deleted. Each notebook requires an exact schema match, and the
schemas differ (`01`/`02`/`07`/`08` use four fields, `03`/`04`/`09` use four,
`05` uses two, `06` uses two, `14` uses three), so leaving it unset is simplest.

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

CoAP is cluster-internal. Port-forward it before running notebooks 04 or 13:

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

The API stores only `sha256(raw_key)` in `api_keys`. The dashboard table shows a
**fingerprint**, not the raw key, so a value copied from the table will fail with
`403 Invalid API key`. The raw key is revealed only once, in the create/regenerate
dialog.

Create or regenerate a master key in the dashboard, copy the raw value from the
dialog into `CENOTOO_MASTER_KEY`, and confirm the key belongs to the project UUID
in `CENOTOO_PROJECT_ID` (the lookup matches both). Restart the kernel after
editing `.env`.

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
| Missing project/key variables | Print SKIP with the missing names, stop |
| Master key cannot create collections (403) | Print dashboard instructions, stop |
| MQTT broker unreachable | Print SKIP, stop |
| CoAP bridge unreachable | Print SKIP with the port-forward command |
| No Flink Gateway (503) | Notebook 05 skips |
| Per-key stats 500 | Skip that cell (known server GROUP BY issue) |

Each notebook deletes only what it created.
