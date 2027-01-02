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

## Permission sets (ENSA-10)

One permission set per actor, in `force-app/main/default/permissionsets/`:

| Permission set | Who | Access |
| --- | --- | --- |
| `VoltCare_Technicien` | Technician | Reads stations, chargers, readings and sessions; reads and edits the Cases they own |
| `VoltCare_Responsable_Reseau` | Network manager | Reads everything, sees and reassigns every Case, sets each station's technician |
| `VoltCare_Administrateur` | Admin | Full access, integration log included |
| `VoltCare_Integration` | Gateway user | Publishes `Borne_Telemetrie__e`, nothing else |

A deploy gives no profile access to new fields, so assign the admin set to
yourself right after the first deploy:

```bash
sf org assign permset --name VoltCare_Administrateur
sf org assign permset --name VoltCare_Technicien --on-behalf-of tech@example.com
```

Required fields and master-detail fields don't appear in the sets: Salesforce
always gives everyone access to them. The gateway user should have the
Salesforce Integration license and the "Minimum Access - API Only
Integrations" profile, so it can't log in to the UI.

## Telemetry trigger (ENSA-18, ENSA-19)

`triggers/BorneTelemetrieTrigger` hands every `Borne_Telemetrie__e` batch to
`classes/BorneTelemetrieHandler`:

| `Type__c` | What happens |
| --- | --- |
| `STATUT` | Sets the borne's status and error code; `Hors service` moves `Derniere_Panne__c` |
| `MESURE` | Adds one `Mesure_Borne__c` (a `Message_Id__c` seen before is skipped); moves the error, warning and fault dates |
| `SESSION_DEBUT`, `SESSION_FIN` | Upsert of `Session_Recharge__c` on `Session_Id__c`; a new session adds 1 to `Nb_Sessions_Total__c` |

Events apply in `Horodatage__c` order. A bad event is skipped and writes an
`Integration_Log__c` row through `IntegrationLogger` (tab "Journaux
d'intégration", list view "Erreurs des 7 derniers jours"); the rest of the
batch still goes through. The Case for a fault (ENSA-25) isn't created here:
`BorneTrigger` reacts to the status change (see Maintenance Cases below).

To try it by hand after a deploy:

```bash
sf apex run --file scripts/apex/telemetrie-exemple.apex
```

## Maintenance Cases (ENSA-25 to ENSA-28)

`triggers/BorneTrigger` and `triggers/CaseTrigger` call
`classes/MaintenanceService`:

| When | What happens |
| --- | --- |
| A borne goes `Hors service` | A Case of type `Panne` with the borne, its error code and its score |
| A borne gets a new score and `Risque_Eleve__c` becomes true (score > 70) | A Case of type `Risque élevé` |
| The borne already has an open Case, whatever its type | Nothing: one open Case per borne |
| A Case linked to a borne closes | The borne goes back to `Disponible`, its error code is cleared and `Derniere_Maintenance__c` takes the close date, unless it has another open Case |

The Case goes to the station's technician (`Station__c.Technicien__c`), or to
the **VoltCare Maintenance** queue when the station has none or the user is
inactive. After the first deploy, add the network manager to the queue in
Setup > Queues > VoltCare Maintenance, so they see those Cases. A failure
never blocks the save: it writes an `Integration_Log__c` row with integration
`Maintenance` and direction `Interne`.

The threshold is written only in the `Risque_Eleve__c` formula. To change it
(for example to 70 or more), edit that formula; the code reads it back.

## Technician notifications (ENSA-29)

When a borne's Case is created with a technician as owner, or reassigned to
another user, `NotificationTechnicien` sends that user a Salesforce
notification (desktop and mobile, opens the Case) and an email. Cases in the
maintenance queue send nothing here, and nor does taking a Case yourself. A
failure writes an `Integration_Log__c` row with integration `Maintenance`.

Known limit: in the dev org, Salesforce accepts the emails but they don't
arrive, and nothing is logged. The Salesforce notification is the one to rely
on. To fix the emails, try sending from a verified Organization-Wide Address,
and look at Setup > Email Log Files.

## Telegram alerts (BF-09, ENSA-39)

When a `Panne` Case is created, `CaseTrigger` starts the `AlerteTelegram` job.
It messages the Case owner (or the members of the queue) and the network
managers (`VoltCare_Responsable_Reseau`). Only active users with a
`Telegram_Chat_Id__c` get a message. A failure writes an `Integration_Log__c`
row with integration `Telegram`; the Case is kept.

Setup, once per org:

1. In Telegram, create a bot with @BotFather and keep its token private.
2. In Setup > Named Credentials, open the arrow next to New and pick
   **New Legacy** (the plain New form asks for an External Credential):
   - Label and Name: `VoltCare_Telegram`
   - URL: `https://api.telegram.org/bot<token>`, with no `/` at the end
   - Identity Type: Anonymous; Authentication Protocol: No Authentication
   - Generate Authorization Header: unchecked

   Telegram wants the token in the URL, so don't retrieve this Named
   Credential into the repo.

Then each person connects their own account, once, on the **Alertes Telegram**
page (App Launcher): open the bot, press Start, come back and click Vérifier.
The link carries a one-time code, which is how we know who wrote to the bot.
Telegram keeps unread messages for 24 hours, so verify the same day. The same
page sends a test message and disconnects.

The `alertesTelegram` component can also go on a home or app page, with the
option to hide it once the user is connected.

Don't set a webhook on the bot: Telegram then refuses `getUpdates`, which the
page needs.

## Hourly archive and purge (ENSA-38)

The Developer Edition has 5 MB of data storage, so old rows move to files
(20 MB of file storage, counted apart). `classes/VoltCareArchivageJob` starts
`classes/VoltCareArchivageBatch` every hour at minute 5, one station at a
time:

| What | Kept in the org | Archived, then deleted |
| --- | --- | --- |
| `Mesure_Borne__c` | The last 24 h, and always the 97 latest of each borne (the AI window) | The rest |
| `Session_Recharge__c` | Open sessions and those that ended in the last 2 days | Sessions that ended more than 2 days ago |

Each run writes one file per station, named like
`archive_ST-MARRAKECH-01_2027-01-02_13h.zip`, in the station's Files related
list (add that related list to the station page layout if it isn't
there). Inside is one JSON document with `mesures` and `sessions`. The rows
are then deleted and emptied from the Recycle Bin. If the file can't be
saved, nothing is deleted and an `Integration_Log__c` row is written
(integration `Archivage`). At most 4,000 readings and 500 sessions per
station per run; a bigger backlog clears over the next runs.

First deploy, in this order:

```bash
# 1. Check zip support. If this fails to compile, delete
#    classes/VoltCareArchiveurZip* : the job then writes plain .json files.
sf apex run --file scripts/apex/verifier-compression.apex

# 2. Deploy, then schedule the job once
sf project deploy start
sf apex run --file scripts/apex/planifier-archivage.apex

# Run it now instead of waiting for minute 5
sf apex run --file scripts/apex/archiver-maintenant.apex
```

Also delete the Developer Edition's sample records (accounts, contacts,
opportunities) to keep room under 5 MB, and check Setup > Storage Usage.

While the job is scheduled, Salesforce refuses to deploy a new version of
its classes. Either delete the job in Setup > Scheduled Jobs, deploy, and
schedule it again, or turn on "Allow deployments of components when
corresponding Apex jobs are pending or in progress" in Setup > Deployment
Settings.

## Secrets

No keys or tokens in this folder. Calls to the AI API and to Telegram go
through Named Credentials, whose secrets are entered in Setup, not in the
repo. The CLI's auth files live in `.sf/` and `.sfdx/`, which are in the root
`.gitignore`.
