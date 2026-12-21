# PostgreSQL Migrations and Scoped API Keys Rollout

The metadata database (organizations, projects, users, API keys) is versioned with plain SQL files and a small runner. Nothing else changes the schema after first boot.

## How it works

| Piece | Path | Role |
|---|---|---|
| Migrations | `postgres/migrations/NNNN_name.sql` | Forward-only, applied in filename order |
| Runner | `postgres/migrate.py` | Applies pending files, one transaction each, under a Postgres advisory lock |
| Image | `postgres/Dockerfile.migrate` | `cenotoo-migrate:latest`, built by `scripts/build-images.sh` |
| History | `schema_migrations` table | `version`, `checksum` (SHA-256 of the file), `applied_at` |
| Fresh-volume seed | `postgres/init.sql` | Frozen byte copy of `0001_baseline.sql` |

Current migrations:

- `0001_baseline.sql`: the original schema, written with `IF NOT EXISTS` everywhere. It's a no-op on an existing database, except that it creates `user_projects` if a production database never had it.
- `0002_scoped_api_keys.sql`: scoped API keys. It adds the columns on `api_keys`, the tables `api_key_organizations`, `api_key_projects` and `api_key_audit`, the integrity triggers, and the `cenotoo_key_authorize` and `cenotoo_key_principal` functions shared by the API, MQTT auth and the CoAP bridge. It's additive: legacy rows keep their `project_id` and keep authenticating.

## Running the runner

Connection settings come from `POSTGRES_HOST`, `POSTGRES_PORT`, `POSTGRES_DB`, `POSTGRES_USER` and `POSTGRES_PASSWORD`.

```bash
cd postgres
python migrate.py --status     # list applied and pending, change nothing
python migrate.py              # apply pending migrations
python migrate.py --baseline   # record pending migrations without running them
python migrate.py --dir PATH   # use another migrations directory
```

Exit codes:

| Code | Meaning |
|---|---|
| `0` | OK |
| `1` | A migration failed and was rolled back, or the runner couldn't reach the database |
| `2` | Checksum mismatch: an already-applied migration file was edited |

Concurrent runs queue behind the advisory lock, so it's safe to start the runner from several places. On k3s, `scripts/init-postgres-schema.sh` runs it as a one-shot pod and then seeds the first organization and admin user. It's safe to re-run.

Use `--baseline` only on a database whose schema already matches a migration but that has no history for it. Don't use it to skip `0002`.

## Adding a migration

1. Create `postgres/migrations/NNNN_short_name.sql`, with the next number.
2. Write it to be idempotent (`IF NOT EXISTS`, `CREATE OR REPLACE`, `DROP TRIGGER IF EXISTS` before `CREATE TRIGGER`). It must be safe to run twice.
3. Never edit a migration that has shipped. The runner stops with exit code `2`. Fix forward with a new file.
4. Run `python migrate.py --status` against a scratch database, then apply it.
5. Run the DB tests: `pytest postgres/tests -v`. They start a throwaway `postgres:16-alpine` container, or use `MIGRATE_TEST_PG_HOST`, `MIGRATE_TEST_PG_PORT`, `MIGRATE_TEST_PG_USER` and `MIGRATE_TEST_PG_PASSWORD` if set.
6. Rebuild the migrate image (`bash scripts/build-images.sh`) so it carries the new file.

`init.sql` and the `cenotoo-postgres-init` ConfigMap stay frozen at `0001`. Never add later migrations to them. If you ever change the baseline, regenerate both and check for drift:

```bash
./scripts/gen-init-sql.sh           # rewrite postgres/init.sql and the k8s ConfigMap
./scripts/gen-init-sql.sh --check   # exit 1 if either differs from 0001_baseline.sql
```

Run `--check` before every commit that touches `postgres/`.

## Production rollout runbook (scoped API keys)

Production has no `schema_migrations` table yet, so the first run applies `0001` and `0002`. Plan for a short maintenance window, though old services keep working while the migration runs.

1. **Back up.** Take a custom-format dump and confirm it's readable.

   ```bash
   pg_dump -Fc -h <host> -U <user> <db> > cenotoo-pre-scoped-keys-$(date +%F).dump
   pg_restore --list cenotoo-pre-scoped-keys-*.dump | head
   ```

2. **Pre-check for duplicate key hashes.** `0002` adds a unique index on the key hash. This query must return no rows:

   ```sql
   SELECT api_key, count(*) FROM api_keys GROUP BY 1 HAVING count(*) > 1;
   ```

   If it returns rows, rotate or delete the duplicates first.

3. **Check status.** You should see `0001_baseline` and `0002_scoped_api_keys` pending.

   ```bash
   python migrate.py --status
   ```

4. **Run the migrations.** Use the `cenotoo-migrate` image (or `scripts/init-postgres-schema.sh` on k3s), then run `python migrate.py --status` again and expect `0 pending`.

5. **Verify the schema.**

   ```sql
   SELECT version FROM schema_migrations ORDER BY version;
   SELECT to_regclass('user_projects'), to_regclass('api_key_organizations'),
          to_regclass('api_key_projects'), to_regclass('api_key_audit');
   SELECT count(*) FROM api_keys WHERE project_id IS NOT NULL;  -- legacy keys, unchanged count
   ```

   All four tables must exist and both versions must be listed.

6. **Rolling deploy, in this order.** Each step is safe on its own because the schema change is additive.
   1. MQTT auth and the CoAP bridge.
   2. The API.
   3. The dashboard.

7. **Smoke test.** An existing legacy key must still work on the API, MQTT and CoAP. Then, as a superadmin, create a scoped key (dashboard: Users, API Keys), use it, revoke it, and confirm the next request fails.

8. **Tell your org admins.** They can no longer create keys. A superadmin manages them under Users, API Keys, or through `/api/v1/api-keys`.

### Rollback

- **Application:** redeploy the previous images. The schema stays compatible with legacy keys. Scoped keys stop working until you redeploy the new version.
- **Schema (only if you must):** restore the dump from step 1 with `pg_restore`. Anything written after the backup is lost. The manual alternative is dropping the `0002` objects by hand, deleting scoped rows (`DELETE FROM api_keys WHERE project_id IS NULL`), restoring the `NOT NULL` on `api_keys.project_id`, and deleting the `0002_scoped_api_keys` row from `schema_migrations`. Practise this on a copy first.
