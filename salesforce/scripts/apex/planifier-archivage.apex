// Schedules the hourly archive and purge (ENSA-38), at minute 5 of every hour.
// Run once after the deploy:
//   sf apex run --file scripts/apex/planifier-archivage.apex
// To see it: Setup > Scheduled Jobs. To stop it: Delete on that page.
System.debug('Job planifié : ' + VoltCareArchivageJob.planifier());
