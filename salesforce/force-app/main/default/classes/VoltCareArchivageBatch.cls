/**
 * Hourly archive and purge of old rows (ENSA-38), one station per execute().
 *
 * For each station:
 * 1. Reads the Mesure_Borne__c older than 24 h, except the 97 latest of each
 *    borne (the window the AI API needs, ENSA-24), and the Session_Recharge__c
 *    that ended more than 2 days ago.
 * 2. Writes them as one JSON document, zipped when VoltCareArchiveurZip is
 *    there and works, else plain JSON, in a Salesforce File linked to the
 *    station (ContentVersion.FirstPublishLocationId).
 * 3. Deletes the rows and empties them from the Recycle Bin, in the same
 *    transaction. If the file can't be saved, nothing is deleted and an
 *    Integration_Log__c row is written (integration "Archivage").
 *
 * At most 4,000 readings and 500 sessions per station per run, to stay under
 * the 10,000 DML rows of a transaction (delete + Recycle Bin count twice).
 * A bigger backlog clears over the next runs.
 *
 * Started every hour by VoltCareArchivageJob. To run it once by hand:
 * Database.executeBatch(new VoltCareArchivageBatch(), 1);
 */
public without sharing class VoltCareArchivageBatch implements Database.Batchable<SObject> {
    public static final Integer RETENTION_MESURES_HEURES = 24;
    public static final Integer RETENTION_SESSIONS_JOURS = 2;
    // Keep in step with "LIMIT 97" in the query below (SOQL won't bind a variable there).
    public static final Integer FENETRE_IA = 97;
    public static final Integer MAX_MESURES = 4000;
    public static final Integer MAX_SESSIONS = 500;

    public static final String CLASSE_ZIP = 'VoltCareArchiveurZip';
    public static final String CODE_ECHEC_ARCHIVE = 'ECHEC_ARCHIVE';
    public static final Integer FORMAT_ARCHIVE = 1;

    @TestVisible
    private static Boolean simulerEchecFichier = false;

    private final Boolean forcerJson;
    private final Datetime maintenant;

    public VoltCareArchivageBatch() {
        this(false);
    }

    /** forcerJson = true writes plain JSON even when the zip class works. */
    public VoltCareArchivageBatch(Boolean forcerJson) {
        this.forcerJson = forcerJson == true;
        this.maintenant = Datetime.now();
    }

    public Database.QueryLocator start(Database.BatchableContext context) {
        return Database.getQueryLocator([SELECT Id, Name, Code_Station__c FROM Station__c WITH SYSTEM_MODE ORDER BY Code_Station__c]);
    }

    public void execute(Database.BatchableContext context, List<Station__c> stations) {
        for (Station__c station : stations) {
            try {
                archiver(station);
            } catch (Exception e) {
                log(station, 'Archivage non fait : ' + e.getMessage() + '\n' + e.getStackTraceString());
            }
        }
        IntegrationLogger.flush();
    }

    public void finish(Database.BatchableContext context) {
        // Nothing to do: each station's result is in its files or in Integration_Log__c.
    }

    // ---- One station ----

    @TestVisible
    private void archiver(Station__c station) {
        Datetime limiteMesures = maintenant.addHours(-RETENTION_MESURES_HEURES);
        Datetime limiteSessions = maintenant.addDays(-RETENTION_SESSIONS_JOURS);

        Set<Id> fenetre = new Set<Id>();
        for (Borne__c borne : [
            SELECT Id, (SELECT Id FROM Mesures__r ORDER BY Horodatage__c DESC LIMIT 97)
            FROM Borne__c
            WHERE Station__c = :station.Id
            WITH SYSTEM_MODE
        ]) {
            for (Mesure_Borne__c mesure : borne.Mesures__r) {
                fenetre.add(mesure.Id);
            }
        }

        List<Mesure_Borne__c> mesures = [
            SELECT
                Id,
                Borne__r.Code_Borne__c,
                Message_Id__c,
                Horodatage__c,
                Statut__c,
                Tension_V__c,
                Courant_A__c,
                Puissance_kW__c,
                Temperature_C__c,
                SoC_Pct__c,
                Compteur_Energie_kWh__c,
                Duree_Session_Min__c,
                Code_Erreur__c,
                Serie_Erreurs__c
            FROM Mesure_Borne__c
            WHERE Borne__r.Station__c = :station.Id AND Horodatage__c < :limiteMesures AND Id NOT IN :fenetre
            WITH SYSTEM_MODE
            ORDER BY Horodatage__c
            LIMIT :MAX_MESURES
        ];
        List<Session_Recharge__c> sessions = [
            SELECT Id, Borne__r.Code_Borne__c, Session_Id__c, Debut__c, Fin__c, Energie_kWh__c, Duree_Min__c
            FROM Session_Recharge__c
            WHERE Borne__r.Station__c = :station.Id AND Fin__c != NULL AND Fin__c < :limiteSessions
            WITH SYSTEM_MODE
            ORDER BY Fin__c
            LIMIT :MAX_SESSIONS
        ];
        if (mesures.isEmpty() && sessions.isEmpty()) {
            return;
        }

        String nom = 'archive_' + station.Code_Station__c + '_' + maintenant.format('yyyy-MM-dd_HH') + 'h';
        String contenu = toJson(station, limiteMesures, limiteSessions, mesures, sessions);

        VoltCareArchiveur archiveur = archiveur(forcerJson);
        Blob data;
        try {
            data = archiveur.compresser(nom + '.json', contenu);
        } catch (Exception e) {
            // The zip class exists but fails at run time: fall back to plain JSON.
            archiveur = new VoltCareArchiveurJson();
            data = archiveur.compresser(nom + '.json', contenu);
        }

        List<SObject> lignes = new List<SObject>();
        lignes.addAll(mesures);
        lignes.addAll(sessions);

        Savepoint avant = Database.setSavepoint();
        try {
            if (Test.isRunningTest() && simulerEchecFichier) {
                throw new ArchivageException('Échec simulé de l\'enregistrement du fichier.');
            }
            insert as system new ContentVersion(
                Title = nom,
                PathOnClient = nom + archiveur.extension(),
                VersionData = data,
                FirstPublishLocationId = station.Id,
                Description = (
                    mesures.size() +
                    ' mesures avant ' +
                    limiteMesures.formatGmt('yyyy-MM-dd HH:mm') +
                    ' UTC, ' +
                    sessions.size() +
                    ' sessions terminées avant ' +
                    limiteSessions.formatGmt('yyyy-MM-dd HH:mm') +
                    ' UTC.'
                ).left(1000)
            );
            delete as system lignes;
            Database.emptyRecycleBin(lignes);
        } catch (Exception e) {
            Database.rollback(avant);
            log(
                station,
                'Fichier ' +
                    nom +
                    archiveur.extension() +
                    ' non enregistré, rien n\'a été supprimé (' +
                    mesures.size() +
                    ' mesures, ' +
                    sessions.size() +
                    ' sessions) : ' +
                    e.getMessage()
            );
        }
    }

    @TestVisible
    private static String toJson(
        Station__c station,
        Datetime limiteMesures,
        Datetime limiteSessions,
        List<Mesure_Borne__c> mesures,
        List<Session_Recharge__c> sessions
    ) {
        List<Object> lignesMesures = new List<Object>();
        for (Mesure_Borne__c m : mesures) {
            lignesMesures.add(new Map<String, Object>{
                'borne' => m.Borne__r.Code_Borne__c,
                'message_id' => m.Message_Id__c,
                'horodatage' => m.Horodatage__c,
                'statut' => m.Statut__c,
                'tension_v' => m.Tension_V__c,
                'courant_a' => m.Courant_A__c,
                'puissance_kw' => m.Puissance_kW__c,
                'temperature_c' => m.Temperature_C__c,
                'soc_pct' => m.SoC_Pct__c,
                'compteur_energie_kwh' => m.Compteur_Energie_kWh__c,
                'duree_session_min' => m.Duree_Session_Min__c,
                'code_erreur' => m.Code_Erreur__c,
                'serie_erreurs' => m.Serie_Erreurs__c
            });
        }
        List<Object> lignesSessions = new List<Object>();
        for (Session_Recharge__c s : sessions) {
            lignesSessions.add(new Map<String, Object>{
                'borne' => s.Borne__r.Code_Borne__c,
                'session_id' => s.Session_Id__c,
                'debut' => s.Debut__c,
                'fin' => s.Fin__c,
                'energie_kwh' => s.Energie_kWh__c,
                'duree_min' => s.Duree_Min__c
            });
        }
        return JSON.serialize(new Map<String, Object>{
            'format' => FORMAT_ARCHIVE,
            'station' => station.Code_Station__c,
            'genere_le' => Datetime.now(),
            'mesures_avant' => limiteMesures,
            'sessions_avant' => limiteSessions,
            'mesures' => lignesMesures,
            'sessions' => lignesSessions
        });
    }

    // ---- Zip or JSON ----

    /** The zip version when its class exists in the org, else plain JSON. */
    @TestVisible
    private static VoltCareArchiveur archiveur(Boolean forcerJson) {
        if (forcerJson != true) {
            Type zip = Type.forName(CLASSE_ZIP);
            if (zip != null) {
                try {
                    return (VoltCareArchiveur) zip.newInstance();
                } catch (Exception e) {
                    System.debug(LoggingLevel.WARN, CLASSE_ZIP + ' unusable: ' + e.getMessage());
                }
            }
        }
        return new VoltCareArchiveurJson();
    }

    /** The reader for an archive file, from its name (PathOnClient). */
    public static VoltCareArchiveur archiveurPourFichier(String nomFichier) {
        if (nomFichier != null && nomFichier.endsWith('.zip')) {
            return archiveur(false);
        }
        return new VoltCareArchiveurJson();
    }

    private static void log(Station__c station, String message) {
        IntegrationLogger.add(
            IntegrationLogger.interne(
                IntegrationLogger.INTEGRATION_ARCHIVAGE,
                CODE_ECHEC_ARCHIVE,
                station.Code_Station__c,
                null,
                message
            )
        );
    }

    public class ArchivageException extends Exception {}
}
