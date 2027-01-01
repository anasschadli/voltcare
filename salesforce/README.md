# VoltCare Salesforce

Owner: Ayoub Taouarda

The Salesforce side of VoltCare (BF-01, BF-03 to BF-07 in the CDC): the data
model, the Platform Event that receives charger telemetry, the Apex callout to
the AI API, the maintenance Flow and the dashboard. It is a standard
Salesforce DX project, deployed to a Developer Edition org with the
Salesforce CLI (`sf`).

## If you come from JavaScript

| Salesforce DX | JS equivalent |
| --- | --- |
| `sfdx-project.json` | `package.json`: where the source lives, which API version to use |
| `force-app/main/default/` | `src/`: every object, field, Apex class and Flow is a file |
| `sf project deploy start` | deploy: sends the files to the org |
| `sf project retrieve start` | pull: brings back what you built by clicking in Setup |
| Developer Edition org | the server you deploy to (free, permanent) |
| `.forceignore` | files the CLI must not deploy or retrieve |

Everything in the org that matters should live here as metadata, so it goes
through Git and pull requests like normal code.

## Layout

```
salesforce/
├── sfdx-project.json          project config, sourceApiVersion
├── .forceignore               files the CLI skips
├── config/
│   └── project-scratch-def.json   only used if we try scratch orgs
└── force-app/main/default/
    ├── objects/               custom objects and fields (Station__c, Borne__c, ...)
    │                          and the Platform Event (Borne_Telemetrie__e)
    ├── classes/               Apex classes and their test classes
    ├── triggers/              Apex triggers (Platform Event trigger)
    ├── flows/                 maintenance Flow (Case on fault or risk > 70)
    ├── permissionsets/        one permission set per actor
    ├── layouts/               page layouts
    ├── flexipages/            Lightning record and app pages
    ├── tabs/                  custom object tabs
    ├── applications/          the VoltCare Lightning app
    ├── staticresources/       static files (e.g. Leaflet for the portal)
    └── lwc/                   Lightning Web Components, if any
```

The empty folders hold a `.gitkeep` so Git keeps them; delete it once the
folder has real files.

## Setup

1. Install the CLI: `npm install --global @salesforce/cli`, then check it
   with `sf --version`.
2. In VS Code, install the "Salesforce Extension Pack" extension.
3. Connect your Developer Edition org once. It opens the browser to sign in,
   and the CLI keeps the token outside the repo:

   ```bash
   cd salesforce
   sf org login web --alias voltcare --set-default
   sf org display
   ```

## Day-to-day

```bash
# Deploy everything in force-app to the org
sf project deploy start

# Deploy one folder or one file
sf project deploy start --source-dir force-app/main/default/objects/Borne__c

# Pull back what you built in Setup (objects, fields, Flows...)
sf project retrieve start --metadata CustomObject:Borne__c
sf project retrieve start --metadata Flow

# Run Apex tests with coverage (target: 75% or more)
sf apex run test --code-coverage --result-format human --wait 10

# Open the org in the browser
sf org open
```

A common loop: create an object or field in Setup, retrieve it, check the
diff, commit, open a PR.

## Secrets

No keys or tokens in this folder. Calls to the AI API and to Telegram go
through Named Credentials, whose secrets are entered in Setup, not in the
repo. The CLI's auth files live in `.sf/` and `.sfdx/`, which are in the root
`.gitignore`.
