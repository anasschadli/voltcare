# Cahier des charges PFS — VoltCare

**Plateforme Salesforce de gestion intelligente d'un réseau de bornes de recharge électrique**  
Oct 12, 2026 · @Hamza Daiz

---

## 1. Présentation du projet

VoltCare centralise dans Salesforce la gestion d'un réseau de bornes de recharge électrique : bornes, sessions, clients, pannes et maintenance, avec une IA qui anticipe les pannes.

| Élément | Détail |
| :--- | :--- |
| **Intitulé** | Conception d'une plateforme Salesforce de gestion d'un réseau de bornes de recharge électrique, intégrant l'IoT et l'IA |
| **Type** | Projet de Fin de Semestre (PFS) |
| **Durée** | 10 semaines |
| **Domaine** | Mobilité électrique, CRM, IoT, intégration d'API, IA |

**Contexte.** Le parc de véhicules électriques progresse au Maroc et les réseaux de bornes se développent. Les opérateurs suivent souvent l'état des bornes, les clients et les pannes sur des outils séparés, et ne détectent une panne qu'après la plainte d'un client.

Les bornes étant inaccessibles dans un cadre académique, elles sont simulées par logiciel avec le protocole standard du secteur (OCPP).

---

## 2. Problématique, objectifs et périmètre

**Problématique.** Comment superviser en temps réel un réseau de bornes de recharge et passer d'une maintenance subie à une maintenance anticipée ?

**Objectifs :**
1. Remonter automatiquement l'état et les sessions des bornes dans Salesforce.
2. Prédire le risque de panne de chaque borne grâce à un modèle d'IA.
3. Créer et affecter automatiquement un ticket de maintenance en cas de panne ou de risque élevé.
4. Offrir au client un portail pour trouver une borne disponible sur une carte et consulter ses recharges.
5. Fournir un tableau de bord de pilotage au responsable du réseau.

### Périmètre retenu (adapté à un PFS)

| Niveau | Contenu |
| :--- | :--- |
| **Indispensable** | Simulation des bornes, intégration temps réel, modèle de données, prédiction IA, tickets de maintenance, tableau de bord |
| **Souhaité** | Portail client avec carte des bornes, notifications Telegram |
| **Bonus** | Paiement en mode test (Stripe), assistant IA Agentforce |
| **Hors périmètre** | Vraies bornes physiques, application mobile native, facturation réelle |

---

## 3. Acteurs

| Acteur | Rôle | Interface |
| :--- | :--- | :--- |
| **Client conducteur** | Trouve une borne disponible, consulte l'historique de ses recharges, signale un problème | Portail Experience Cloud |
| **Technicien** | Reçoit ses tickets, intervient, clôture l'intervention | Salesforce (application mobile gratuite) |
| **Responsable réseau** | Suit l'activité, les pannes et les prédictions, affecte les techniciens | Salesforce Lightning |
| **Administrateur** | Paramètre les profils, les règles et les intégrations | Setup Salesforce |
| **Bornes simulées** | Envoient leur état, leurs sessions et leurs codes d'erreur | MQTT / API REST |
| **Service IA** | Calcule un score de risque de panne par borne | API REST |

---

## 4. Besoins fonctionnels

Priorités MoSCoW : `M` = indispensable, `S` = souhaité, `C` = bonus.

| ID | Module | Exigence | Priorité |
| :--- | :--- | :--- | :---: |
| **BF-01** | Modèle de données | Objets `Station__c` (site), `Borne__c`, `Session_Recharge__c`, `Mesure_Borne__c` ; tickets via l'objet standard `Case` | M |
| **BF-02** | Simulation | Script simulant 10 à 20 bornes : démarrage et fin de session, énergie consommée, température, codes d'erreur | M |
| **BF-03** | Intégration temps réel | Réception des messages des bornes et mise à jour de leur statut dans Salesforce (`Disponible`, `En charge`, `Hors service`) | M |
| **BF-04** | Prédiction IA | Envoi périodique des mesures au service IA et stockage du score de risque (0 à 100) sur la borne | M |
| **BF-05** | Maintenance | Création automatique d'un `Case` si panne ou score supérieur à 70, affectation au technicien du secteur | M |
| **BF-06** | Suivi intervention | Le technicien met à jour le ticket ; la borne repasse en `Disponible` à la clôture | M |
| **BF-07** | Tableau de bord | Taux d'occupation, énergie délivrée, nombre de pannes, bornes à risque, délai moyen de réparation | M |
| **BF-08** | Portail client | Carte des bornes avec statut en temps réel, historique des recharges, signalement d'un problème | S |
| **BF-09** | Notifications | Alerte Telegram au technicien et au responsable lors d'une panne | S |
| **BF-10** | Paiement | Paiement d'une session en mode test Stripe | C |
| **BF-11** | Assistant IA | Résumé de l'historique d'une borne pour le technicien (Agentforce) | C |

---

## 5. Architecture

Les bornes simulées publient leurs mesures sur MQTT ; une passerelle les pousse dans Salesforce, qui interroge l'API IA et déclenche la maintenance.

> Une panne simulée devient un ticket Salesforce sans action manuelle.

Le flux principal va de gauche à droite : borne, broker, passerelle, Salesforce, puis alerte au technicien.

```text
[Bornes simulées: Python + OCPP]
        │
        ▼
[Broker MQTT: Mosquitto]
        │
        ▼
[Passerelle: Node-RED → API REST]
        │
        ▼
┌──────────────────────────────────────────────────────────┐
│                 Salesforce Developer Edition             │
│  • Platform Events (Réception des mesures)               │
│  • Bornes et sessions (Statut et score de risque)        │
│  • Flow de maintenance (Case si panne ou risque élevé)   │
│  • Tableau de bord (Pannes, occupation, énergie)         │
│  • Portail Experience Cloud (Carte Leaflet, historique)  │
└───────┬──────────────────────────┬───────────────────────┘
        │                          │
        ▼                          ▼
[API IA (FastAPI)]        [Bot Telegram]
(Score de risque 0-100)   (Alerte technicien)

[Client conducteur: Navigateur web] ──► Portail Experience Cloud
```

| Intégration | Sens | Méthode | Sécurité |
| :--- | :--- | :--- | :--- |
| **Passerelle → Salesforce** | Entrant | API REST Salesforce, publication de Platform Events | OAuth 2.0 (Connected App) |
| **Salesforce → API IA** | Sortant | Callout REST JSON (Queueable Apex) | Named Credential + clé API |
| **Salesforce → Telegram** | Sortant | Callout REST (Bot API) | Named Credential + jeton du bot |
| **Portail → carte** | Navigateur | Leaflet + tuiles OpenStreetMap | Aucune donnée sensible |

---

## 6. Besoins non fonctionnels

| Catégorie | Exigence |
| :--- | :--- |
| **Sécurité** | Profils et Permission Sets par acteur ; Named Credentials pour les appels externes, aucun secret dans le code ; authentification OAuth 2.0 de la passerelle |
| **Temps réel** | Statut d'une borne mis à jour dans Salesforce en moins de 10 secondes |
| **Fiabilité** | Traitements asynchrones (Platform Events, Queueable), gestion des erreurs et journal `Integration_Log__c` |
| **Limites Salesforce** | Mesures envoyées par lots pour respecter les limites d'API de la Developer Edition |
| **Qualité** | Couverture de tests Apex au moins 75 %, collection Postman pour chaque API |
| **Ergonomie** | Interface responsive, en français |

---

## 7. Outils et technologies (100% gratuits)

| Besoin | Outil |
| :--- | :--- |
| **CRM, back-office, portail** | Salesforce Developer Edition (Experience Cloud inclus) |
| **Développement Salesforce** | Apex, LWC, Flows, Platform Events, VS Code, Salesforce CLI |
| **Simulation des bornes** | Python + bibliothèque open source `ocpp` |
| **Messagerie IoT** | MQTT avec Mosquitto |
| **Passerelle vers Salesforce** | Node-RED ou script Python (API REST Salesforce) |
| **Prédiction des pannes** | Python, pandas, scikit-learn, FastAPI |
| **Hébergement de l'API IA** | Render (offre gratuite) ou local exposé avec ngrok |
| **Carte des bornes** | Leaflet + OpenStreetMap |
| **Notifications** | Bot Telegram, e-mails Salesforce |
| **Paiement (bonus)** | Stripe en mode test |
| **Tests d'API** | Postman |
| **Versionnement** | Git + GitHub |
| **Gestion de projet** | Trello ou Jira (offre gratuite) |
| **Conception** | draw.io, PlantUML |

---

## 8. Planning, livrables et risques

### Planning (10 semaines, sprints d'une semaine)

1. **Semaine 1 — Cadrage** : besoins, backlog, maquettes, création de l'org Developer Edition.
2. **Semaine 2 — Conception** : modèle de données, cas d'utilisation, diagrammes de séquence des API.
3. **Semaine 3 — Salesforce** : objets, profils, pages Lightning.
4. **Semaine 4 — Simulateur de bornes** : Python, OCPP, MQTT.
5. **Semaine 5 — Passerelle et intégration temps réel** vers Salesforce.
6. **Semaine 6 — Modèle IA de prédiction** et API FastAPI.
7. **Semaine 7 — Automatisation** des tickets de maintenance et tableau de bord.
8. **Semaine 8 — Portail client**, carte et notifications Telegram.
9. **Semaine 9 — Tests**, corrections, bonus si le temps le permet.
10. **Semaine 10 — Rapport**, démonstration et soutenance.

### Livrables

- [ ] Cahier des charges validé
- [ ] Dossier de conception (UML, modèle de données)
- [ ] Code source sur GitHub (Salesforce, simulateur, API IA)
- [ ] Org Salesforce de démonstration
- [ ] Rapport et présentation de soutenance

### Risques et parades

| Risque | Parade |
| :--- | :--- |
| **Pas de données réelles de pannes** | Jeu de données généré par le simulateur |
| **Limites d'API de la Developer Edition** | Envoi des mesures par lots, fréquence réduite |
| **Offre gratuite d'hébergement indisponible** | API IA en local exposée avec ngrok |
| **Manque de temps** | Bonus traités seulement après le périmètre indispensable |

**Critère d'acceptation.** En démonstration, une borne simulée tombe en panne ; son statut change dans Salesforce, un ticket est créé et affecté, le technicien est notifié et le tableau de bord se met à jour.
