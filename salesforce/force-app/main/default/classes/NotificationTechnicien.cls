/**
 * Tells a technician that a Case is theirs (ENSA-29): a Salesforce
 * notification, on desktop and mobile, that opens the Case, and an email.
 *
 * CaseTrigger calls planifier(). A borne's Case is announced when it is
 * created with a user as owner, and again when it goes to another user. The
 * maintenance queue gets nothing here, and nor does someone who takes a Case
 * themselves. The sending is done by a Queueable job, after the save.
 *
 * A failure never blocks the Case: it is written to Integration_Log__c
 * (integration "Maintenance").
 */
public without sharing class NotificationTechnicien implements Queueable {
    public static final String TYPE_NOTIFICATION = 'VoltCare_Ticket_Affecte';
    public static final String CODE_ECHEC_NOTIFICATION = 'ECHEC_NOTIFICATION';
    public static final String CODE_ECHEC_EMAIL = 'ECHEC_EMAIL';

    @TestVisible
    private static Boolean simulerEchec = false;

    /** What the job would send, for the tests: Apex can't read it back. */
    @TestVisible
    private static List<String> envoisEnTest = new List<String>();

    private final Map<Id, Id> ownerByCase;

    public NotificationTechnicien(Map<Id, Id> ownerByCase) {
        this.ownerByCase = ownerByCase;
    }

    /** After insert or update of Case. oldById is null on insert. */
    public static void planifier(List<Case> cases, Map<Id, Case> oldById) {
        Map<Id, Id> affectations = new Map<Id, Id>();
        for (Case ticket : cases) {
            if (ticket.Borne__c == null || ticket.IsClosed || ticket.OwnerId.getSobjectType() != User.SObjectType) {
                continue;
            }
            Boolean reaffecte =
                oldById != null &&
                oldById.get(ticket.Id).OwnerId != ticket.OwnerId &&
                ticket.OwnerId != UserInfo.getUserId();
            if (oldById == null || reaffecte) {
                affectations.put(ticket.Id, ticket.OwnerId);
            }
        }
        if (affectations.isEmpty()) {
            return;
        }
        // Going over this limit can't be caught, and would undo the Case.
        if (Limits.getQueueableJobs() >= Limits.getLimitQueueableJobs()) {
            log(CODE_ECHEC_NOTIFICATION, null, null, affectations.size() + ' ticket(s) non annoncé(s) : trop de jobs.');
        } else {
            try {
                System.enqueueJob(new NotificationTechnicien(affectations));
            } catch (Exception e) {
                log(CODE_ECHEC_NOTIFICATION, null, null, 'Notifications non planifiées : ' + e.getMessage());
            }
        }
        IntegrationLogger.flush();
    }

    public void execute(QueueableContext context) {
        List<Case> cases = new List<Case>();
        for (Case ticket : [
            SELECT
                Id,
                CaseNumber,
                Subject,
                Type,
                OwnerId,
                Code_Erreur__c,
                Borne__c,
                Borne__r.Code_Borne__c,
                Borne__r.Score_Risque__c,
                Borne__r.Station__r.Name,
                Borne__r.Station__r.Code_Station__c
            FROM Case
            WHERE Id IN :ownerByCase.keySet() AND Owner.IsActive = TRUE
            WITH SYSTEM_MODE
            ORDER BY CaseNumber
        ]) {
            // Reassigned since: the next job tells the new owner.
            if (ticket.OwnerId == ownerByCase.get(ticket.Id)) {
                cases.add(ticket);
            }
        }
        if (!cases.isEmpty()) {
            notifier(cases);
            envoyerEmails(cases);
        }
        IntegrationLogger.flush();
    }

    private static void notifier(List<Case> cases) {
        Id typeId;
        try {
            typeId = [
                SELECT Id
                FROM CustomNotificationType
                WHERE DeveloperName = :TYPE_NOTIFICATION
                WITH SYSTEM_MODE
            ]
            .Id;
        } catch (Exception e) {
            log(CODE_ECHEC_NOTIFICATION, null, null, 'Type de notification introuvable : ' + e.getMessage());
            return;
        }
        for (Case ticket : cases) {
            try {
                echouerSiDemande();
                Messaging.CustomNotification notification = new Messaging.CustomNotification();
                notification.setNotificationTypeId(typeId);
                notification.setTitle(ticket.Subject.left(250));
                notification.setBody(details(ticket).left(750));
                notification.setTargetId(ticket.Id);
                notification.send(new Set<String>{ ticket.OwnerId });
                noter('notification', ticket);
            } catch (Exception e) {
                log(CODE_ECHEC_NOTIFICATION, ticket.CaseNumber, ticket.Borne__c, e.getMessage());
            }
        }
    }

    private static void envoyerEmails(List<Case> cases) {
        List<Messaging.SingleEmailMessage> emails = new List<Messaging.SingleEmailMessage>();
        for (Case ticket : cases) {
            Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
            email.setTargetObjectId(ticket.OwnerId);
            email.setSaveAsActivity(false);
            email.setSenderDisplayName('VoltCare');
            email.setSubject('[VoltCare] ' + ticket.Subject);
            email.setPlainTextBody(
                'Bonjour,\n\nLe ticket ' +
                    ticket.CaseNumber +
                    ' vous est affecté.\n\n' +
                    details(ticket) +
                    '\n\nOuvrir le ticket : ' +
                    URL.getOrgDomainUrl().toExternalForm() +
                    '/' +
                    ticket.Id
            );
            emails.add(email);
        }
        try {
            echouerSiDemande();
            List<Messaging.SendEmailResult> results = Messaging.sendEmail(emails, false);
            for (Integer i = 0; i < results.size(); i++) {
                if (results[i].isSuccess()) {
                    noter('email', cases[i]);
                } else {
                    Messaging.SendEmailError error = results[i].getErrors()[0];
                    log(
                        CODE_ECHEC_EMAIL,
                        cases[i].CaseNumber,
                        cases[i].Borne__c,
                        error.getStatusCode() + ': ' + error.getMessage()
                    );
                }
            }
        } catch (Exception e) {
            log(CODE_ECHEC_EMAIL, null, null, cases.size() + ' e-mail(s) non envoyé(s) : ' + e.getMessage());
        }
    }

    @TestVisible
    private static String details(Case ticket) {
        String origine;
        if (ticket.Type == MaintenanceService.TYPE_RISQUE) {
            Decimal score = ticket.Borne__r.Score_Risque__c;
            origine = 'Risque élevé, score ' + (score == null ? 'inconnu' : String.valueOf(score.intValue()));
        } else {
            origine =
                (ticket.Type == null ? 'Ticket' : ticket.Type) +
                ', code erreur : ' +
                (ticket.Code_Erreur__c == null ? 'aucun' : ticket.Code_Erreur__c);
        }
        return 'Borne : ' +
            ticket.Borne__r.Code_Borne__c +
            '\nStation : ' +
            ticket.Borne__r.Station__r.Name +
            ' (' +
            ticket.Borne__r.Station__r.Code_Station__c +
            ')\nOrigine : ' +
            origine;
    }

    private static void noter(String canal, Case ticket) {
        if (Test.isRunningTest()) {
            envoisEnTest.add(canal + ' ' + ticket.Id + ' ' + ticket.OwnerId);
        }
    }

    private static void echouerSiDemande() {
        if (Test.isRunningTest() && simulerEchec) {
            throw new MaintenanceService.MaintenanceException('Échec simulé de l\'envoi.');
        }
    }

    private static void log(String code, String reference, Id borneId, String message) {
        IntegrationLogger.add(
            IntegrationLogger.interne(IntegrationLogger.INTEGRATION_MAINTENANCE, code, reference, borneId, message)
        );
    }
}
