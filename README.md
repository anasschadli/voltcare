# voltcare

Salesforce platform for the intelligent management of an electric vehicle
charging station network. Simulated chargers publish their telemetry on MQTT,
a gateway pushes it into Salesforce, Salesforce asks an AI service for a
failure risk score, and a maintenance ticket is created automatically on a
fault or a high risk.

The full specification is in [docs/CDC_PFS_VoltCare.md](docs/CDC_PFS_VoltCare.md).

## Architecture

```text
[Simulated chargers: Python + OCPP]      simulator/
        │  MQTT
        ▼
[MQTT broker: Mosquitto]
        │
        ▼
[Gateway: MQTT → Salesforce REST API]    gateway/
        │  Platform Events (OAuth 2.0)
        ▼
[Salesforce Developer Edition]           salesforce/
  objects, Platform Event trigger,
  maintenance Flow, dashboard, portal
        │  REST callout (Named Credential + API key)
        ▼
[AI API: FastAPI, risk score 0-100]      ai-service/
```

## Repository layout

| Folder | What it holds | Owner |
| --- | --- | --- |
| `salesforce/` | Salesforce DX project: objects, Apex, triggers, Flows, permission sets, LWC | Ayoub Taouarda |
| `simulator/` | Live charger simulator (Python, `ocpp`, MQTT) | Anass CHADLI |
| `ai-service/` | Data pipeline, model training and the FastAPI risk-score API | Anass CHADLI |
| `gateway/` | MQTT to Salesforce gateway | Radouane OUKIK |
| `postman/` | Postman collections for each API | each API's owner |
| `docs/` | Specification, design docs, UML and sequence diagrams | everyone |

Radouane also owns the dashboard and the report; the dashboard lives in
`salesforce/` as metadata.

## Getting started

- Salesforce: see [salesforce/README.md](salesforce/README.md)
- AI service: see [ai-service/README.md](ai-service/README.md)
- Simulator and gateway: see their READMEs

Copy `.env.example` to `.env` and fill it in locally. `.env`, keys and the
Salesforce CLI auth folders are ignored by Git; secrets used by Salesforce go
in Named Credentials, never in the code.

## Workflow

- One branch per Linear issue, then a pull request to `main`
- Conventional commit messages: `feat(ai): ...`, `fix(salesforce): ...`,
  `docs: ...`, `chore: ...`
