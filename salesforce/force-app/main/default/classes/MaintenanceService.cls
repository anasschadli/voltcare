/**
 * Maintenance tickets for the chargers (ENSA-25, ENSA-26, ENSA-27, ENSA-28; BF-05, BF-06).
 *
 * - openCases(), from BorneTrigger: a borne that goes "Hors service" gets a
 *   "Panne" Case; a borne whose new score makes Risque_Eleve__c true gets a
 *   "Risque élevé" Case. The threshold lives only in the Risque_Eleve__c
 *   formula (score > 70), so the bornes are read back after the save to get it.
 * - No second Case while the borne has an open one, whatever its type, and at
 *   most one Case per borne in a batch of 200 events (ENSA-27).
 * - Owner: the station's technician (Station__c.Technicien__c) when the user
 *   is active, else the "VoltCare Maintenance" queue (ENSA-26).
 * - closeCases(), from CaseTrigger: when a Case closes, its borne goes back to
 *   "Disponible", its error code is cleared and Derniere_Maintenance__c takes
 *   the close date (ENSA-28). A borne that still has another open Case is left
 *   as it is.
 *
 * Failures never block the save that caused them: they are written to
 * Integration_Log__c (integration "Maintenance") through IntegrationLogger.
 */
public without sharing class MaintenanceService {
    public static final String TYPE_PANNE = 'Panne';
    public static final String TYPE_RISQUE = 'Risque élevé';
    public static final String STATUT_HORS_SERVICE = 'Hors service';
    public static final String STATUT_DISPONIBLE = 'Disponible';
    public static final String QUEUE_MAINTENANCE = 'VoltCare_Maintenance';

    public static final String CODE_ECHEC_CASE = 'ECHEC_CASE';
    public static final String CODE_ECHEC_CLOTURE = 'ECHEC_CLOTURE';

    @TestVisible
    private static Boolean simulerEchecCreation = false;

    // ---- ENSA-25, 26, 27: open a Case ----

    /** After insert or update of Borne__c. oldById is null on insert. */
    public static void openCases(List<Borne__c> bornes, Map<Id, Borne__c> oldById) {
        Set<Id> enPanne = new Set<Id>();
        Set<Id> scoreChange = new Set<Id>();
        for (Borne__c borne : bornes) {
            Borne__c old = oldById == null ? null : oldById.get(borne.Id);
            if (borne.Statut__c == STATUT_HORS_SERVICE && (old == null || old.Statut__c != STATUT_HORS_SERVICE)) {
                enPanne.add(borne.Id);
            }
            if (borne.Score_Risque__c != null && (old == null || old.Score_Risque__c != borne.Score_Risque__c)) {
                scoreChange.add(borne.Id);
            }
        }
        if (enPanne.isEmpty() && scoreChange.isEmpty()) {
            return;
        }
        try {
            createCases(enPanne, scoreChange);
        } catch (Exception e) {
            Set<Id> all = new Set<Id>(enPanne);
            all.addAll(scoreChange);
            log(CODE_ECHEC_CASE, null, 'Tickets non créés pour ' + all.size() + ' borne(s) : ' + e.getMessage());
        }
        IntegrationLogger.flush();
    }

    private static void createCases(Set<Id> enPanne, Set<Id> scoreChange) {
        if (Test.isRunningTest() && simulerEchecCreation) {
            throw new MaintenanceException('Échec simulé de la création des tickets.');
        }
        Set<Id> ids = new Set<Id>(enPanne);
        ids.addAll(scoreChange);

        Set<Id> withOpenCase = new Set<Id>();
        for (Case open : [SELECT Borne__c FROM Case WHERE IsClosed = FALSE AND Borne__c IN :ids WITH SYSTEM_MODE]) {
            withOpenCase.add(open.Borne__c);
        }

        Id queueId = maintenanceQueueId();
        List<Case> cases = new List<Case>();
        for (Borne__c borne : [
            SELECT
                Id,
                Name,
                Code_Borne__c,
                Code_Erreur__c,
                Score_Risque__c,
                Risque_Eleve__c,
                Station__r.Name,
                Station__r.Code_Station__c,
                Station__r.Technicien__c,
                Station__r.Technicien__r.IsActive
            FROM Borne__c
            WHERE Id IN :ids
            WITH SYSTEM_MODE
        ]) {
            if (withOpenCase.contains(borne.Id)) {
                continue; // ENSA-27
            }
            String type;
            if (enPanne.contains(borne.Id)) {
                type = TYPE_PANNE; // a fault wins over a high score
            } else if (borne.Risque_Eleve__c) {
                type = TYPE_RISQUE;
            } else {
                continue;
            }
            Case ticket = buildCase(borne, type, queueId);
            if (ticket != null) {
                cases.add(ticket);
                withOpenCase.add(borne.Id); // one Case per borne, even in one batch
            }
        }
        if (cases.isEmpty()) {
            return;
        }
        List<Database.SaveResult> results = Database.insert(cases, false, AccessLevel.SYSTEM_MODE);
        for (Integer i = 0; i < results.size(); i++) {
            if (!results[i].isSuccess()) {
                log(CODE_ECHEC_CASE, cases[i].Borne__c, describe(results[i].getErrors()));
            }
        }
    }

    @TestVisible
    private static Case buildCase(Borne__c borne, String type, Id queueId) {
        String score = borne.Score_Risque__c == null ? 'aucun' : String.valueOf(borne.Score_Risque__c.intValue());
        String subject;
        if (type == TYPE_PANNE) {
            subject =
                'Panne' +
                (borne.Code_Erreur__c == null ? '' : ' ' + borne.Code_Erreur__c) +
                ' - ' +
                borne.Code_Borne__c;
        } else {
            subject = 'Risque élevé (score ' + score + ') - ' + borne.Code_Borne__c;
        }

        Case ticket = new Case(
            Subject = subject.left(255),
            Type = type,
            Borne__c = borne.Id,
            Code_Erreur__c = borne.Code_Erreur__c,
            Description =
                'Ticket créé automatiquement.' +
                '\nBorne : ' +
                borne.Code_Borne__c +
                '\nStation : ' +
                borne.Station__r.Name +
                ' (' +
                borne.Station__r.Code_Station__c +
                ')' +
                '\nOrigine : ' +
                type +
                '\nCode erreur : ' +
                (borne.Code_Erreur__c == null ? 'aucun' : borne.Code_Erreur__c) +
                '\nScore de risque à la création : ' +
                score
        );

        Id ownerId = ownerFor(borne, queueId);
        if (ownerId != null) {
            ticket.OwnerId = ownerId;
        }
        return ticket;
    }

    /** ENSA-26: the station's technician, else the maintenance queue, else the running user. */
    @TestVisible
    private static Id ownerFor(Borne__c borne, Id queueId) {
        if (
            borne.Station__r != null &&
            borne.Station__r.Technicien__c != null &&
            borne.Station__r.Technicien__r.IsActive
        ) {
            return borne.Station__r.Technicien__c;
        }
        return queueId;
    }

    @TestVisible
    private static Id queueIdCache;

    @TestVisible
    private static Id maintenanceQueueId() {
        if (queueIdCache == null) {
            List<Group> queues = [
                SELECT Id
                FROM Group
                WHERE Type = 'Queue' AND DeveloperName = :QUEUE_MAINTENANCE
                WITH SYSTEM_MODE
                LIMIT 1
            ];
            if (!queues.isEmpty()) {
                queueIdCache = queues[0].Id;
            }
        }
        return queueIdCache;
    }

    // ---- ENSA-28: close a Case ----

    /** After update of Case. */
    public static void closeCases(List<Case> cases, Map<Id, Case> oldById) {
        Map<Id, Datetime> closedAtByBorne = new Map<Id, Datetime>();
        Set<Id> closedCaseIds = new Set<Id>();
        for (Case ticket : cases) {
            Case old = oldById.get(ticket.Id);
            if (ticket.IsClosed && !old.IsClosed && ticket.Borne__c != null) {
                Datetime closedAt = ticket.ClosedDate == null ? Datetime.now() : ticket.ClosedDate;
                Datetime current = closedAtByBorne.get(ticket.Borne__c);
                if (current == null || closedAt > current) {
                    closedAtByBorne.put(ticket.Borne__c, closedAt);
                }
                closedCaseIds.add(ticket.Id);
            }
        }
        if (closedAtByBorne.isEmpty()) {
            return;
        }
        try {
            releaseBornes(closedAtByBorne, closedCaseIds);
        } catch (Exception e) {
            log(CODE_ECHEC_CLOTURE, null, 'Bornes non remises en service : ' + e.getMessage());
        }
        IntegrationLogger.flush();
    }

    private static void releaseBornes(Map<Id, Datetime> closedAtByBorne, Set<Id> closedCaseIds) {
        Set<Id> stillOpen = new Set<Id>();
        for (Case other : [
            SELECT Borne__c
            FROM Case
            WHERE IsClosed = FALSE AND Borne__c IN :closedAtByBorne.keySet() AND Id NOT IN :closedCaseIds
            WITH SYSTEM_MODE
        ]) {
            stillOpen.add(other.Borne__c);
        }

        List<Borne__c> updates = new List<Borne__c>();
        for (Id borneId : closedAtByBorne.keySet()) {
            if (stillOpen.contains(borneId)) {
                continue;
            }
            updates.add(
                new Borne__c(
                    Id = borneId,
                    Statut__c = STATUT_DISPONIBLE,
                    Code_Erreur__c = null,
                    Derniere_Maintenance__c = closedAtByBorne.get(borneId)
                )
            );
        }
        if (updates.isEmpty()) {
            return;
        }
        List<Database.SaveResult> results = Database.update(updates, false, AccessLevel.SYSTEM_MODE);
        for (Integer i = 0; i < results.size(); i++) {
            if (!results[i].isSuccess()) {
                log(CODE_ECHEC_CLOTURE, updates[i].Id, describe(results[i].getErrors()));
            }
        }
    }

    // ---- Helpers ----

    private static void log(String code, Id borneId, String message) {
        Integration_Log__c row = IntegrationLogger.interne(
            IntegrationLogger.INTEGRATION_MAINTENANCE,
            code,
            null,
            borneId,
            message
        );
        IntegrationLogger.add(row);
    }

    private static String describe(List<Database.Error> errors) {
        List<String> parts = new List<String>();
        for (Database.Error error : errors) {
            parts.add(error.getStatusCode() + ': ' + error.getMessage());
        }
        return String.join(parts, '; ');
    }

    public class MaintenanceException extends Exception {}
}
