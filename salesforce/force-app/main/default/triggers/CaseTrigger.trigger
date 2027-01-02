/**
 * Puts a borne back to "Disponible" when its Case closes (ENSA-28).
 * All the work is in MaintenanceService.
 */
trigger CaseTrigger on Case(after update) {
    MaintenanceService.closeCases(Trigger.new, Trigger.oldMap);
}
