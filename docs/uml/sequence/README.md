# Diagrammes de séquence — télémétrie (ENSA-3)

Dossier de conception VoltCare. Source PlantUML versionnée ici, images
rendues dans [`rendu/`](rendu/). Le contrat des messages est décrit dans
`docs/contracts/messages-mqtt.md` et `docs/contracts/platform-event.md`.

| Fichier | Contenu |
| --- | --- |
| `statut-panne.puml` | Statut `Hors service` : borne → Mosquitto → passerelle → Platform Event → Case → technicien |
| `mesures-sessions.puml` | Mesures et sessions : tampon, flush toutes les 60 s ou 200 événements |
| `_style.iuml` | Style commun |

## Budget de 10 s du changement de statut

Exigence du cahier des charges : le statut d'une borne est mis à jour dans
Salesforce en moins de 10 secondes. Le chemin critique est :

| Étape | Cible | Ce qui la garantit |
| --- | --- | --- |
| Borne → Mosquitto | < 1 s | broker local, publication QoS 1 immédiate, message `statut` retained |
| Mosquitto → passerelle | < 1 s | abonnement QoS 1 déjà connecté, traitement JSON local |
| Passerelle → Salesforce | ~1 s | le statut déclenche un **flush immédiat** du tampon (pas d'attente des 60 s) ; un seul appel `composite/sobjects` (statut + messages en attente, 200 événements au plus) ; jeton OAuth 2.0 mis en cache |
| Platform Event → trigger | quelques secondes | `PublishAfterCommit`, trigger `BorneTelemetrieTrigger` asynchrone qui met à jour `Borne__c` et crée le Case de panne |
| **Total** | **< 10 s** | marge sur chaque étape ; les mesures et sessions ne sont pas sur ce chemin |

Ce qui pourrait faire dépasser les 10 s : un cold start réseau, un jeton OAuth
expiré sans cache, ou une file Salesforce saturée. D'où le cache du jeton et
le flush immédiat du statut. Le déclenchement d'une panne en démo (ENSA-14)
permet de mesurer le délai réel ; le résultat est mesuré par le test de bout
en bout (ENSA-35).

## Régénérer les images

PlantUML 1.2026 et Graphviz :

```sh
cd docs/uml/sequence
java -jar plantuml.jar -tsvg -o rendu *.puml
java -jar plantuml.jar -tpng -o rendu *.puml
```
