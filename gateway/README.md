# VoltCare gateway

Owner: Radouane OUKIK

Subscribes to the chargers' MQTT topics and pushes the messages into
Salesforce as Platform Events through the Salesforce REST API (BF-03 in the
CDC). Status changes go through immediately; measurements are sent in batches
to stay within the Developer Edition API limits.

## Stack

- Node-RED or a Python script (to decide as a team)
- MQTT client on the Mosquitto broker
- Salesforce REST API, OAuth 2.0 through a Connected App

## How to run

Nothing to run yet. Once the code lands, this section will cover:

1. the Connected App to create in Salesforce and its OAuth flow
2. installing the dependencies
3. starting the gateway against the local broker

Credentials come from environment variables; see `.env.example` at the root.
Never commit the real values.
