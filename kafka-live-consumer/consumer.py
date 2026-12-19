"""Live consumer: tails one Kafka topic and logs incoming messages in real time."""

import logging
import os
import signal

from confluent_kafka import Consumer, KafkaError

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
)
logger = logging.getLogger(__name__)

# Kafka configurations from environment variables
KAFKA_BOOTSTRAP_SERVERS = os.getenv("KAFKA_BOOTSTRAP_SERVERS", "localhost:9092")
KAFKA_USERNAME = os.getenv("KAFKA_USERNAME", "")
KAFKA_PASSWORD = os.getenv("KAFKA_PASSWORD", "")
KAFKA_SASL_MECHANISM = os.getenv("KAFKA_SASL_MECHANISM", "SCRAM-SHA-512")
KAFKA_SECURITY_PROTOCOL = os.getenv("KAFKA_SECURITY_PROTOCOL", "SASL_PLAINTEXT")
COLLECTION_NAME = os.getenv("COLLECTION_NAME", "your_collection_name")
PROJECT_NAME = os.getenv("PROJECT_NAME", "your_project_name")
ORGANIZATION_NAME = os.getenv("ORGANIZATION_NAME", "your_organization_name")
GROUP_ID = os.getenv("GROUP_ID", f"{PROJECT_NAME}.{COLLECTION_NAME}_live_group")

_shutdown = False  # pylint: disable=invalid-name  # mutable flag; tests set it directly


def _signal_handler(signum, _frame):
    """Request a graceful shutdown on SIGTERM/SIGINT."""
    global _shutdown  # pylint: disable=global-statement  # tests read/write _mod._shutdown
    logger.info("Received signal %s, shutting down gracefully...", signum)
    _shutdown = True


signal.signal(signal.SIGTERM, _signal_handler)
signal.signal(signal.SIGINT, _signal_handler)


def get_kafka_consumer():
    """Build a Kafka consumer that reads only new messages (latest offset)."""
    consumer_config = {
        "bootstrap.servers": KAFKA_BOOTSTRAP_SERVERS,
        "group.id": GROUP_ID,
        "auto.offset.reset": "latest",
    }
    if KAFKA_USERNAME and KAFKA_PASSWORD:
        consumer_config.update(
            {
                "security.protocol": KAFKA_SECURITY_PROTOCOL,
                "sasl.mechanism": KAFKA_SASL_MECHANISM,
                "sasl.username": KAFKA_USERNAME,
                "sasl.password": KAFKA_PASSWORD,
            }
        )
    return Consumer(consumer_config)


def consume_and_broadcast(consumer, topic):
    """Poll `topic` and log each message until shutdown, then close the consumer."""
    consumer.subscribe([topic])
    logger.info("Subscribed to topic: %s (group: %s)", topic, GROUP_ID)

    try:
        while not _shutdown:
            msg = consumer.poll(1.0)
            if msg is None:
                continue
            if msg.error():
                if msg.error().code() == KafkaError._PARTITION_EOF:  # pylint: disable=protected-access
                    continue
                logger.error("Kafka error: %s", msg.error())
            else:
                # Placeholder for broadcasting the message
                logger.info("Received message: %s", msg.value().decode("utf-8"))
    except KeyboardInterrupt:
        logger.info("Interrupted by user")
    finally:
        logger.info("Closing consumer...")
        consumer.close()
        logger.info("Shutdown complete")


def main():
    """Entry point: consume the configured org.project.collection topic."""
    consume_and_broadcast(
        get_kafka_consumer(), f"{ORGANIZATION_NAME}.{PROJECT_NAME}.{COLLECTION_NAME}"
    )


if __name__ == "__main__":
    main()
