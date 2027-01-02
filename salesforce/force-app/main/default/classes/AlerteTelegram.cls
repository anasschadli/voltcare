/**
 * Telegram alert when a borne faults (BF-09, ENSA-39).
 *
 * CaseTrigger calls planifier() with the new Cases. Each "Panne" Case is sent
 * by a Queueable job, after the save, to:
 * - the Case owner (the station's technician), or the members of the queue
 *   when the Case has no technician;
 * - the network managers (permission set VoltCare_Responsable_Reseau).
 * Only active users with a User.Telegram_Chat_Id__c get a message, and a chat
 * id shared by several of them gets one.
 *
 * The bot token is part of the Bot API URL, so it lives in the URL of the
 * VoltCare_Telegram Named Credential, created in Setup and never in the repo.
 *
 * A failure never blocks the Case: it is written to Integration_Log__c
 * (integration "Telegram"), without the token.
 */
public without sharing class AlerteTelegram implements Queueable, Database.AllowsCallouts {
    public static final String ENDPOINT = 'callout:VoltCare_Telegram/sendMessage';
    public static final String PERMISSION_RESPONSABLE = 'VoltCare_Responsable_Reseau';
    public static final Integer TIMEOUT_MS = 10000;

    public static final String CODE_ECHEC_ENVOI = 'ECHEC_ENVOI';
    public static final String CODE_ECHEC_ALERTE = 'ECHEC_ALERTE';
    public static final String CODE_LIMITE = 'LIMITE_ALERTES';

    // Off in tests by default: the org's real users may have a chat id.
    @TestVisible
    private static Boolean actifEnTest = false;

    private final Set<Id> caseIds;

    public AlerteTelegram(Set<Id> caseIds) {
        this.caseIds = caseIds;
    }

    /** After insert of Case: starts one job for the new "Panne" Cases. */
    public static void planifier(List<Case> cases) {
        if (Test.isRunningTest() && !actifEnTest) {
            return;
        }
        Set<Id> pannes = new Set<Id>();
        for (Case ticket : cases) {
            if (ticket.Type == MaintenanceService.TYPE_PANNE && ticket.Borne__c != null) {
                pannes.add(ticket.Id);
            }
        }
        if (pannes.isEmpty()) {
            return;
        }
        // Going over this limit can't be caught, and would undo the Case.
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            log(CODE_LIMITE, null, null, 'Alertes non envoyées pour ' + pannes.size() + ' ticket(s) : trop de jobs.');
        } else {
            try {
                System.enqueueJob(new AlerteTelegram(pannes));
            } catch (Exception e) {
                log(CODE_ECHEC_ALERTE, null, null, 'Alertes non planifiées : ' + e.getMessage());
            }
        }
        IntegrationLogger.flush();
    }

    public void execute(QueueableContext context) {
        try {
            envoyerTout();
        } catch (Exception e) {
            log(CODE_ECHEC_ALERTE, null, null, 'Alertes non envoyées : ' + e.getMessage());
        }
        IntegrationLogger.flush(); // after the callouts: Apex refuses a callout after DML
    }

    private void envoyerTout() {
        List<Case> cases = [
            SELECT
                Id,
                CaseNumber,
                OwnerId,
                Code_Erreur__c,
                Borne__c,
                Borne__r.Code_Borne__c,
                Borne__r.Station__r.Name,
                Borne__r.Station__r.Code_Station__c
            FROM Case
            WHERE Id IN :caseIds
            WITH SYSTEM_MODE
            ORDER BY CaseNumber
        ];
        Set<Id> ownerIds = new Set<Id>();
        for (Case ticket : cases) {
            ownerIds.add(ticket.OwnerId);
        }
        Map<Id, Set<String>> chatsByOwner = destinataires(ownerIds);
        for (Case ticket : cases) {
            for (String chatId : chatsByOwner.get(ticket.OwnerId)) {
                if (Limits.getCallouts() >= Limits.getLimitCallouts()) {
                    log(CODE_LIMITE, ticket.CaseNumber, ticket.Borne__c, 'Trop d\'alertes dans un même lot : la suite n\'est pas envoyée.');
                    return;
                }
                envoyer(ticket, chatId);
            }
        }
    }

    /** The chat ids to alert for each Case owner (user or queue), managers included. */
    @TestVisible
    private static Map<Id, Set<String>> destinataires(Set<Id> ownerIds) {
        Map<Id, Set<Id>> usersByOwner = new Map<Id, Set<Id>>();
        Set<Id> userIds = new Set<Id>();
        for (Id ownerId : ownerIds) {
            usersByOwner.put(ownerId, new Set<Id>{ ownerId });
            userIds.add(ownerId);
        }
        for (GroupMember member : [
            SELECT GroupId, UserOrGroupId
            FROM GroupMember
            WHERE GroupId IN :ownerIds
            WITH SYSTEM_MODE
        ]) {
            usersByOwner.get(member.GroupId).add(member.UserOrGroupId);
            userIds.add(member.UserOrGroupId);
        }
        Set<Id> responsables = new Set<Id>();
        for (PermissionSetAssignment assignment : [
            SELECT AssigneeId
            FROM PermissionSetAssignment
            WHERE PermissionSet.Name = :PERMISSION_RESPONSABLE
            WITH SYSTEM_MODE
        ]) {
            responsables.add(assignment.AssigneeId);
        }
        userIds.addAll(responsables);

        Map<Id, String> chatByUser = new Map<Id, String>();
        for (User person : [
            SELECT Id, Telegram_Chat_Id__c
            FROM User
            WHERE Id IN :userIds AND IsActive = TRUE AND Telegram_Chat_Id__c != NULL
            WITH SYSTEM_MODE
        ]) {
            chatByUser.put(person.Id, person.Telegram_Chat_Id__c.trim());
        }

        Map<Id, Set<String>> chatsByOwner = new Map<Id, Set<String>>();
        for (Id ownerId : ownerIds) {
            Set<Id> people = usersByOwner.get(ownerId);
            people.addAll(responsables);
            Set<String> chats = new Set<String>();
            for (Id personId : people) {
                if (chatByUser.containsKey(personId)) {
                    chats.add(chatByUser.get(personId));
                }
            }
            chatsByOwner.put(ownerId, chats);
        }
        return chatsByOwner;
    }

    private static void envoyer(Case ticket, String chatId) {
        try {
            HttpRequest request = new HttpRequest();
            request.setEndpoint(ENDPOINT);
            request.setMethod('POST');
            request.setHeader('Content-Type', 'application/json; charset=UTF-8');
            request.setTimeout(TIMEOUT_MS);
            request.setBody(JSON.serialize(new Map<String, Object>{ 'chat_id' => chatId, 'text' => message(ticket) }));
            HttpResponse response = new Http().send(request);
            if (response.getStatusCode() != 200) {
                log(
                    CODE_ECHEC_ENVOI,
                    ticket.CaseNumber,
                    ticket.Borne__c,
                    'Telegram a répondu ' + response.getStatusCode() + ' : ' + response.getBody()
                );
            }
        } catch (Exception e) {
            log(CODE_ECHEC_ENVOI, ticket.CaseNumber, ticket.Borne__c, 'Appel à Telegram en échec : ' + e.getMessage());
        }
    }

    @TestVisible
    private static String message(Case ticket) {
        return '⚠️ Panne sur la borne ' +
            ticket.Borne__r.Code_Borne__c +
            '\nStation : ' +
            ticket.Borne__r.Station__r.Name +
            ' (' +
            ticket.Borne__r.Station__r.Code_Station__c +
            ')' +
            '\nCode erreur : ' +
            (ticket.Code_Erreur__c == null ? 'aucun' : ticket.Code_Erreur__c) +
            '\nTicket : ' +
            ticket.CaseNumber +
            '\n' +
            URL.getOrgDomainUrl().toExternalForm() +
            '/' +
            ticket.Id;
    }

    private static void log(String code, String reference, Id borneId, String message) {
        IntegrationLogger.add(
            IntegrationLogger.sortant(
                IntegrationLogger.INTEGRATION_TELEGRAM,
                code,
                reference,
                borneId,
                sansJeton(message)
            )
        );
    }

    /** An error can quote the URL, which holds the bot token. */
    @TestVisible
    private static String sansJeton(String value) {
        return value == null ? null : value.replaceAll('bot[0-9]+(:|%3A)[A-Za-z0-9_-]+', 'bot***');
    }
}
