"""Apply versioned SQL migrations from postgres/migrations/ to the Cenotoo metadata DB.

Usage: python migrate.py [--status | --baseline] [--dir PATH]
Exit codes: 0 ok, 1 error (failed migration rolled back), 2 checksum mismatch.
"""

import argparse
import hashlib
import os
import sys
from pathlib import Path

import psycopg2

DEFAULT_DIR = Path(__file__).resolve().parent / "migrations"
# Arbitrary constant shared by every runner so concurrent runs serialise.
LOCK_KEY = 727_001_337

EXIT_OK, EXIT_ERROR, EXIT_CHECKSUM = 0, 1, 2

CREATE_TABLE = """
CREATE TABLE IF NOT EXISTS schema_migrations (
    version TEXT PRIMARY KEY,
    checksum TEXT NOT NULL,
    applied_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
)
"""


def connect():
    """Open a connection using the POSTGRES_* environment variables."""
    return psycopg2.connect(
        host=os.environ.get("POSTGRES_HOST", "localhost"),
        port=int(os.environ.get("POSTGRES_PORT", "5432")),
        dbname=os.environ.get("POSTGRES_DB", "cenotoo"),
        user=os.environ.get("POSTGRES_USER", "cenotoo"),
        password=os.environ.get("POSTGRES_PASSWORD", "cenotoo"),
    )


def load_migrations(directory):
    """Return (version, checksum, sql) for each *.sql file in directory, sorted."""
    migrations = []
    for path in sorted(directory.glob("*.sql")):
        sql = path.read_bytes()
        migrations.append((path.stem, hashlib.sha256(sql).hexdigest(), sql.decode("utf-8")))
    return migrations


def applied_checksums(conn):
    """Ensure schema_migrations exists and return {version: checksum} for applied migrations."""
    with conn, conn.cursor() as cur:
        cur.execute(CREATE_TABLE)
        cur.execute("SELECT version, checksum FROM schema_migrations")
        return dict(cur.fetchall())


def checksum_mismatches(migrations, applied):
    """Return (version, applied, current) for applied migrations whose file has changed."""
    return [
        (version, applied[version], checksum)
        for version, checksum, _ in migrations
        if version in applied and applied[version] != checksum
    ]


def record(cur, version, checksum):
    """Record a migration as applied."""
    cur.execute(
        "INSERT INTO schema_migrations (version, checksum) VALUES (%s, %s)", (version, checksum)
    )


def run(args):
    """Apply pending migrations, or report status, according to args."""
    migrations = load_migrations(args.dir)
    conn = connect()
    try:
        with conn, conn.cursor() as cur:
            cur.execute("SELECT pg_advisory_lock(%s)", (LOCK_KEY,))
        applied = applied_checksums(conn)

        mismatches = checksum_mismatches(migrations, applied)
        for version, recorded, current in mismatches:
            print(
                f"checksum mismatch: {version} was applied with {recorded[:12]} "
                f"but the file is now {current[:12]}; never edit an applied migration",
                file=sys.stderr,
            )
        if mismatches:
            return EXIT_CHECKSUM

        pending = [m for m in migrations if m[0] not in applied]
        if args.status:
            for version, _, _ in migrations:
                print(f"{'applied' if version in applied else 'pending'}  {version}")
            print(f"{len(pending)} pending")
            return EXIT_OK

        print(f"{len(pending)} pending")
        for version, checksum, sql in pending:
            try:
                with conn, conn.cursor() as cur:
                    if not args.baseline:
                        cur.execute(sql)
                    record(cur, version, checksum)
            except psycopg2.Error as exc:
                print(f"migration {version} failed and was rolled back: {exc}", file=sys.stderr)
                return EXIT_ERROR
            print(f"{'baselined' if args.baseline else 'applied'} {version}")
        return EXIT_OK
    finally:
        conn.close()


def main():
    """Parse command-line arguments and run the migrator."""
    parser = argparse.ArgumentParser(description="Apply Cenotoo PostgreSQL migrations.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--status", action="store_true", help="list applied/pending migrations")
    mode.add_argument(
        "--baseline", action="store_true", help="record pending migrations without running them"
    )
    parser.add_argument("--dir", type=Path, default=DEFAULT_DIR, help="migrations directory")
    args = parser.parse_args()
    try:
        return run(args)
    except psycopg2.Error as exc:
        print(f"migration runner error: {exc}", file=sys.stderr)
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
