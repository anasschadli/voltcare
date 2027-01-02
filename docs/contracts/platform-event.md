# Contrat Platform Event — `Borne_Telemetrie__e` (ENSA-3)

Traduction du contrat MQTT (`docs/contracts/messages-mqtt.md`) vers le
Platform Event Salesforce déjà déployé pour ENSA-15/ENSA-18.

> Statut : proposition v1 à valider par Ayoub, Anass et Radouane.

## Un seul événement, quatre types

`Borne_Telemetrie__e` est un Platform Event High Volume, publié en
`PublishAfterCommit`. Le champ `Type__c` choisit le traitement :

| Source MQTT | `Type__c` | Effet côté Salesforce (ENSA-18) |
| --- | --- | --- |
| topic `.../statut` | `STATUT` | Met à jour `Borne__c.Statut__c` et `Code_Erreur__c` ; `Hors service` met à jour `Derniere_Panne__c`. Le Case de panne est créé par `BorneTrigger` / `MaintenanceService` (ENSA-25). |
| topic `.../mesures` | `MESURE` | Insère un `Mesure_Borne__c` (dédupliqué sur `Message_Id__c`) et met à jour les dates d'erreur, d'avertissement et de panne. |
| topic `.../sessions`, `event: "start"` | `SESSION_DEBUT` | Upsert de `Session_Recharge__c` sur `Session_Id__c` ; remplit `Debut__c`. Une nouvelle session ajoute 1 à `Nb_Sessions_Total__c`. |
| topic `.../sessions`, `event: "end"` | `SESSION_FIN` | Upsert de `Session_Recharge__c` sur `Session_Id__c` ; remplit `Fin__c` et `Energie_kWh__c`. `Duree_Min__c` est calculé par formule ; sans `SESSION_DEBUT`, le handler reconstruit `Debut__c` à partir de `Duree_Session_Min__c`. |

Les événements d'un même lot sont appliqués dans l'ordre de `Horodatage__c`.
Un événement invalide est ignoré et journalisé dans `Integration_Log__c` ; les
autres passent quand même (`allOrNone: false` côté Apex).

## Correspondance des champs

Champs communs :

| Champ Platform Event | Type | Champ MQTT | Règle |
| --- | --- | --- | --- |
| `Type__c` | Text(20) | topic / `event` | `STATUT`, `MESURE`, `SESSION_DEBUT` ou `SESSION_FIN` |
| `Message_Id__c` | Text(36) | `message_id` | Requis pour `MESURE` (clé de dédoublonnage) ; conseillé pour les autres |
| `Borne_Code__c` | Text(20) | `borne_id` | Requis sur tous les types |
| `Station_Code__c` | Text(30) | `station_id` | Toujours envoyé ; contrôlé contre la station de la borne |
| `Horodatage__c` | DateTime | `timestamp` | Requis sur tous les types ; convertir l'ISO 8601 UTC en DateTime Salesforce |
| `Statut__c` | Text(20) | `status` | Requis pour `STATUT` et `MESURE` |
| `Statut_Precedent__c` | Text(20) | `previous_status` | `STATUT` seulement ; information non stockée sur `Borne__c` |
| `Code_Erreur__c` | Text(3) | `error_code` | Vide si `null` ; seules les valeurs `E01` à `E05` sont acceptées |

Champs de mesure (`MESURE` seulement, requis pour le handler) :

| Champ Platform Event | Type | Champ MQTT |
| --- | --- | --- |
| `Tension_V__c` | Number(6,2) | `voltage_v` |
| `Courant_A__c` | Number(5,2) | `current_a` |
| `Puissance_kW__c` | Number(6,3) | `power_kw` |
| `Temperature_C__c` | Number(5,2) | `temperature_c` |
| `SoC_Pct__c` | Number(4,1) | `soc_pct` |
| `Compteur_Energie_kWh__c` | Number(12,3) | `energy_register_kwh` |
| `Duree_Session_Min__c` | Number(6,2) | `session_duration_min` (aussi sur `SESSION_FIN`) |
| `Serie_Erreurs__c` | Number(5,0) | `error_streak` (`0` si absent, pour une vraie borne OCPP) |

Champs de session (`SESSION_DEBUT` / `SESSION_FIN`) :

| Champ Platform Event | Type | Champ MQTT | Règle |
| --- | --- | --- | --- |
| `Session_Id__c` | Text(40) | `session_id` | Requis sur `SESSION_DEBUT` et `SESSION_FIN` |
| `Energie_Session_kWh__c` | Number(8,3) | `energie_session_kwh` | Requis sur `SESSION_FIN` |
| `Duree_Session_Min__c` | Number(6,2) | `session_duration_min` | Requis par le contrat sur `SESSION_FIN` ; sert à reconstruire le début si `SESSION_DEBUT` manque |
| `Id_Tag__c` | Text(40) | `id_tag` | Vide si `null` ; réservé au portail (BF-08) |

Champs envoyés par type :

| `Type__c` | Champs remplis |
| --- | --- |
| `STATUT` | `Type__c`, `Message_Id__c`, `Borne_Code__c`, `Station_Code__c`, `Horodatage__c`, `Statut__c`, `Statut_Precedent__c`, `Code_Erreur__c` |
| `MESURE` | `Type__c`, `Message_Id__c`, `Borne_Code__c`, `Station_Code__c`, `Horodatage__c`, `Statut__c`, `Code_Erreur__c`, les huit champs de mesure |
| `SESSION_DEBUT` | `Type__c`, `Message_Id__c`, `Borne_Code__c`, `Station_Code__c`, `Horodatage__c`, `Session_Id__c`, `Id_Tag__c` |
| `SESSION_FIN` | `Type__c`, `Message_Id__c`, `Borne_Code__c`, `Station_Code__c`, `Horodatage__c`, `Session_Id__c`, `Duree_Session_Min__c`, `Energie_Session_kWh__c`, `Id_Tag__c` |

Les longueurs ci-dessus sont celles des champs Salesforce : dépasser
`Borne_Code__c` (20), `Station_Code__c` (30), `Message_Id__c` (36),
`Session_Id__c` (40) ou `Id_Tag__c` (40) fait rejeter l'événement. Un champ
marqué requis manquant écrit une ligne `CHAMP_MANQUANT` dans
`Integration_Log__c`.

## Publication par la passerelle

- **Authentification** : OAuth 2.0 Client Credentials via une Connected App,
  avec un utilisateur d'intégration dédié (Permission Set
  `VoltCare_Integration`, profil « Minimum Access - API Only Integrations »).
  Aucun secret dans le dépôt ; les identifiants viennent des variables
  d'environnement.
- **Endpoint** :
  `POST /services/data/v62.0/composite/sobjects`, en-tête
  `Content-Type: application/json`, avec le jeton `Authorization: Bearer ...`.
- **Corps** : `allOrNone: false` et au plus **200 événements** par appel.

```json
{
  "allOrNone": false,
  "records": [
    {
      "attributes": { "type": "Borne_Telemetrie__e" },
      "Type__c": "STATUT",
      "Message_Id__c": "3f0f9f5e-6d0a-4e3e-9f1a-1b2c3d4e5f60",
      "Borne_Code__c": "BORNE-001",
      "Station_Code__c": "ST-MARRAKECH-01",
      "Horodatage__c": "2026-10-13T10:00:00Z",
      "Statut__c": "Hors service",
      "Statut_Precedent__c": "En charge",
      "Code_Erreur__c": "E01"
    }
  ]
}
```

### Règles de lot

- Un message **`statut` part tout de suite** : le statut et tous les messages
  en attente (mesures, sessions) sont envoyés dans le même appel, triés par
  `Horodatage__c`. C'est ce qui tient le budget de 10 s du changement de
  statut.
- Les **mesures et les sessions** sont accumulées et envoyées toutes les
  **60 s** ou dès que le lot atteint **200 événements**.
- Le jeton OAuth est mis en cache jusqu'à son expiration ; une réponse `401`
  le rafraîchit et rejoue le lot.
- En cas d'échec réseau ou de `5xx`, le lot est conservé et réessayé avec un
  backoff exponentiel (1, 2, 4, 8 s, plafonné à 60 s). Grâce à
  `allOrNone: false`, les événements acceptés d'un appel partiel ne sont pas
  renvoyés inutilement ; en cas de doute, rejouer une `MESURE` est sans effet
  grâce au dédoublonnage sur `Message_Id__c`.
- Un rejet définitif (`4xx`) est journalisé côté passerelle (code HTTP et
  corps de la réponse) sans bloquer les messages suivants.
