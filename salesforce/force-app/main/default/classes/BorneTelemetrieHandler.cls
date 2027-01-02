/**
 * Processes Borne_Telemetrie__e events (ENSA-18, BF-03).
 *
 * One event type, four kinds of message, chosen by Type__c:
 * - STATUT: sets Borne__c.Statut__c and Code_Erreur__c. Hors service also moves
 *   Derniere_Panne__c. The Case for a fault (ENSA-25) is not created here: a
 *   record-triggered Flow on Borne__c can react to the status change.
 * - MESURE: inserts one Mesure_Borne__c. A Message_Id__c already stored or
 *   already seen in the batch is skipped, so a duplicate MQTT message (QoS 1)
 *   never makes a second row. Also updates the error code and the last fault,
 *   error and warning dates that the AI API reads.
 * - SESSION_DEBUT, SESSION_FIN: upsert of Session_Recharge__c on Session_Id__c.
 *   Each new session adds 1 to Borne__c.Nb_Sessions_Total__c.
 *
 * Events are applied in Horodatage__c order within a batch. Every DML uses
 * partial success, so one bad event never blocks the others; each failed event
 * writes an Integration_Log__c row with its Message_Id__c (ENSA-19).
 *
 * Runs as the Automated Process user, in system mode.
 */
public without sharing class BorneTelemetrieHandler {
    public static final String TYPE_MESURE = 'MESURE';
    public static final String TYPE_STATUT = 'STATUT';
    public static final String TYPE_SESSION_DEBUT = 'SESSION_DEBUT';
    public static final String TYPE_SESSION_FIN = 'SESSION_FIN';

    public static final String STATUT_HORS_SERVICE = 'Hors service';

    // Integration_Log__c.Code__c values written by this class.
    public static final String CODE_TYPE_INCONNU = 'TYPE_INCONNU';
    public static final String CODE_BORNE_INCONNUE = 'BORNE_INCONNUE';
    public static final String CODE_STATION_INCOHERENTE = 'STATION_INCOHERENTE';
    public static final String CODE_CHAMP_MANQUANT = 'CHAMP_MANQUANT';
    public static final String CODE_VALEUR_INVALIDE = 'VALEUR_INVALIDE';
    public static final String CODE_ECHEC_MESURE = 'ECHEC_MESURE';
    public static final String CODE_ECHEC_SESSION = 'ECHEC_SESSION';
    public static final String CODE_ECHEC_BORNE = 'ECHEC_BORNE';
    public static final String CODE_ERREUR_TRAITEMENT = 'ERREUR_TRAITEMENT';

    private static final Set<String> TYPES = new Set<String>{
        TYPE_MESURE,
        TYPE_STATUT,
        TYPE_SESSION_DEBUT,
        TYPE_SESSION_FIN
    };

    // Lower-case value -> picklist API name, so 'hors service' is accepted too.
    private static final Map<String, String> STATUTS = new Map<String, String>{
        'disponible' => 'Disponible',
        'en charge' => 'En charge',
        'hors service' => STATUT_HORS_SERVICE
    };

    private static final Set<String> CODES_ERREUR = new Set<String>{ 'E01', 'E02', 'E03', 'E04', 'E05' };

    public static void handle(List<Borne_Telemetrie__e> events) {
        if (events == null || events.isEmpty()) {
            return;
        }
        try {
            new BorneTelemetrieHandler().run(events);
        } catch (Exception e) {
            // Unexpected failure of the whole batch: keep a trace instead of losing it silently.
            IntegrationLogger.add(
                IntegrationLogger.entrant(
                    IntegrationLogger.INTEGRATION_PLATFORM_EVENT,
                    CODE_ERREUR_TRAITEMENT,
                    events[0].Message_Id__c,
                    null,
                    'Lot de ' + events.size() + ' événements non traité : ' + e.getMessage() + '\n' + e.getStackTraceString()
                )
            );
        }
        IntegrationLogger.flush();
    }

    // Borne state as read, keyed by upper-case Code_Borne__c.
    private final Map<String, Borne__c> bornesByCode = new Map<String, Borne__c>();
    // Working copy of each touched borne, and its events for error logging.
    private final Map<Id, Borne__c> bornesTouched = new Map<Id, Borne__c>();
    private final Map<Id, List<Borne_Telemetrie__e>> eventsByBorne = new Map<Id, List<Borne_Telemetrie__e>>();
    private final Map<Id, Integer> newSessionsByBorne = new Map<Id, Integer>();

    private final Set<String> knownMessageIds = new Set<String>();
    private final List<Mesure_Borne__c> mesures = new List<Mesure_Borne__c>();
    private final List<Borne_Telemetrie__e> mesureEvents = new List<Borne_Telemetrie__e>();

    private final Map<String, Session_Recharge__c> existingSessions = new Map<String, Session_Recharge__c>();
    private final Map<String, Session_Recharge__c> sessions = new Map<String, Session_Recharge__c>();
    private final Map<String, List<Borne_Telemetrie__e>> eventsBySession = new Map<String, List<Borne_Telemetrie__e>>();

    private void run(List<Borne_Telemetrie__e> events) {
        loadBornes(events);

        List<Item> items = new List<Item>();
        Set<String> messageIds = new Set<String>();
        Set<String> sessionIds = new Set<String>();
        for (Integer i = 0; i < events.size(); i++) {
            Borne_Telemetrie__e event = events[i];
            Borne__c borne = validate(event);
            if (borne == null) {
                continue;
            }
            items.add(new Item(event, borne, i));
            String kind = normalizeType(event.Type__c);
            if (kind == TYPE_MESURE) {
                messageIds.add(event.Message_Id__c.trim());
            } else if (kind == TYPE_SESSION_DEBUT || kind == TYPE_SESSION_FIN) {
                sessionIds.add(event.Session_Id__c.trim());
            }
        }
        if (items.isEmpty()) {
            return;
        }
        items.sort();

        loadExisting(messageIds, sessionIds);

        for (Item item : items) {
            String kind = normalizeType(item.event.Type__c);
            Borne__c state = touch(item.borne, item.event);
            if (kind == TYPE_STATUT) {
                applyStatut(state, item.event);
            } else if (kind == TYPE_MESURE) {
                applyMesure(state, item.event);
            } else {
                applySession(state, item.event, kind);
            }
        }

        saveMesures();
        saveSessions();
        saveBornes();
    }

    // ---- Reading ----

    private void loadBornes(List<Borne_Telemetrie__e> events) {
        Set<String> codes = new Set<String>();
        for (Borne_Telemetrie__e event : events) {
            if (String.isNotBlank(event.Borne_Code__c)) {
                codes.add(event.Borne_Code__c.trim());
            }
        }
        if (codes.isEmpty()) {
            return;
        }
        for (Borne__c borne : [
            SELECT
                Id,
                Code_Borne__c,
                Statut__c,
                Code_Erreur__c,
                Derniere_Panne__c,
                Derniere_Erreur__c,
                Dernier_Avertissement__c,
                Nb_Sessions_Total__c,
                Station__r.Code_Station__c
            FROM Borne__c
            WHERE Code_Borne__c IN :codes
            WITH SYSTEM_MODE
        ]) {
            bornesByCode.put(borne.Code_Borne__c.toUpperCase(), borne);
        }
    }

    private void loadExisting(Set<String> messageIds, Set<String> sessionIds) {
        if (!messageIds.isEmpty()) {
            for (Mesure_Borne__c mesure : [
                SELECT Message_Id__c
                FROM Mesure_Borne__c
                WHERE Message_Id__c IN :messageIds
                WITH SYSTEM_MODE
            ]) {
                knownMessageIds.add(mesure.Message_Id__c.toUpperCase());
            }
        }
        if (!sessionIds.isEmpty()) {
            for (Session_Recharge__c session : [
                SELECT Id, Session_Id__c, Borne__c, Debut__c, Fin__c
                FROM Session_Recharge__c
                WHERE Session_Id__c IN :sessionIds
                WITH SYSTEM_MODE
            ]) {
                existingSessions.put(session.Session_Id__c.toUpperCase(), session);
            }
        }
    }

    // ---- Checks ----

    /** Returns the event's borne, or null after logging why the event is rejected. */
    private Borne__c validate(Borne_Telemetrie__e event) {
        String kind = normalizeType(event.Type__c);
        if (!TYPES.contains(kind)) {
            reject(event, null, CODE_TYPE_INCONNU, 'Type__c inconnu : ' + event.Type__c);
            return null;
        }
        if (String.isBlank(event.Borne_Code__c)) {
            reject(event, null, CODE_CHAMP_MANQUANT, 'Borne_Code__c manquant.');
            return null;
        }
        Borne__c borne = bornesByCode.get(event.Borne_Code__c.trim().toUpperCase());
        if (borne == null) {
            reject(event, null, CODE_BORNE_INCONNUE, 'Aucune borne avec le code ' + event.Borne_Code__c + '.');
            return null;
        }
        if (
            String.isNotBlank(event.Station_Code__c) &&
            !event.Station_Code__c.trim().equalsIgnoreCase(borne.Station__r.Code_Station__c)
        ) {
            reject(
                event,
                borne.Id,
                CODE_STATION_INCOHERENTE,
                'La borne ' +
                    borne.Code_Borne__c +
                    ' appartient à la station ' +
                    borne.Station__r.Code_Station__c +
                    ', pas à ' +
                    event.Station_Code__c +
                    '.'
            );
            return null;
        }

        List<String> missing = missingFields(event, kind);
        if (!missing.isEmpty()) {
            reject(event, borne.Id, CODE_CHAMP_MANQUANT, 'Champs manquants : ' + String.join(missing, ', ') + '.');
            return null;
        }
        if ((kind == TYPE_STATUT || kind == TYPE_MESURE) && normalizeStatut(event.Statut__c) == null) {
            reject(event, borne.Id, CODE_VALEUR_INVALIDE, 'Statut__c invalide : ' + event.Statut__c);
            return null;
        }
        if (String.isNotBlank(event.Code_Erreur__c) && !CODES_ERREUR.contains(normalizeCode(event.Code_Erreur__c))) {
            reject(event, borne.Id, CODE_VALEUR_INVALIDE, 'Code_Erreur__c invalide : ' + event.Code_Erreur__c);
            return null;
        }
        return borne;
    }

    private static List<String> missingFields(Borne_Telemetrie__e event, String kind) {
        List<String> missing = new List<String>();
        if (event.Horodatage__c == null) {
            missing.add('Horodatage__c');
        }
        if (kind == TYPE_STATUT && String.isBlank(event.Statut__c)) {
            missing.add('Statut__c');
        }
        if (kind == TYPE_MESURE) {
            if (String.isBlank(event.Message_Id__c)) {
                missing.add('Message_Id__c');
            }
            if (String.isBlank(event.Statut__c)) {
                missing.add('Statut__c');
            }
            // Required on Mesure_Borne__c.
            Map<String, Decimal> numbers = new Map<String, Decimal>{
                'Tension_V__c' => event.Tension_V__c,
                'Courant_A__c' => event.Courant_A__c,
                'Puissance_kW__c' => event.Puissance_kW__c,
                'Temperature_C__c' => event.Temperature_C__c,
                'SoC_Pct__c' => event.SoC_Pct__c,
                'Compteur_Energie_kWh__c' => event.Compteur_Energie_kWh__c,
                'Duree_Session_Min__c' => event.Duree_Session_Min__c,
                'Serie_Erreurs__c' => event.Serie_Erreurs__c
            };
            for (String field : numbers.keySet()) {
                if (numbers.get(field) == null) {
                    missing.add(field);
                }
            }
        }
        if ((kind == TYPE_SESSION_DEBUT || kind == TYPE_SESSION_FIN) && String.isBlank(event.Session_Id__c)) {
            missing.add('Session_Id__c');
        }
        return missing;
    }

    // ---- Applying events ----

    private Borne__c touch(Borne__c borne, Borne_Telemetrie__e event) {
        Borne__c state = bornesTouched.get(borne.Id);
        if (state == null) {
            state = borne.clone(true, true, false, false);
            bornesTouched.put(borne.Id, state);
            eventsByBorne.put(borne.Id, new List<Borne_Telemetrie__e>());
        }
        eventsByBorne.get(borne.Id).add(event);
        return state;
    }

    private void applyStatut(Borne__c state, Borne_Telemetrie__e event) {
        String statut = normalizeStatut(event.Statut__c);
        state.Statut__c = statut;
        state.Code_Erreur__c = normalizeCode(event.Code_Erreur__c);
        if (statut == STATUT_HORS_SERVICE) {
            state.Derniere_Panne__c = later(state.Derniere_Panne__c, event.Horodatage__c);
        }
    }

    private void applyMesure(Borne__c state, Borne_Telemetrie__e event) {
        String messageKey = event.Message_Id__c.trim().toUpperCase();
        if (knownMessageIds.contains(messageKey)) {
            return; // duplicate delivery: already stored or already in this batch
        }
        knownMessageIds.add(messageKey);

        String statut = normalizeStatut(event.Statut__c);
        String code = normalizeCode(event.Code_Erreur__c);
        mesures.add(
            new Mesure_Borne__c(
                Borne__c = state.Id,
                Message_Id__c = event.Message_Id__c.trim(),
                Horodatage__c = event.Horodatage__c,
                Statut__c = statut,
                Tension_V__c = event.Tension_V__c,
                Courant_A__c = event.Courant_A__c,
                Puissance_kW__c = event.Puissance_kW__c,
                Temperature_C__c = event.Temperature_C__c,
                SoC_Pct__c = event.SoC_Pct__c,
                Compteur_Energie_kWh__c = event.Compteur_Energie_kWh__c,
                Duree_Session_Min__c = event.Duree_Session_Min__c,
                Code_Erreur__c = code,
                Serie_Erreurs__c = event.Serie_Erreurs__c
            )
        );
        mesureEvents.add(event);

        // Same rules as preprocess.py: every faulty or erroring reading moves the date.
        state.Code_Erreur__c = code;
        if (statut == STATUT_HORS_SERVICE) {
            state.Derniere_Panne__c = later(state.Derniere_Panne__c, event.Horodatage__c);
        }
        if (code != null) {
            state.Derniere_Erreur__c = later(state.Derniere_Erreur__c, event.Horodatage__c);
            if (statut != STATUT_HORS_SERVICE) {
                state.Dernier_Avertissement__c = later(state.Dernier_Avertissement__c, event.Horodatage__c);
            }
        }
    }

    private void applySession(Borne__c state, Borne_Telemetrie__e event, String kind) {
        String sessionId = event.Session_Id__c.trim();
        String key = sessionId.toUpperCase();

        Session_Recharge__c session = sessions.get(key);
        if (session == null) {
            session = new Session_Recharge__c(Session_Id__c = sessionId);
            if (!existingSessions.containsKey(key)) {
                session.Borne__c = state.Id;
            }
            sessions.put(key, session);
            eventsBySession.put(key, new List<Borne_Telemetrie__e>());
        }
        eventsBySession.get(key).add(event);

        if (kind == TYPE_SESSION_DEBUT) {
            session.Debut__c = event.Horodatage__c;
        } else {
            session.Fin__c = event.Horodatage__c;
            if (event.Energie_Session_kWh__c != null) {
                session.Energie_kWh__c = event.Energie_Session_kWh__c;
            }
            Session_Recharge__c stored = existingSessions.get(key);
            Boolean hasStart = session.Debut__c != null || (stored != null && stored.Debut__c != null);
            if (!hasStart) {
                // SESSION_FIN before SESSION_DEBUT: the start is the end minus the duration.
                session.Debut__c = startFromDuration(event);
            }
        }
    }

    private static Datetime startFromDuration(Borne_Telemetrie__e event) {
        if (event.Duree_Session_Min__c == null || event.Duree_Session_Min__c <= 0) {
            return event.Horodatage__c;
        }
        Integer seconds = Math.round(event.Duree_Session_Min__c * 60);
        return event.Horodatage__c.addSeconds(-seconds);
    }

    // ---- Saving ----

    private void saveMesures() {
        if (mesures.isEmpty()) {
            return;
        }
        List<Database.SaveResult> results = Database.insert(mesures, false, AccessLevel.SYSTEM_MODE);
        for (Integer i = 0; i < results.size(); i++) {
            Database.SaveResult result = results[i];
            if (result.isSuccess() || isDuplicate(result.getErrors())) {
                continue;
            }
            reject(mesureEvents[i], mesures[i].Borne__c, CODE_ECHEC_MESURE, describe(result.getErrors()));
        }
    }

    private void saveSessions() {
        if (sessions.isEmpty()) {
            return;
        }
        List<String> keys = new List<String>(sessions.keySet());
        List<Session_Recharge__c> records = new List<Session_Recharge__c>();
        for (String key : keys) {
            records.add(sessions.get(key));
        }
        List<Database.UpsertResult> results = Database.upsert(records, Session_Recharge__c.Session_Id__c, false, AccessLevel.SYSTEM_MODE);
        for (Integer i = 0; i < results.size(); i++) {
            Database.UpsertResult result = results[i];
            List<Borne_Telemetrie__e> events = eventsBySession.get(keys[i]);
            Id borneId = bornesByCode.get(events[0].Borne_Code__c.trim().toUpperCase()).Id;
            if (result.isSuccess()) {
                if (result.isCreated()) {
                    Integer count = newSessionsByBorne.get(borneId);
                    newSessionsByBorne.put(borneId, (count == null ? 0 : count) + 1);
                }
                continue;
            }
            for (Borne_Telemetrie__e event : events) {
                reject(event, borneId, CODE_ECHEC_SESSION, describe(result.getErrors()));
            }
        }
    }

    private void saveBornes() {
        List<Borne__c> updates = new List<Borne__c>();
        for (Borne__c state : bornesTouched.values()) {
            Borne__c original = bornesByCode.get(state.Code_Borne__c.toUpperCase());
            Borne__c changes = new Borne__c(Id = state.Id);
            Boolean changed = false;
            for (
                Schema.SObjectField field : new List<Schema.SObjectField>{
                    Borne__c.Statut__c,
                    Borne__c.Code_Erreur__c,
                    Borne__c.Derniere_Panne__c,
                    Borne__c.Derniere_Erreur__c,
                    Borne__c.Dernier_Avertissement__c
                }
            ) {
                if (state.get(field) != original.get(field)) {
                    changes.put(field, state.get(field));
                    changed = true;
                }
            }
            Integer newSessions = newSessionsByBorne.get(state.Id);
            if (newSessions != null && newSessions > 0) {
                Decimal total = original.Nb_Sessions_Total__c == null ? 0 : original.Nb_Sessions_Total__c;
                changes.Nb_Sessions_Total__c = total + newSessions;
                changed = true;
            }
            if (changed) {
                updates.add(changes);
            }
        }
        if (updates.isEmpty()) {
            return;
        }
        List<Database.SaveResult> results = Database.update(updates, false, AccessLevel.SYSTEM_MODE);
        for (Integer i = 0; i < results.size(); i++) {
            if (results[i].isSuccess()) {
                continue;
            }
            Id borneId = updates[i].Id;
            for (Borne_Telemetrie__e event : eventsByBorne.get(borneId)) {
                reject(event, borneId, CODE_ECHEC_BORNE, describe(results[i].getErrors()));
            }
        }
    }

    // ---- Helpers ----

    private static void reject(Borne_Telemetrie__e event, Id borneId, String code, String reason) {
        String message = reason;
        try {
            message += '\nÉvénement : ' + JSON.serialize(event);
        } catch (Exception e) {
            message += '\nÉvénement illisible : ' + e.getMessage();
        }
        IntegrationLogger.add(
            IntegrationLogger.entrant(
                IntegrationLogger.INTEGRATION_PLATFORM_EVENT,
                code,
                event.Message_Id__c,
                borneId,
                message
            )
        );
    }

    private static Boolean isDuplicate(List<Database.Error> errors) {
        for (Database.Error error : errors) {
            if (error.getStatusCode() == StatusCode.DUPLICATE_VALUE) {
                return true;
            }
        }
        return false;
    }

    private static String describe(List<Database.Error> errors) {
        List<String> parts = new List<String>();
        for (Database.Error error : errors) {
            String part = error.getStatusCode() + ': ' + error.getMessage();
            if (!error.getFields().isEmpty()) {
                part += ' (' + String.join(error.getFields(), ', ') + ')';
            }
            parts.add(part);
        }
        return String.join(parts, '; ');
    }

    private static Datetime later(Datetime current, Datetime candidate) {
        if (current == null || (candidate != null && candidate > current)) {
            return candidate;
        }
        return current;
    }

    @TestVisible
    private static String normalizeType(String value) {
        return value == null ? null : value.trim().toUpperCase();
    }

    @TestVisible
    private static String normalizeStatut(String value) {
        return value == null ? null : STATUTS.get(value.trim().toLowerCase());
    }

    @TestVisible
    private static String normalizeCode(String value) {
        return String.isBlank(value) ? null : value.trim().toUpperCase();
    }

    /** An accepted event with its borne, sortable by time then by arrival. */
    private class Item implements Comparable {
        final Borne_Telemetrie__e event;
        final Borne__c borne;
        final Integer position;

        Item(Borne_Telemetrie__e event, Borne__c borne, Integer position) {
            this.event = event;
            this.borne = borne;
            this.position = position;
        }

        public Integer compareTo(Object other) {
            Item that = (Item) other;
            if (event.Horodatage__c < that.event.Horodatage__c) {
                return -1;
            }
            if (event.Horodatage__c > that.event.Horodatage__c) {
                return 1;
            }
            return position - that.position;
        }
    }
}
