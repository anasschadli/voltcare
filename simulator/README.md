# VoltCare charger simulator

Owner: Anass CHADLI

Simulates 10 to 20 charging points (BF-02 in the CDC) and publishes their
status, sessions and measurements on MQTT, the way a real OCPP charger would.
This is the live simulator for the demo. The offline dataset generator used to
train the model stays in `ai-service/` (`voltcare-simulate`).

## Stack

- Python, with the open source `ocpp` library
- MQTT, with a local Mosquitto broker
- Message format: see the interface contracts (topics, payloads, QoS)

## How to run

Nothing to run yet. Once the code lands, this section will cover:

1. starting Mosquitto locally
2. installing the Python dependencies
3. starting the simulator with the number of bornes and the interval

Settings come from environment variables; see `.env.example` at the root.
