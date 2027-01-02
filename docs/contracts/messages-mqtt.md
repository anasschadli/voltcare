# Contrat MQTT — télémétrie des bornes (ENSA-3)

Version 1 du contrat entre le simulateur de bornes (ENSA-13), le broker
Mosquitto (ENSA-12) et la passerelle MQTT → Salesforce (ENSA-16).

Ce document fige les topics, les payloads JSON et les règles communes. La
traduction vers le Platform Event `Borne_Telemetrie__e` est décrite dans le
contrat Platform Event (`docs/contracts/platform-event.md`).

> Statut : proposition v1 à valider par Ayoub, Anass et Radouane.

## Topics

Préfixe : `voltcare/v1` (voir `MQTT_TOPIC_PREFIX` dans `.env.example`).

| Topic | Retained | QoS | Quand | Équivalent OCPP |
| --- | --- | --- | --- | --- |
| `voltcare/v1/stations/{station_id}/bornes/{borne_id}/statut` | oui | 1 | À chaque changement de statut, et au démarrage de la borne | `StatusNotification` |
| `voltcare/v1/stations/{station_id}/bornes/{borne_id}/mesures` | non | 1 | Toutes les 15 min (accéléré en démo) | `MeterValues` |
| `voltcare/v1/stations/{station_id}/bornes/{borne_id}/sessions` | non | 1 | Au début et à la fin d'une session | `StartTransaction` / `StopTransaction` |

La passerelle s'abonne à `voltcare/v1/stations/+/bornes/+/#` en QoS 1.

Identifiants :

- `station_id` : `Code_Station__c`, majuscules, 30 caractères au plus
  (ex. `ST-MARRAKECH-01`).
- `borne_id` : `Code_Borne__c`, majuscules, 20 caractères au plus
  (ex. `BORNE-001`).
- Ni `station_id` ni `borne_id` ne contient `/`, `+` ou `#`.

Le message `statut` est retained : un nouvel abonné reçoit immédiatement le
dernier statut connu de chaque borne. Les mesures et les sessions ne sont pas
retained.

## Règles communes

- Un message MQTT = un objet JSON UTF-8, sans commentaire.
- Les horodatages sont en **ISO 8601 UTC** avec le suffixe `Z`
  (`2026-10-13T10:00:00Z`).
- `schema` identifie le type et la version du payload :
  `voltcare.statut/1`, `voltcare.mesure/1`, `voltcare.session/1`. La version
  ne change que si le contrat casse ; ajouter un champ optionnel ne change pas
  la version.
- `message_id` est un UUID v4 généré par la borne (36 caractères). Deux
  messages ne partagent jamais le même `message_id`, y compris après un
  redémarrage. La QoS 1 pouvant livrer deux fois, Salesforce déduplique les
  mesures sur `Message_Id__c`.
- Les noms de champs reprennent les colonnes du simulateur
  (`ai-service/src/voltcare_ai/simulator.py`).
- Un champ optionnel absent est équivalent à `null`. La passerelle ignore les
  champs qu'elle ne connaît pas.
- Statuts autorisés : `Disponible`, `En charge`, `Hors service`.
- Codes d'erreur : `E01` surchauffe, `E02` défaut de terre, `E03` verrouillage
  du connecteur, `E04` perte de communication, `E05` surtension, ou `null`.
  Une borne `Hors service` porte toujours un code d'erreur ; une borne en
  marche peut porter un code d'avertissement ou `null`.

## Message `statut`

Topic : `.../statut`. Publié immédiatement à chaque changement de statut ou
de code d'erreur, et une fois au démarrage avec le statut courant.

| Champ | Type | Requis | Description |
| --- | --- | --- | --- |
| `schema` | string | oui | `voltcare.statut/1` |
| `message_id` | string (UUID) | oui | Identifiant unique du message |
| `station_id` | string | oui | Code de la station |
| `borne_id` | string | oui | Code de la borne |
| `timestamp` | string (ISO 8601 UTC) | oui | Heure de l'événement sur la borne |
| `status` | string | oui | `Disponible`, `En charge` ou `Hors service` |
| `previous_status` | string ou `null` | non | Statut avant le changement ; `null` au démarrage |
| `error_code` | string ou `null` | non | `E01` à `E05`, ou `null` sans erreur |

Exemple : [`examples/statut.json`](examples/statut.json).

## Message `mesures`

Topic : `.../mesures`. Un message par borne et par pas de 15 min.

| Champ | Type | Requis | Description / plage |
| --- | --- | --- | --- |
| `schema` | string | oui | `voltcare.mesure/1` |
| `message_id` | string (UUID) | oui | Clé de dédoublonnage de la mesure |
| `station_id` | string | oui | Code de la station |
| `borne_id` | string | oui | Code de la borne |
| `timestamp` | string (ISO 8601 UTC) | oui | Heure de la mesure |
| `status` | string | oui | `Disponible`, `En charge` ou `Hors service` |
| `session_duration_min` | number | oui | 0 à 1440 ; 0 hors session |
| `energy_register_kwh` | number | oui | Compteur d'énergie cumulé (kWh) |
| `power_kw` | number | oui | 0 à 50 |
| `voltage_v` | number | oui | 0 à 800 (tension composée) |
| `current_a` | number | oui | 0 à 80 |
| `temperature_c` | number | oui | -20 à 100 |
| `soc_pct` | number | oui | 0 à 100 |
| `error_code` | string ou `null` | non | `E01` à `E05`, ou `null` |
| `error_streak` | integer | oui | 0 à 1000 ; nombre de pas consécutifs avec erreur |

`error_streak` est propre au simulateur : une vraie borne OCPP ne l'envoie
pas, la passerelle met `0` par défaut.

Exemple : [`examples/mesure.json`](examples/mesure.json).

## Message `sessions`

Topic : `.../sessions`. Deux messages par session : `event: "start"` puis
`event: "end"`.

Champs communs :

| Champ | Type | Requis | Description |
| --- | --- | --- | --- |
| `schema` | string | oui | `voltcare.session/1` |
| `message_id` | string (UUID) | oui | Identifiant unique du message |
| `station_id` | string | oui | Code de la station |
| `borne_id` | string | oui | Code de la borne |
| `timestamp` | string (ISO 8601 UTC) | oui | Début ou fin de la session |
| `event` | string | oui | `start` ou `end` |
| `session_id` | string | oui | `<borne_id>-<début UTC compact>`, 40 caractères au plus |
| `id_tag` | string ou `null` | non | Réservé au portail (BF-08) ; `null` pour l'instant |

Format de `session_id` : `BORNE-001-20261013T090000Z` (début de la session en
UTC, sans tirets ni deux-points).

Champs supplémentaires pour `event: "end"` :

| Champ | Type | Requis | Description |
| --- | --- | --- | --- |
| `session_duration_min` | number | oui | Durée de la session en minutes |
| `energie_session_kwh` | number | oui | Énergie délivrée pendant la session |

Exemples : [`examples/session-debut.json`](examples/session-debut.json) et
[`examples/session-fin.json`](examples/session-fin.json).

## Décisions v1

- Un seul Platform Event `Borne_Telemetrie__e`, distingué par `Type__c`
  (`STATUT`, `MESURE`, `SESSION_DEBUT`, `SESSION_FIN`), comme déjà déployé
  pour ENSA-15/ENSA-18.
- Pas de **Last Will** en v1 : un Last Will MQTT ne peut pas porter l'heure de
  la déconnexion, or `timestamp` est l'heure de l'événement. La détection de
  déconnexion sera traitée séparément si le besoin est confirmé.
- Le facteur d'accélération de la démo ne change pas les horodatages : ils
  restent espacés de 15 min, seul le rythme de publication est raccourci.
- `error_streak` fait partie du contrat `mesures` (simulateur) et vaut `0`
  par défaut côté passerelle.
- `id_tag` est présent dans le contrat mais vaut `null` tant que le portail
  client (BF-08) n'existe pas.
- Le simulateur envoie `id_tag: null`, `session_id` au format ci-dessus, et
  publie `start` avant `end`.

## À valider en équipe

- Valider les topics, les payloads et les décisions ci-dessus avec Ayoub
  (Salesforce) et Radouane (passerelle).
- Le Last Will reste un point ouvert hors v1.
