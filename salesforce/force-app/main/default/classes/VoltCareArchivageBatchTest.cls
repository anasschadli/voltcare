@IsTest
private class VoltCareArchivageBatchTest {
    @TestSetup
    static void createNetwork() {
        Station__c station = new Station__c(
            Name = 'Station Marrakech Gueliz',
            Code_Station__c = 'ST-MARRAKECH-01',
            Secteur__c = 'Marrakech Gueliz'
        );
        insert as system station;
        Borne__c active = newBorne('BORNE-001', station.Id);
        Borne__c quiet = newBorne('BORNE-002', station.Id);
        insert as system new List<Borne__c>{ active, quiet };

        Datetime now = Datetime.now();
        List<Mesure_Borne__c> mesures = new List<Mesure_Borne__c>();
        // BORNE-001: one reading every 15 minutes for 30 hours, so 23 are outside the 97-reading window.
        for (Integer k = 0; k < 120; k++) {
            mesures.add(newMesure(active.Id, 'A-' + k, now.addMinutes(-15 * k)));
        }
        // BORNE-002: 5 readings, all 2 days old. They are the borne's whole window, so they stay.
        for (Integer k = 0; k < 5; k++) {
            mesures.add(newMesure(quiet.Id, 'B-' + k, now.addDays(-2).addMinutes(-15 * k)));
        }
        insert as system mesures;

        insert as system new List<Session_Recharge__c>{
            new Session_Recharge__c(
                Session_Id__c = 'S-OLD',
                Borne__c = active.Id,
                Debut__c = now.addDays(-3).addHours(-1),
                Fin__c = now.addDays(-3),
                Energie_kWh__c = 12.5
            ),
            new Session_Recharge__c(
                Session_Id__c = 'S-RECENT',
                Borne__c = active.Id,
                Debut__c = now.addDays(-1).addHours(-1),
                Fin__c = now.addDays(-1)
            ),
            new Session_Recharge__c(Session_Id__c = 'S-OPEN', Borne__c = quiet.Id, Debut__c = now.addDays(-3))
        };
    }

    private static Borne__c newBorne(String code, Id stationId) {
        return new Borne__c(
            Name = code,
            Code_Borne__c = code,
            Station__c = stationId,
            Statut__c = 'Disponible',
            Date_Installation__c = Date.newInstance(2024, 3, 1),
            Derniere_Maintenance__c = Datetime.newInstanceGmt(2026, 12, 1, 8, 0, 0),
            Nb_Sessions_Total__c = 0,
            Puissance_Nominale_kW__c = 22
        );
    }

    private static Mesure_Borne__c newMesure(Id borneId, String messageId, Datetime at) {
        return new Mesure_Borne__c(
            Borne__c = borneId,
            Message_Id__c = messageId,
            Horodatage__c = at,
            Statut__c = 'Disponible',
            Tension_V__c = 229.5,
            Courant_A__c = 0,
            Puissance_kW__c = 0,
            Temperature_C__c = 31.2,
            SoC_Pct__c = 0,
            Compteur_Energie_kWh__c = 1520.125,
            Duree_Session_Min__c = 0,
            Serie_Erreurs__c = 0
        );
    }

    private static Integer mesuresOf(String code) {
        return [SELECT COUNT() FROM Mesure_Borne__c WHERE Borne__r.Code_Borne__c = :code WITH SYSTEM_MODE];
    }

    private static Station__c station() {
        return [SELECT Id, Name, Code_Station__c FROM Station__c WITH SYSTEM_MODE LIMIT 1];
    }

    private static List<ContentVersion> archives() {
        Id stationId = station().Id;
        Set<Id> documentIds = new Set<Id>();
        for (ContentDocumentLink link : [
            SELECT ContentDocumentId
            FROM ContentDocumentLink
            WHERE LinkedEntityId = :stationId
            WITH SYSTEM_MODE
        ]) {
            documentIds.add(link.ContentDocumentId);
        }
        return [
            SELECT Title, PathOnClient, VersionData, Description
            FROM ContentVersion
            WHERE ContentDocumentId IN :documentIds AND IsLatest = TRUE
            WITH SYSTEM_MODE
        ];
    }

    private static Map<String, Object> read(ContentVersion file) {
        String json = VoltCareArchivageBatch.archiveurPourFichier(file.PathOnClient).lire(file.VersionData);
        return (Map<String, Object>) System.JSON.deserializeUntyped(json);
    }

    @IsTest
    static void oldRowsGoToAFileOnTheStationAndAreDeleted() {
        Test.startTest();
        Database.executeBatch(new VoltCareArchivageBatch(), 1);
        Test.stopTest();

        System.assertEquals(97, mesuresOf('BORNE-001'), 'The AI window stays');
        System.assertEquals(5, mesuresOf('BORNE-002'), 'A borne keeps its last 97 readings, however old');
        Set<String> kept = new Set<String>();
        for (Session_Recharge__c s : [SELECT Session_Id__c FROM Session_Recharge__c WITH SYSTEM_MODE]) {
            kept.add(s.Session_Id__c);
        }
        System.assertEquals(new Set<String>{ 'S-RECENT', 'S-OPEN' }, kept, 'Only the session ended 3 days ago goes');

        List<ContentVersion> files = archives();
        System.assertEquals(1, files.size());
        System.assert(files[0].Title.startsWith('archive_ST-MARRAKECH-01_'), files[0].Title);
        System.assert(
            files[0].PathOnClient.endsWith('.zip') || files[0].PathOnClient.endsWith('.json'),
            files[0].PathOnClient
        );

        Map<String, Object> archive = read(files[0]);
        System.assertEquals('ST-MARRAKECH-01', archive.get('station'));
        List<Object> mesures = (List<Object>) archive.get('mesures');
        List<Object> sessions = (List<Object>) archive.get('sessions');
        System.assertEquals(23, mesures.size());
        System.assertEquals(1, sessions.size());
        Map<String, Object> session = (Map<String, Object>) sessions[0];
        System.assertEquals('S-OLD', session.get('session_id'));
        System.assertEquals('BORNE-001', session.get('borne'));
        Map<String, Object> mesure = (Map<String, Object>) mesures[0];
        System.assertEquals('BORNE-001', mesure.get('borne'));
        System.assertEquals(229.5, (Decimal) mesure.get('tension_v'));
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void forcedJsonWritesAPlainJsonFile() {
        Test.startTest();
        Database.executeBatch(new VoltCareArchivageBatch(true), 1);
        Test.stopTest();

        List<ContentVersion> files = archives();
        System.assertEquals(1, files.size());
        System.assert(files[0].PathOnClient.endsWith('.json'), files[0].PathOnClient);
        System.assertEquals(23, ((List<Object>) read(files[0]).get('mesures')).size());
    }

    @IsTest
    static void aSecondRunFindsNothingAndWritesNoFile() {
        Station__c s = station();
        new VoltCareArchivageBatch().archiver(s);

        Test.startTest();
        new VoltCareArchivageBatch().archiver(s);
        Test.stopTest();

        System.assertEquals(1, archives().size());
        System.assertEquals(97, mesuresOf('BORNE-001'));
    }

    @IsTest
    static void whenTheFileFailsNothingIsDeleted() {
        VoltCareArchivageBatch.simulerEchecFichier = true;

        Test.startTest();
        new VoltCareArchivageBatch().execute(null, new List<Station__c>{ station() });
        Test.stopTest();

        System.assertEquals(120, mesuresOf('BORNE-001'));
        System.assertEquals(3, [SELECT COUNT() FROM Session_Recharge__c WITH SYSTEM_MODE]);
        System.assertEquals(0, archives().size());
        Integration_Log__c log = [SELECT Sens__c, Integration__c, Code__c, Reference__c FROM Integration_Log__c WITH SYSTEM_MODE];
        System.assertEquals('Interne', log.Sens__c);
        System.assertEquals('Archivage', log.Integration__c);
        System.assertEquals(VoltCareArchivageBatch.CODE_ECHEC_ARCHIVE, log.Code__c);
        System.assertEquals('ST-MARRAKECH-01', log.Reference__c);
    }

    @IsTest
    static void theJobIsScheduledEveryHour() {
        // Not the real name: the job may already be scheduled in the org.
        String nom = VoltCareArchivageJob.NOM + ' (test)';

        Test.startTest();
        Id jobId = VoltCareArchivageJob.planifier(nom);
        Test.stopTest();

        CronTrigger scheduled = [SELECT CronExpression, CronJobDetail.Name FROM CronTrigger WHERE Id = :jobId WITH SYSTEM_MODE];
        System.assertEquals(VoltCareArchivageJob.CRON, scheduled.CronExpression);
        System.assertEquals(nom, scheduled.CronJobDetail.Name);
    }

    @IsTest
    static void theJobStartsTheBatch() {
        Test.startTest();
        new VoltCareArchivageJob().execute(null);
        Test.stopTest();

        System.assertEquals(97, mesuresOf('BORNE-001'), 'The batch ran');
    }

    @IsTest
    static void theJsonFallbackReadsBackItsOwnText() {
        VoltCareArchiveur json = new VoltCareArchiveurJson();
        System.assertEquals('.json', json.extension());
        System.assertEquals('{"a":1}', json.lire(json.compresser('x.json', '{"a":1}')));
        System.assertEquals(null, json.lire(null));
        System.assert(VoltCareArchivageBatch.archiveurPourFichier('x.json') instanceof VoltCareArchiveurJson);
    }
}
