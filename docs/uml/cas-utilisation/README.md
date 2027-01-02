# Diagrammes de cas d'utilisation (ENSA-5)

Dossier de conception VoltCare, semaine 2. Source PlantUML versionnée ici,
images rendues dans [`rendu/`](rendu/).

| Fichier | Contenu |
| --- | --- |
| `00-vue-globale.puml` | Tous les acteurs et les cas principaux |
| `01-client-conducteur.puml` | Portail client (BF-08, BF-10) |
| `02-technicien.puml` | Tickets et intervention (BF-05, BF-06, BF-09, BF-11) |
| `03-responsable-reseau.puml` | Pilotage et affectation (BF-04, BF-05, BF-07, BF-09) |
| `04-administrateur.puml` | Profils, règles et intégrations (BF-01, BF-05, §5, §6) |
| `05-acteurs-systeme.puml` | Bornes simulées, service IA, planificateur (BF-02 à BF-05) |
| `_style.iuml` | Style commun |

Couleurs : blanc = indispensable (M), jaune = souhaité (S), violet = bonus (C),
gris = optionnel hors cahier des charges, vert = acteur système ou temporel.

## Acteurs

Les six acteurs de la section 3 du cahier des charges, plus le
**Planificateur Salesforce** (acteur temporel) pour les traitements périodiques :
envoi des mesures au service IA (BF-04, « envoi périodique ») et purge horaire
(ENSA-38). **Bot Telegram** et **Stripe** sont des acteurs secondaires.

La passerelle MQTT n'est pas un acteur : elle fait partie de la chaîne
d'intégration et relaie les messages des bornes simulées.

## Cas d'utilisation

| ID | Cas d'utilisation | Acteur principal | Exigence | Ticket Linear |
| --- | --- | --- | --- | --- |
| UC-01 | Trouver une borne disponible sur la carte | Client conducteur | BF-08 (S) | ENSA-41 |
| UC-02 | Consulter l'historique de ses recharges | Client conducteur | BF-08 (S) | ENSA-42 |
| UC-03 | Signaler un problème sur une borne | Client conducteur | BF-08 (S) | ENSA-43 |
| UC-04 | Payer une session en mode test | Client conducteur | BF-10 (C) | aucun |
| UC-05 | S'authentifier sur le portail | Client conducteur | BF-08 (S) | ENSA-40 |
| UC-06 | Consulter ses tickets | Technicien | BF-06 | ENSA-10, ENSA-11 |
| UC-07 | Mettre à jour l'intervention | Technicien | BF-06 | ENSA-28 |
| UC-08 | Clôturer l'intervention | Technicien | BF-06 | ENSA-28 |
| UC-09 | Remettre la borne en Disponible | (inclus dans UC-08) | BF-06 | ENSA-28 |
| UC-10 | Être alerté d'une panne | Technicien, responsable | BF-09 (S), critère d'acceptation | ENSA-29, ENSA-39 |
| UC-11 | Consulter le résumé IA de l'historique d'une borne | Technicien | BF-11 (C) | aucun |
| UC-12 | Consulter le tableau de bord | Responsable réseau | BF-07 | ENSA-30 |
| UC-13 | Suivre les bornes à risque | Responsable réseau | BF-04, BF-07 | ENSA-24, ENSA-30 |
| UC-14 | Suivre les pannes et les tickets | Responsable réseau | BF-05, BF-07 | ENSA-30 |
| UC-15 | Affecter un technicien à une station | Responsable réseau | BF-05 | ENSA-26 |
| UC-16 | Réaffecter un ticket | Responsable réseau | BF-05 | ENSA-26, ENSA-29 |
| UC-17 | Consulter les archives d'une station | Responsable réseau | optionnel | ENSA-38 (hors périmètre) |
| UC-18 | Gérer les utilisateurs, profils et Permission Sets | Administrateur | §6 Sécurité | ENSA-10 |
| UC-19 | Gérer les stations et les bornes | Administrateur | BF-01 | ENSA-9, ENSA-11 |
| UC-20 | Paramétrer les règles de maintenance | Administrateur | BF-05 | ENSA-25 |
| UC-21 | Configurer les intégrations | Administrateur | §5, §6 | ENSA-16, ENSA-24 |
| UC-22 | Consulter le journal d'intégration | Administrateur | §6 Fiabilité | ENSA-19 |
| UC-23 | Mettre à jour le statut d'une borne | Bornes simulées | BF-03 | ENSA-15, ENSA-18 |
| UC-24 | Enregistrer une session de recharge | Bornes simulées | BF-02, BF-03 | ENSA-18 |
| UC-25 | Enregistrer les mesures par lots | Bornes simulées | BF-03 | ENSA-17, ENSA-18 |
| UC-26 | Créer un ticket de maintenance | (étend UC-23, UC-29 ; inclus dans UC-03) | BF-05 | ENSA-25 |
| UC-27 | Vérifier qu'aucun ticket n'est déjà ouvert | (inclus dans UC-26) | BF-05 | ENSA-27 |
| UC-28 | Affecter le ticket au technicien de la station | (inclus dans UC-26) | BF-05 | ENSA-26 |
| UC-29 | Calculer le score de risque de chaque borne | Planificateur, service IA | BF-04 | ENSA-22, ENSA-24 |
| UC-30 | Purger et archiver les anciennes données | Planificateur | §6 Limites | ENSA-38 |

## Décisions

Points que le cahier des charges laissait ouverts :

- **Accès à la carte (UC-01)** : la carte est publique, sans connexion.
  L'historique (UC-02) et le signalement (UC-03) demandent une connexion.
- **Création des stations et bornes (UC-19)** : c'est l'administrateur qui s'en
  charge.
- **Réaffectation (UC-16)** : elle porte sur le ticket. Le technicien de la
  station (UC-15) est le réglage qui sert à l'affectation automatique (UC-28).
- **Alerte (UC-10)** : la notification Salesforce et l'e-mail (ENSA-29)
  répondent au critère d'acceptation. Telegram (ENSA-39) s'y ajoute.
- **Seuil du score** : un ticket est créé quand le score est strictement
  supérieur à 70, comme dans le cahier des charges. Un score de 70 n'en crée pas.
- **Archives (UC-17)** : vue optionnelle, hors cahier des charges, à faire après
  les pages Lightning (ENSA-11).
- **Portail client (BF-08)** : ENSA-40 à ENSA-43, optionnels, à faire si le temps
  le permet. BF-10 et BF-11 (bonus) n'ont pas de ticket.

## Régénérer les images

PlantUML 1.2026 et Graphviz :

```sh
cd docs/uml/cas-utilisation
java -jar plantuml.jar -tsvg -o rendu 0*.puml
java -jar plantuml.jar -tpng -o rendu 0*.puml
```
