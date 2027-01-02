/**
 * Writes Integration_Log__c rows for failed integration messages (ENSA-19),
 * and for failed automations inside the org (Sens__c = Interne).
 *
 * Only errors are logged, never successes, to save storage. Callers build rows
 * with entrant() or sortant(), queue them with add(), then call flush() once
 * at the end of their transaction. flush() never throws: a log that can't be
 * saved must not stop the integration it describes.
 *
 * For the AI API callout (ENSA-24), call flush() after the callouts, because
 * Apex refuses a callout after a DML statement in the same transaction.
 */
public without sharing class IntegrationLogger {
    public static final String SENS_ENTRANT = 'Entrant';
    public static final String SENS_SORTANT = 'Sortant';
    public static final String SENS_INTERNE = 'Interne';

    public static final String INTEGRATION_PLATFORM_EVENT = 'Platform Event';
    public static final String INTEGRATION_API_IA = 'API IA';
    public static final String INTEGRATION_TELEGRAM = 'Telegram';
    public static final String INTEGRATION_MAINTENANCE = 'Maintenance';
    public static final String INTEGRATION_ARCHIVAGE = 'Archivage';

    private static final Integer MAX_CODE = 40;
    private static final Integer MAX_REFERENCE = 36;
    private static final Integer MAX_MESSAGE = 32768;

    private static List<Integration_Log__c> pending = new List<Integration_Log__c>();

    /** A row for an incoming message that failed, such as a Borne_Telemetrie__e event. */
    public static Integration_Log__c entrant(
        String integration,
        String code,
        String reference,
        Id borneId,
        String message
    ) {
        return build(SENS_ENTRANT, integration, code, reference, borneId, message);
    }

    /** A row for an outgoing call that failed, such as the AI API or Telegram. */
    public static Integration_Log__c sortant(
        String integration,
        String code,
        String reference,
        Id borneId,
        String message
    ) {
        return build(SENS_SORTANT, integration, code, reference, borneId, message);
    }

    /** A row for an automation inside the org that failed, such as the maintenance Cases. */
    public static Integration_Log__c interne(
        String integration,
        String code,
        String reference,
        Id borneId,
        String message
    ) {
        return build(SENS_INTERNE, integration, code, reference, borneId, message);
    }

    /** Queues a row; nothing is saved until flush(). */
    public static void add(Integration_Log__c log) {
        if (log != null) {
            pending.add(log);
        }
    }

    public static Integer pendingCount() {
        return pending.size();
    }

    /** Saves the queued rows and empties the queue. Returns how many were saved. */
    public static Integer flush() {
        List<Integration_Log__c> toSave = pending;
        pending = new List<Integration_Log__c>();
        return save(toSave);
    }

    /** Saves rows straight away, without the queue. Returns how many were saved. */
    public static Integer save(List<Integration_Log__c> logs) {
        if (logs == null || logs.isEmpty()) {
            return 0;
        }
        Integer saved = 0;
        try {
            for (Database.SaveResult result : Database.insert(logs, false, AccessLevel.SYSTEM_MODE)) {
                if (result.isSuccess()) {
                    saved++;
                } else {
                    System.debug(LoggingLevel.ERROR, 'Integration_Log__c not saved: ' + result.getErrors());
                }
            }
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Integration_Log__c not saved: ' + e.getMessage());
        }
        return saved;
    }

    private static Integration_Log__c build(
        String sens,
        String integration,
        String code,
        String reference,
        Id borneId,
        String message
    ) {
        return new Integration_Log__c(
            Sens__c = sens,
            Integration__c = integration,
            Code__c = cut(code, MAX_CODE),
            Reference__c = cut(reference, MAX_REFERENCE),
            Borne__c = borneId,
            Message__c = cut(message, MAX_MESSAGE)
        );
    }

    @TestVisible
    private static String cut(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.left(maxLength);
    }
}
