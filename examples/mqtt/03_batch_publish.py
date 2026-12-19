#!/usr/bin/env python3
"""
03 — Batch / High-throughput Publish

Demonstrates:
  - Publishing a burst of messages in a tight loop
  - QoS 0 vs QoS 1 trade-offs
  - Re-using a single MQTT connection for many publishes
  - Simulating multiple devices with different payloads
  - Throttling with a configurable publish interval
  - Graceful handling of back-pressure / queued messages

Useful for load-testing the MQTT → Kafka → Cassandra pipeline or for
simulating a fleet of sensors that report every few seconds.

Run:
    python examples/mqtt/03_batch_publish.py --count 50 --interval 0.1
    python examples/mqtt/03_batch_publish.py --count 1000 --qos 0 --interval 0.01
    MQTT_HOST=192.168.1.50 python examples/mqtt/03_batch_publish.py --count 20
"""

# pylint: disable=invalid-name,duplicate-code  # digit-prefixed name; standalone examples
from __future__ import annotations

import argparse
import json
import os
import random
import signal
import time
import uuid

import paho.mqtt.client as mqtt

MQTT_HOST = os.getenv("MQTT_HOST", "localhost")
MQTT_PORT = int(os.getenv("MQTT_PORT", "1883"))
ORG = os.getenv("ORG", "myorg")
PROJECT = os.getenv("PROJECT", "myproject")
COLLECTION = os.getenv("COLLECTION", "sensors")


class _StopFlag:  # pylint: disable=too-few-public-methods
    """Mutable flag set by the signal handler to request a clean stop."""

    requested = False


def _handle_signal(signum, _frame):
    print(f"\n[MAIN] Signal {signum} — stopping after current message ...")
    _StopFlag.requested = True


signal.signal(signal.SIGINT, _handle_signal)
signal.signal(signal.SIGTERM, _handle_signal)


def make_payload(device_id: str, seq: int) -> dict:
    """Generate a realistic sensor reading with small random variation."""
    return {
        "sensor_id": device_id,
        "seq": seq,
        "temperature": round(20 + random.uniform(-3, 5), 2),
        "humidity": round(55 + random.uniform(-10, 10), 1),
        "pressure": round(1013 + random.uniform(-8, 8), 1),
        "battery": round(3.7 + random.uniform(-0.2, 0.1), 2),
        "ts": int(time.time() * 1000),
    }


class _Stats:  # pylint: disable=too-few-public-methods
    """Counters shared between the publish loop and the paho callbacks."""

    def __init__(self) -> None:
        self.acked = 0
        self.failed = 0
        self.sent = 0
        self.pending: list = []


def _parse_args() -> argparse.Namespace:
    """Parse command-line flags."""
    parser = argparse.ArgumentParser(description="Batch MQTT publish example")
    parser.add_argument(
        "--count",
        type=int,
        default=20,
        help="Number of messages to publish (0 = infinite until Ctrl+C)",
    )
    parser.add_argument("--interval", type=float, default=0.2, help="Seconds between publishes")
    parser.add_argument("--qos", type=int, default=1, choices=[0, 1], help="MQTT QoS level")
    parser.add_argument(
        "--devices", type=int, default=3, help="Number of simulated device IDs to rotate"
    )
    parser.add_argument("--topic", default=None, help="Override MQTT topic")
    return parser.parse_args()


def _build_client(stats: _Stats) -> mqtt.Client:
    """Create an MQTT client with callbacks wired to the shared stats."""
    client = mqtt.Client(
        callback_api_version=mqtt.CallbackAPIVersion.VERSION2,
        client_id=f"cenotoo-batch-{uuid.uuid4().hex[:6]}",
    )

    # Optional auth
    username = os.getenv("MQTT_USERNAME", "")
    password = os.getenv("MQTT_PASSWORD", "")
    if username and password:
        client.username_pw_set(username, password)

    def on_publish(_cli, _userdata, _mid, _reason_code=None, _properties=None):
        stats.acked += 1

    def on_disconnect(_cli, _userdata, _flags, reason_code, _properties=None):
        if reason_code != 0:
            print(f"[MQTT] Disconnect rc={reason_code}")

    client.on_publish = on_publish
    client.on_disconnect = on_disconnect
    return client


def _publish_one(client, args, topic, device, stats) -> None:
    """Publish one message and update the QoS bookkeeping."""
    seq = stats.sent
    payload = make_payload(device, seq)
    result = client.publish(topic, json.dumps(payload), qos=args.qos)

    if args.qos == 1:
        # For QoS 1 we can optionally wait; here we fire-and-forget
        # and let on_publish count acks asynchronously.
        stats.pending.append(result)
        # Prune completed
        stats.pending = [r for r in stats.pending if not r.is_published()]
    elif result.rc != mqtt.MQTT_ERR_SUCCESS:
        # QoS 0 — no ack, just check rc
        stats.failed += 1

    print(
        f"  [{seq:4d}] {device}  temp={payload['temperature']:5.1f}°C  "
        f"hum={payload['humidity']:4.1f}%  → mid={result.mid}"
    )


def _publish_loop(client, args, topic, stats, start) -> None:
    """Publish until --count is reached or a stop signal arrives."""
    device_ids = [f"sensor-{i:02d}" for i in range(1, args.devices + 1)]
    while not _StopFlag.requested:
        if args.count and stats.sent >= args.count:
            break

        device = random.choice(device_ids)
        stats.sent += 1
        _publish_one(client, args, topic, device, stats)

        if args.interval > 0:
            time.sleep(args.interval)

        # Periodic stats
        if stats.sent % 20 == 0:
            elapsed = time.time() - start
            rate = stats.sent / elapsed if elapsed > 0 else 0
            print(
                f"  -- {stats.sent} sent, {stats.acked} acked, {len(stats.pending)} pending, "
                f"{rate:.1f} msg/s --"
            )


def main() -> None:
    """Publish a batch of simulated sensor readings."""
    args = _parse_args()
    topic = args.topic or f"{ORG}/{PROJECT}/{COLLECTION}"
    stats = _Stats()
    client = _build_client(stats)

    print(f"[MQTT] Connecting to {MQTT_HOST}:{MQTT_PORT}  topic='{topic}'  qos={args.qos}")
    client.connect(MQTT_HOST, MQTT_PORT, keepalive=60)
    client.loop_start()
    time.sleep(0.8)  # CONNACK

    print(
        f"[PUBLISH] Sending {args.count if args.count else '∞'} messages "
        f"every {args.interval}s across {args.devices} device(s) — Ctrl+C to stop"
    )
    print("-" * 60)

    start = time.time()

    try:
        _publish_loop(client, args, topic, stats, start)
    finally:
        # Wait for pending QoS 1 acks
        if args.qos == 1 and stats.pending:
            print(f"[PUBLISH] Waiting for {len(stats.pending)} pending acks ...")
            for r in stats.pending:
                try:
                    r.wait_for_publish(timeout=3)
                except RuntimeError:
                    stats.failed += 1

        time.sleep(0.3)
        client.loop_stop()
        client.disconnect()

        elapsed = time.time() - start
        rate = stats.sent / elapsed if elapsed > 0 else 0
        print("-" * 60)
        print(
            f"[DONE] Sent={stats.sent}  Acked={stats.acked}  Failed={stats.failed}  "
            f"Elapsed={elapsed:.1f}s  Rate={rate:.1f} msg/s"
        )
        print(f"       Kafka topic: {ORG}.{PROJECT}.{COLLECTION}")
        print("       Verify: check Cassandra row count or Kafka consumer lag.")


if __name__ == "__main__":
    main()
