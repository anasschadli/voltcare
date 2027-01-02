# Contrat de l'API IA — score de risque (ENSA-4)

Version 1 du contrat entre le modèle (ENSA-21), l'API FastAPI (ENSA-22) et
l'appel Salesforce (ENSA-24).

> Statut : proposition v1 à valider par Ayoub, Anass et Radouane.

## Principes

- **Inférence sans état** : l'API ne stocke rien. Salesforce envoie à chaque
  appel les 24 dernières heures de chaque borne, soit **97 mesures** au pas de
  15 min, de la plus ancienne à la plus récente. La variable la plus longue
  (`voltage_lag96` / `temp_lag96`) demande 96 mesures avant la mesure
  courante, d'où les 97 points.
- **`POST /v1/scores`** note **20 bornes au plus** par appel. Au-delà, le
  Queueable Salesforce enchaîne un appel par lot de 20.
- **Réponse** : un score de **0 à 100** par borne, arrondi de la probabilité
  × 100 (`round(100 * p)`). L'API ne crée pas de Case : Salesforce ouvre un
  Case quand le score est **strictement supérieur à 70** (champ
  `Risque_Eleve__c = Score_Risque__c > 70`, BF-05).
- **Sécurité** : clé API dans l'en-tête `X-API-Key`, comparée en temps
  constant ; côté FastAPI elle est lue dans `VOLTCARE_API_KEY`. Salesforce
  l'injecte via la Named Credential **`VoltCare_API_IA`** ; aucune clé dans
  Apex ni dans le dépôt. HTTPS uniquement.
- **URL de base** : Render en HTTPS (`https://<service>.onrender.com`), avec
  ngrok en local comme solution de secours ; seule l'URL de la Named
  Credential change.
- **Versionnement** : `/v1` ne change que si le contrat casse. Un nouveau
  modèle sur les mêmes variables change seulement `model_version` (chaîne de
  version, ex. `1.0.0`).

## Points d'accès

### `GET /v1/health`

Public, sans authentification. Sert aussi à réveiller Render avant l'appel
de score.

Réponse `200` :

```json
{
  "status": "ok",
  "model_version": "1.0.0",
  "window_size": 97
}
```

Si le modèle n'est pas chargé, réponse `503` avec le format d'erreur de lot
(`MODELE_INDISPONIBLE`).

### `POST /v1/scores`

Authentifié par `X-API-Key`. Corps `application/json`, 1 à 20 bornes.
Réponse `200` avec un résultat par borne (voir plus bas), même si certaines
bornes ont des erreurs.

## Requête

Champs de premier niveau :

| Champ | Type | Requis | Description |
| --- | --- | --- | --- |
| `request_id` | string (1 à 36) | oui | Identifiant de l'appel, UUID recommandé ; sert à la corrélation et aux journaux (`Integration_Log__c.Reference__c` fait 36 caractères) |
| `bornes` | array | oui | 1 à 20 objets borne ; au-delà de 20 → `413 LOT_TROP_GRAND` |

Objet borne :

| Champ | Type | Requis | Contrainte / origine Salesforce |
| --- | --- | --- | --- |
| `borne_id` | string (1 à 20) | oui | `Code_Borne__c` (code métier, pas l'Id Salesforce) |
| `station_id` | string (1 à 30) | oui | `Station__r.Code_Station__c` |
| `rated_power_kw` | number | oui | 0 à 50 ; `Puissance_Nominale_kW__c` |
| `install_age_days` | number | oui | 0 à 7300 ; âge en jours calculé depuis `Date_Installation__c` à la date de l'appel |
| `derniere_maintenance_at` | string ISO 8601 UTC | oui | `Derniere_Maintenance__c` |
| `usage_cycles_total` | integer | oui | 0 à 100 000 ; `Nb_Sessions_Total__c` |
| `derniere_panne_at` | string ISO 8601 UTC ou `null` | non | `Derniere_Panne__c` ; `null` ou absent si aucune panne |
| `derniere_erreur_at` | string ISO 8601 UTC ou `null` | non | `Derniere_Erreur__c` ; `null` ou absent si aucune erreur |
| `dernier_avertissement_at` | string ISO 8601 UTC ou `null` | non | `Dernier_Avertissement__c` ; `null` ou absent si aucun avertissement |
| `mesures` | tableau de 97 objets | oui | 24 h au pas de 15 min, de la plus ancienne à la plus récente |

Objet mesure :

| Champ | Type | Requis | Contrainte / origine Salesforce |
| --- | --- | --- | --- |
| `timestamp` | string ISO 8601 UTC | oui | `Horodatage__c` ; strictement croissant, pas de 15 min exact |
| `status` | string | oui | `Disponible`, `En charge` ou `Hors service` ; `Statut__c` |
| `voltage_v` | number | oui | 0 à 800 ; `Tension_V__c` |
| `current_a` | number | oui | 0 à 80 ; `Courant_A__c` |
| `power_kw` | number | oui | 0 à 50 ; `Puissance_kW__c` |
| `temperature_c` | number | oui | -20 à 100 ; `Temperature_C__c` |
| `soc_pct` | number | oui | 0 à 100 ; `SoC_Pct__c` |
| `energy_register_kwh` | number | oui | Compteur cumulé ≥ 0 ; `Compteur_Energie_kWh__c` |
| `session_duration_min` | number | oui | 0 à 1440 ; `Duree_Session_Min__c` |
| `error_code` | string ou `null` | non | `E01` à `E05`, ou `null` ; `Code_Erreur__c` |
| `error_streak` | integer | oui | 0 à 1000 ; `Serie_Erreurs__c` |

Une borne `Hors service` doit porter un `error_code` (`E01` à `E05`), comme
dans la chaîne de traitement d'entraînement.

Les dates `derniere_maintenance_at`, `derniere_panne_at`, `derniere_erreur_at`
et `dernier_avertissement_at` servent à reconstruire les variables temporelles
de la fenêtre (`days_since_maintenance`, `hours_since_last_fault`,
`hours_since_last_error`, `hours_since_last_warning`) : pour chaque mesure,
l'écart avec la date correspondante est converti en jours ou en heures
(plancher 0). Une date optionnelle absente ou `null` donne la valeur « jamais »
de la chaîne de traitement (999 h). L'API charge le modèle une seule fois au
démarrage et n'apprend rien pendant l'appel.

Exemple complet (97 mesures) :
[`examples/scores-requete.json`](examples/scores-requete.json).

## Réponse `200`

Champs de premier niveau :

| Champ | Type | Description |
| --- | --- | --- |
| `request_id` | string | Reprend le `request_id` de la requête |
| `resultats` | array | Un résultat par `borne_id` unique, dans l'ordre de première apparition dans la requête |

Objet résultat :

| Champ | Type | Description |
| --- | --- | --- |
| `borne_id` | string | Code de la borne |
| `station_id` | string | Code de la station, recopié de la requête |
| `score` | integer ou `null` | 0 à 100 ; `round(100 * p)` ; `null` si la borne a une erreur |
| `mesure_reference_at` | string ISO 8601 UTC ou `null` | Horodatage de la dernière mesure de la fenêtre (indice 96) si `score` est présent, sinon `null` |
| `model_version` | string | Version du modèle chargé |
| `erreurs` | tableau de chaînes | Vide si la borne est notée ; sinon codes d'erreur par borne |

Codes d'erreur par borne (réponse `200`, les autres bornes du lot sont
notées normalement) :

| Code | Quand |
| --- | --- |
| `FENETRE_INCOMPLETE` | `mesures` ne contient pas exactement 97 éléments, ou les horodatages ne sont pas strictement croissants au pas de 15 min |
| `MESURE_INVALIDE` | Au moins une mesure ou une métadonnée de la borne est invalide (statut, code d'erreur, plage numérique, règle `Hors service` ⇒ code d'erreur) |
| `BORNE_EN_DOUBLE` | Le même `borne_id` apparaît plusieurs fois dans la requête ; une seule entrée de résultat est renvoyée pour ce `borne_id`, sans score |

Exemple de réponse :
[`examples/scores-reponse.json`](examples/scores-reponse.json).

## Erreurs de lot

Quand la requête entière est rejetée, toutes les réponses ont le même format
(enveloppe JSON, sans trace technique) :

```json
{
  "erreur": {
    "code": "REQUETE_INVALIDE",
    "message": "Le corps de la requête est invalide."
  }
}
```

| Statut HTTP | `erreur.code` | Quand |
| --- | --- | --- |
| 400 | `REQUETE_INVALIDE` | JSON malformé, `request_id` ou `bornes` manquant/invalide, `bornes` vide, type de champ incorrect ; remplace le `422` par défaut de FastAPI |
| 401 | `CLE_API_INVALIDE` | En-tête `X-API-Key` absent ou mauvaise clé |
| 413 | `LOT_TROP_GRAND` | Plus de 20 bornes dans `bornes` |
| 503 | `MODELE_INDISPONIBLE` | Modèle non chargé ou service momentanément indisponible |
| 500 | `ERREUR_INTERNE` | Erreur inattendue ; message générique, aucun secret ni trace dans la réponse |

Le code `200` reste utilisé pour les erreurs par borne : un lot de 20 bornes
dont 3 sont invalides renvoie `200` avec 17 scores et 3 entrées en erreur.

## Appel depuis Salesforce

- Le planificateur appelle l'API **toutes les 15 min** (et plus souvent en
  démo accélérée), par lot de 20 bornes maximum, avec un seul appel
  `POST /v1/scores` par lot.
- Avant l'appel, `GET /v1/health` sans clé réveille Render ; délai maximal
  des appels (timeout) : **120 s** (limite Apex). En cas d'indisponibilité de
  Render, basculer l'URL de la Named Credential `VoltCare_API_IA` vers ngrok.
- Un `200` met à jour `Borne__c.Score_Risque__c`, `Date_Score__c` et
  `Version_Modele__c` pour chaque borne notée, et fait réagir `BorneTrigger` /
  `MaintenanceService` pour un Case `Risque élevé` si `Risque_Eleve__c`
  devient vrai.
- Un résultat en erreur pour une borne ne modifie ni `Score_Risque__c` ni
  `Date_Score__c` ; il est journalisé dans `Integration_Log__c`
  (`Integration__c = API IA`, `Sens__c = Sortant`, `Reference__c = request_id`)
  avec le code d'erreur, et les autres bornes du lot sont traitées.
- Un échec de lot (`400`, `401`, `413`, `503`, `500`), un dépassement de délai
  (timeout) ou une erreur réseau est journalisé de la même façon ;
  `IntegrationLogger.flush()` est appelé après les appels sortants (callouts),
  avant les mises à jour DML.

## Décisions v1

- Les trois dates `derniere_*_at` sont stockées sur `Borne__c` et mises à
  jour par le trigger du Platform Event (ENSA-18) et la clôture de Case
  (ENSA-28) ; elles sont optionnelles dans la requête.
- Pour avoir 24 h de mesures avant le premier score, le simulateur publie
  24 h d'historique au démarrage (ENSA-13) avec des horodatages passés.
- Fréquence d'appel : toutes les 15 min, plus souvent en démo accélérée.
- Délai maximal (timeout) : `GET /v1/health` puis `POST /v1/scores`, 120 s ;
  ngrok en secours.
- Seuil du Case : **strictement supérieur à 70**, comme le cahier des charges
  et la formule `Risque_Eleve__c` existante ; un score de 70 ne crée pas de
  Case.
- Un `borne_id` en double n'est pas noté (`BORNE_EN_DOUBLE`) ; une fenêtre
  qui n'a pas exactement 97 mesures au pas de 15 min est
  `FENETRE_INCOMPLETE`.
- Les champs inconnus de la requête sont ignorés ; les champs additionnels
  de la réponse sont tolérés par le client.

## À valider en équipe

- Valider la requête, la réponse et les codes d'erreur avec Ayoub
  (Salesforce) et Radouane (passerelle / démo).
- Valider le comportement `200` partiel et les codes par borne.
