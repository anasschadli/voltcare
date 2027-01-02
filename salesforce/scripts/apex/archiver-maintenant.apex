// Runs the archive and purge once, now, without waiting for the schedule (ENSA-38).
//   sf apex run --file scripts/apex/archiver-maintenant.apex
// Then open a station: the archive is in its Files related list.
// Pass true to force plain JSON: new VoltCareArchivageBatch(true)
System.debug('Batch lancé : ' + Database.executeBatch(new VoltCareArchivageBatch(), VoltCareArchivageJob.TAILLE_LOT));
