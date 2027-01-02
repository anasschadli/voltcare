@IsTest
private class BorneTelemetrieHandlerTest {
    private static final Datetime T0 = Datetime.newInstanceGmt(2027, 1, 2, 10, 0, 0);

    @TestSetup
    static void createNetwork() {
        Station__c marrakech = new Station__c(
            Name = 'Station Marrakech Gueliz',
            Code_Station__c = 'ST-MARRAKECH-01',
            Secteur__c = 'Marrakech Gueliz'
        );
        Station__c rabat = new Station__c(
            Name = 'Station Rabat Agdal',
            Code_Station__c = 'ST-RABAT-01',
            Secteur__c = 'Rabat Agdal'
        );
        insert as system new List<Station__c>{ marrakech, rabat };
        insert as system new List<Borne__c>{ newBorne('BORNE-001', marrakech.Id), newBorne('BORNE-002', rabat.Id) };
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

    // ---- Event builders ----

    private static Borne_Telemetrie__e statut(String borneCode, String value, String code, Datetime at) {
        return new Borne_Telemetrie__e(
            Type__c = 'STATUT',
            Message_Id__c = newId(),
            Borne_Code__c = borneCode,
            Station_Code__c = stationOf(borneCode),
            Horodatage__c = at,
            Statut__c = value,
            Code_Erreur__c = code
        );
    }

    private static Borne_Telemetrie__e mesure(String borneCode, String messageId, String status, String code, Datetime at) {
        return new Borne_Telemetrie__e(
            Type__c = 'MESURE',
            Message_Id__c = messageId,
            Borne_Code__c = borneCode,
            Station_Code__c = stationOf(borneCode),
            Horodatage__c = at,
            Statut__c = status,
            Tension_V__c = 229.5,
            Courant_A__c = 31.2,
            Puissance_kW__c = 7.16,
            Temperature_C__c = 41.3,
            SoC_Pct__c = 55.0,
            Compteur_Energie_kWh__c = 1520.125,
            Duree_Session_Min__c = 35,
            Code_Erreur__c = code,
            Serie_Erreurs__c = code == null ? 0 : 1
        );
    }

    private static Borne_Telemetrie__e session(String kind, String borneCode, String sessionId, Datetime at) {
        Borne_Telemetrie__e event = new Borne_Telemetrie__e(
            Type__c = kind,
            Message_Id__c = newId(),
            Borne_Code__c = borneCode,
            Station_Code__c = stationOf(borneCode),
            Horodatage__c = at,
            Session_Id__c = sessionId,
            Compteur_Energie_kWh__c = 1520.125
        );
        if (kind == 'SESSION_FIN') {
            event.Energie_Session_kWh__c = 12.5;
            event.Duree_Session_Min__c = 90;
        }
        return event;
    }

    private static String stationOf(String borneCode) {
        return borneCode == 'BORNE-002' ? 'ST-RABAT-01' : 'ST-MARRAKECH-01';
    }

    private static Integer counter = 0;

    private static String newId() {
        counter++;
        return 'msg-' + String.valueOf(counter).leftPad(6, '0');
    }

    private static void publish(List<Borne_Telemetrie__e> events) {
        for (Database.SaveResult result : EventBus.publish(events)) {
            System.assert(result.isSuccess(), 'Publish failed: ' + result.getErrors());
        }
        Test.getEventBus().deliver();
    }

    private static Borne__c reload(String code) {
        return [
            SELECT
                Statut__c,
                Code_Erreur__c,
                Derniere_Panne__c,
                Derniere_Erreur__c,
                Dernier_Avertissement__c,
                Nb_Sessions_Total__c
            FROM Borne__c
            WHERE Code_Borne__c = :code
            WITH SYSTEM_MODE
        ];
    }

    private static List<String> logCodes() {
        List<String> codes = new List<String>();
        for (Integration_Log__c log : [SELECT Code__c FROM Integration_Log__c WITH SYSTEM_MODE ORDER BY Code__c]) {
            codes.add(log.Code__c);
        }
        return codes;
    }

    // ---- STATUT ----

    @IsTest
    static void statutChangesTheBorneStatusAndFaultDate() {
        Test.startTest();
        publish(new List<Borne_Telemetrie__e>{ statut('BORNE-001', 'Hors service', 'E02', T0) });
        Borne__c afterFault = reload('BORNE-001');
        publish(new List<Borne_Telemetrie__e>{ statut('BORNE-001', 'Disponible', null, T0.addMinutes(30)) });
        Test.stopTest();

        System.assertEquals('Hors service', afterFault.Statut__c);
        System.assertEquals('E02', afterFault.Code_Erreur__c);
        System.assertEquals(T0, afterFault.Derniere_Panne__c);

        Borne__c repaired = reload('BORNE-001');
        System.assertEquals('Disponible', repaired.Statut__c);
        System.assertEquals(null, repaired.Code_Erreur__c, 'A status without error code clears it');
        System.assertEquals(T0, repaired.Derniere_Panne__c, 'The last fault date stays');
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void eventsOfOneBatchApplyInTimeOrder() {
        Test.startTest();
        // Published newest first: the handler must still end on the newest status.
        publish(
            new List<Borne_Telemetrie__e>{
                statut('BORNE-001', 'Disponible', null, T0.addMinutes(5)),
                statut('BORNE-001', 'hors service', 'e04', T0)
            }
        );
        Test.stopTest();

        Borne__c borne = reload('BORNE-001');
        System.assertEquals('Disponible', borne.Statut__c);
        System.assertEquals(null, borne.Code_Erreur__c);
        System.assertEquals(T0, borne.Derniere_Panne__c);
    }

    // ---- MESURE ----

    @IsTest
    static void aDuplicateMesureIsStoredOnce() {
        Test.startTest();
        publish(
            new List<Borne_Telemetrie__e>{
                mesure('BORNE-001', 'uuid-1', 'En charge', null, T0),
                mesure('BORNE-001', 'uuid-1', 'En charge', null, T0)
            }
        );
        publish(new List<Borne_Telemetrie__e>{ mesure('BORNE-001', 'UUID-1', 'En charge', null, T0) });
        Test.stopTest();

        List<Mesure_Borne__c> rows = [
            SELECT Message_Id__c, Statut__c, Tension_V__c, Compteur_Energie_kWh__c, Serie_Erreurs__c, Borne__r.Code_Borne__c
            FROM Mesure_Borne__c
            WITH SYSTEM_MODE
        ];
        System.assertEquals(1, rows.size());
        System.assertEquals('uuid-1', rows[0].Message_Id__c);
        System.assertEquals('En charge', rows[0].Statut__c);
        System.assertEquals(229.5, rows[0].Tension_V__c);
        System.assertEquals(1520.125, rows[0].Compteur_Energie_kWh__c);
        System.assertEquals('BORNE-001', rows[0].Borne__r.Code_Borne__c);
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void mesuresMoveTheErrorWarningAndFaultDates() {
        Test.startTest();
        publish(
            new List<Borne_Telemetrie__e>{
                mesure('BORNE-001', 'uuid-1', 'En charge', 'E01', T0),
                mesure('BORNE-001', 'uuid-2', 'Hors service', 'E01', T0.addMinutes(15)),
                mesure('BORNE-002', 'uuid-3', 'Disponible', null, T0)
            }
        );
        Test.stopTest();

        Borne__c faulty = reload('BORNE-001');
        System.assertEquals('E01', faulty.Code_Erreur__c);
        System.assertEquals(T0.addMinutes(15), faulty.Derniere_Erreur__c, 'Every error reading counts, fault included');
        System.assertEquals(T0, faulty.Dernier_Avertissement__c, 'Warning = error while not faulted');
        System.assertEquals(T0.addMinutes(15), faulty.Derniere_Panne__c);
        System.assertEquals('Disponible', faulty.Statut__c, 'Only STATUT messages change the status');

        Borne__c healthy = reload('BORNE-002');
        System.assertEquals(null, healthy.Derniere_Erreur__c);
        System.assertEquals(null, healthy.Dernier_Avertissement__c);
        System.assertEquals(null, healthy.Derniere_Panne__c);
        System.assertEquals(3, [SELECT COUNT() FROM Mesure_Borne__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void anOlderReadingNeverMovesADateBack() {
        Test.startTest();
        publish(new List<Borne_Telemetrie__e>{ mesure('BORNE-001', 'uuid-1', 'En charge', 'E03', T0) });
        publish(new List<Borne_Telemetrie__e>{ mesure('BORNE-001', 'uuid-2', 'En charge', 'E03', T0.addHours(-2)) });
        Test.stopTest();

        System.assertEquals(T0, reload('BORNE-001').Derniere_Erreur__c);
    }

    @IsTest
    static void twoHundredMesuresFitInOneBatch() {
        List<Borne_Telemetrie__e> events = new List<Borne_Telemetrie__e>();
        for (Integer i = 0; i < 200; i++) {
            String code = Math.mod(i, 2) == 0 ? 'BORNE-001' : 'BORNE-002';
            events.add(mesure(code, 'bulk-' + i, 'En charge', null, T0.addMinutes(i)));
        }

        Test.startTest();
        publish(events);
        Test.stopTest();

        System.assertEquals(200, [SELECT COUNT() FROM Mesure_Borne__c WITH SYSTEM_MODE]);
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    // ---- SESSION_DEBUT / SESSION_FIN ----

    @IsTest
    static void aSessionIsCreatedOnceThenCompleted() {
        Test.startTest();
        publish(new List<Borne_Telemetrie__e>{ session('SESSION_DEBUT', 'BORNE-001', 'BORNE-001-20270102T1000', T0) });
        // Duplicate delivery of the start: no second session, no second count.
        publish(new List<Borne_Telemetrie__e>{ session('SESSION_DEBUT', 'BORNE-001', 'BORNE-001-20270102T1000', T0) });
        publish(
            new List<Borne_Telemetrie__e>{
                session('SESSION_FIN', 'BORNE-001', 'BORNE-001-20270102T1000', T0.addMinutes(90))
            }
        );
        Test.stopTest();

        Session_Recharge__c row = [
            SELECT Debut__c, Fin__c, Energie_kWh__c, Duree_Min__c, Borne__r.Code_Borne__c
            FROM Session_Recharge__c
            WITH SYSTEM_MODE
        ];
        System.assertEquals(T0, row.Debut__c);
        System.assertEquals(T0.addMinutes(90), row.Fin__c);
        System.assertEquals(12.5, row.Energie_kWh__c);
        System.assertEquals(90, row.Duree_Min__c.intValue());
        System.assertEquals('BORNE-001', row.Borne__r.Code_Borne__c);
        System.assertEquals(1, reload('BORNE-001').Nb_Sessions_Total__c.intValue());
    }

    @IsTest
    static void anEndBeforeItsStartStillMakesOneSession() {
        Test.startTest();
        publish(new List<Borne_Telemetrie__e>{ session('SESSION_FIN', 'BORNE-002', 'S-1', T0.addMinutes(90)) });
        Session_Recharge__c fromEnd = [SELECT Debut__c, Fin__c FROM Session_Recharge__c WITH SYSTEM_MODE];
        publish(new List<Borne_Telemetrie__e>{ session('SESSION_DEBUT', 'BORNE-002', 'S-1', T0.addMinutes(1)) });
        Test.stopTest();

        System.assertEquals(T0, fromEnd.Debut__c, 'Start = end minus the 90 min duration');
        System.assertEquals(T0.addMinutes(90), fromEnd.Fin__c);

        Session_Recharge__c row = [SELECT Debut__c, Fin__c FROM Session_Recharge__c WITH SYSTEM_MODE];
        System.assertEquals(T0.addMinutes(1), row.Debut__c, 'The real start replaces the estimate');
        System.assertEquals(T0.addMinutes(90), row.Fin__c);
        System.assertEquals(1, reload('BORNE-002').Nb_Sessions_Total__c.intValue());
    }

    @IsTest
    static void startAndEndInOneBatchMakeOneSession() {
        Test.startTest();
        publish(
            new List<Borne_Telemetrie__e>{
                session('SESSION_FIN', 'BORNE-001', 'S-2', T0.addMinutes(90)),
                session('SESSION_DEBUT', 'BORNE-001', 'S-2', T0)
            }
        );
        Test.stopTest();

        Session_Recharge__c row = [SELECT Debut__c, Fin__c FROM Session_Recharge__c WITH SYSTEM_MODE];
        System.assertEquals(T0, row.Debut__c);
        System.assertEquals(T0.addMinutes(90), row.Fin__c);
        System.assertEquals(1, reload('BORNE-001').Nb_Sessions_Total__c.intValue());
    }

    // ---- Errors ----

    @IsTest
    static void badEventsAreLoggedAndTheOthersStillProcessed() {
        Borne_Telemetrie__e unknownType = statut('BORNE-001', 'Disponible', null, T0);
        unknownType.Type__c = 'PING';
        Borne_Telemetrie__e unknownBorne = statut('BORNE-999', 'Disponible', null, T0);
        Borne_Telemetrie__e noBorne = statut('BORNE-001', 'Disponible', null, T0);
        noBorne.Borne_Code__c = null;
        Borne_Telemetrie__e wrongStation = statut('BORNE-001', 'Disponible', null, T0);
        wrongStation.Station_Code__c = 'ST-RABAT-01';
        Borne_Telemetrie__e missingValue = mesure('BORNE-001', 'uuid-9', 'En charge', null, T0);
        missingValue.Tension_V__c = null;
        Borne_Telemetrie__e badStatut = statut('BORNE-001', 'En panne', null, T0);
        Borne_Telemetrie__e badCode = statut('BORNE-001', 'Hors service', 'E99', T0);
        Borne_Telemetrie__e noTime = statut('BORNE-001', 'Disponible', null, null);
        Borne_Telemetrie__e noSessionId = session('SESSION_DEBUT', 'BORNE-001', null, T0);
        Borne_Telemetrie__e good = mesure('BORNE-002', 'uuid-10', 'En charge', null, T0);

        Test.startTest();
        publish(
            new List<Borne_Telemetrie__e>{
                unknownType,
                unknownBorne,
                noBorne,
                wrongStation,
                missingValue,
                badStatut,
                badCode,
                noTime,
                noSessionId,
                good
            }
        );
        Test.stopTest();

        System.assertEquals(1, [SELECT COUNT() FROM Mesure_Borne__c WITH SYSTEM_MODE], 'The good event still goes through');
        System.assertEquals(
            new List<String>{
                'BORNE_INCONNUE',
                'CHAMP_MANQUANT',
                'CHAMP_MANQUANT',
                'CHAMP_MANQUANT',
                'CHAMP_MANQUANT',
                'STATION_INCOHERENTE',
                'TYPE_INCONNU',
                'VALEUR_INVALIDE',
                'VALEUR_INVALIDE'
            },
            logCodes()
        );

        Integration_Log__c missingLog = [
            SELECT Sens__c, Integration__c, Reference__c, Borne__c, Message__c
            FROM Integration_Log__c
            WHERE Reference__c = 'uuid-9'
            WITH SYSTEM_MODE
        ];
        System.assertEquals('Entrant', missingLog.Sens__c);
        System.assertEquals('Platform Event', missingLog.Integration__c);
        System.assertEquals([SELECT Id FROM Borne__c WHERE Code_Borne__c = 'BORNE-001' WITH SYSTEM_MODE].Id, missingLog.Borne__c);
        System.assert(missingLog.Message__c.contains('Tension_V__c'), missingLog.Message__c);

        Borne__c untouched = reload('BORNE-001');
        System.assertEquals('Disponible', untouched.Statut__c);
        System.assertEquals(null, untouched.Code_Erreur__c);
    }

    @IsTest
    static void aRecordThatFailsToSaveIsLogged() {
        // Called directly, without publishing, to send values the objects refuse.
        Borne_Telemetrie__e tooHigh = mesure('BORNE-001', 'uuid-11', 'En charge', null, T0);
        tooHigh.Tension_V__c = 123456;
        Borne_Telemetrie__e badEnergy = session('SESSION_FIN', 'BORNE-001', 'S-3', T0);
        badEnergy.Energie_Session_kWh__c = 123456789;
        Borne_Telemetrie__e good = mesure('BORNE-002', 'uuid-12', 'En charge', null, T0);

        Test.startTest();
        BorneTelemetrieHandler.handle(new List<Borne_Telemetrie__e>{ tooHigh, badEnergy, good });
        Test.stopTest();

        System.assertEquals(1, [SELECT COUNT() FROM Mesure_Borne__c WITH SYSTEM_MODE]);
        System.assertEquals(0, [SELECT COUNT() FROM Session_Recharge__c WITH SYSTEM_MODE]);
        System.assertEquals(new List<String>{ 'ECHEC_MESURE', 'ECHEC_SESSION' }, logCodes());
        System.assertEquals(0, reload('BORNE-001').Nb_Sessions_Total__c.intValue());
    }

    @IsTest
    static void anEmptyBatchDoesNothing() {
        BorneTelemetrieHandler.handle(null);
        BorneTelemetrieHandler.handle(new List<Borne_Telemetrie__e>());
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void valuesAreNormalized() {
        System.assertEquals('MESURE', BorneTelemetrieHandler.normalizeType(' mesure '));
        System.assertEquals(null, BorneTelemetrieHandler.normalizeType(null));
        System.assertEquals('Hors service', BorneTelemetrieHandler.normalizeStatut('HORS SERVICE'));
        System.assertEquals(null, BorneTelemetrieHandler.normalizeStatut('En panne'));
        System.assertEquals('E04', BorneTelemetrieHandler.normalizeCode(' e04'));
        System.assertEquals(null, BorneTelemetrieHandler.normalizeCode(' '));
    }
}
