/**
 * - New Case: Telegram alert when it is a fault (BF-09). See AlerteTelegram.
 * - New or reassigned Case: notification and email to its technician
 *   (ENSA-29). See NotificationTechnicien.
 * - Closed Case: puts its borne back to "Disponible" (ENSA-28). See
 *   MaintenanceService.
 */
trigger CaseTrigger on Case(after insert, after update) {
    if (Trigger.isInsert) {
        AlerteTelegram.planifier(Trigger.new);
    } else {
        MaintenanceService.closeCases(Trigger.new, Trigger.oldMap);
    }
    NotificationTechnicien.planifier(Trigger.new, Trigger.oldMap);
}
