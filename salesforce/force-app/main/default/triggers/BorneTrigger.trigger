/**
 * Opens a maintenance Case when a borne faults or gets a high risk score
 * (ENSA-25). All the work is in MaintenanceService.
 */
trigger BorneTrigger on Borne__c(after insert, after update) {
    MaintenanceService.openCases(Trigger.new, Trigger.isUpdate ? Trigger.oldMap : null);
}
