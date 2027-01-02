/**
 * Schedules the hourly archive and purge (ENSA-38).
 *
 * Run once, after the deploy, from scripts/apex/planifier-archivage.apex:
 * VoltCareArchivageJob.planifier();
 */
public without sharing class VoltCareArchivageJob implements Schedulable {
    public static final String NOM = 'VoltCare - archivage et purge horaire';
    // Every hour at minute 5 (seconds, minutes, hours, day of month, month, day of week).
    public static final String CRON = '0 5 * * * ?';
    // One station per execute(), so each station gets fresh limits.
    public static final Integer TAILLE_LOT = 1;

    public void execute(SchedulableContext context) {
        Database.executeBatch(new VoltCareArchivageBatch(), TAILLE_LOT);
    }

    /** Schedules the job and returns its CronTrigger Id. */
    public static Id planifier() {
        return planifier(NOM);
    }

    /** Tests pass their own name: Salesforce refuses two jobs with the same one. */
    @TestVisible
    private static Id planifier(String nom) {
        return System.schedule(nom, CRON, new VoltCareArchivageJob());
    }
}
