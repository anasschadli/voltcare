@IsTest
private class MaintenanceServiceTest {
    @TestSetup
    static void createNetwork() {
        Station__c withTech = new Station__c(
            Name = 'Station Marrakech Gueliz',
            Code_Station__c = 'ST-MARRAKECH-01',
            Secteur__c = 'Marrakech Gueliz',
            Technicien__c = UserInfo.getUserId()
        );
        Station__c withoutTech = new Station__c(
            Name = 'Station Rabat Agdal',
            Code_Station__c = 'ST-RABAT-01',
            Secteur__c = 'Rabat Agdal'
        );
        insert as system new List<Station__c>{ withTech, withoutTech };
        insert as system new List<Borne__c>{ newBorne('BORNE-001', withTech.Id), newBorne('BORNE-002', withoutTech.Id) };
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

    private static Borne__c borne(String code) {
        return [
            SELECT Id, Statut__c, Code_Erreur__c, Score_Risque__c, Derniere_Maintenance__c
            FROM Borne__c
            WHERE Code_Borne__c = :code
            WITH SYSTEM_MODE
        ];
    }

    private static List<Case> casesOf(String code) {
        return [
            SELECT Id, Type, Subject, Description, OwnerId, Code_Erreur__c, IsClosed
            FROM Case
            WHERE Borne__r.Code_Borne__c = :code
            WITH SYSTEM_MODE
            ORDER BY CreatedDate, Id
        ];
    }

    private static void fault(String code, String errorCode) {
        Borne__c b = borne(code);
        b.Statut__c = 'Hors service';
        b.Code_Erreur__c = errorCode;
        update as system b;
    }

    private static void score(String code, Decimal value) {
        Borne__c b = borne(code);
        b.Score_Risque__c = value;
        update as system b;
    }

    private static void close(Case ticket) {
        ticket.Status = 'Closed';
        update as system ticket;
    }

    // ---- ENSA-25: creation ----

    @IsTest
    static void aFaultOpensAPanneCase() {
        Test.startTest();
        fault('BORNE-001', 'E02');
        Test.stopTest();

        List<Case> cases = casesOf('BORNE-001');
        System.assertEquals(1, cases.size());
        System.assertEquals('Panne', cases[0].Type);
        System.assertEquals('E02', cases[0].Code_Erreur__c);
        System.assert(cases[0].Subject.contains('BORNE-001'), cases[0].Subject);
        System.assert(cases[0].Description.contains('ST-MARRAKECH-01'), cases[0].Description);
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void aHighScoreOpensARiskCase() {
        Test.startTest();
        score('BORNE-001', 85);
        Test.stopTest();

        List<Case> cases = casesOf('BORNE-001');
        System.assertEquals(1, cases.size());
        System.assertEquals('Risque élevé', cases[0].Type);
        System.assert(cases[0].Description.contains('85'), 'The score at creation is kept');
    }

    @IsTest
    static void aScoreOfSeventyOrLessOpensNothing() {
        Test.startTest();
        score('BORNE-001', 70);
        score('BORNE-002', 12);
        Test.stopTest();

        System.assertEquals(0, [SELECT COUNT() FROM Case WITH SYSTEM_MODE]);
    }

    @IsTest
    static void aBorneInsertedOutOfServiceOpensACase() {
        Station__c station = [SELECT Id FROM Station__c WHERE Code_Station__c = 'ST-RABAT-01' WITH SYSTEM_MODE];
        Borne__c b = newBorne('BORNE-003', station.Id);
        b.Statut__c = 'Hors service';

        Test.startTest();
        insert as system b;
        Test.stopTest();

        System.assertEquals(1, casesOf('BORNE-003').size());
    }

    @IsTest
    static void aFaultAndAHighScoreTogetherGiveOnePanneCase() {
        Borne__c b = borne('BORNE-001');
        b.Statut__c = 'Hors service';
        b.Score_Risque__c = 95;

        Test.startTest();
        update as system b;
        Test.stopTest();

        List<Case> cases = casesOf('BORNE-001');
        System.assertEquals(1, cases.size());
        System.assertEquals('Panne', cases[0].Type);
    }

    // ---- ENSA-26: owner ----

    @IsTest
    static void theCaseGoesToTheStationTechnician() {
        Test.startTest();
        fault('BORNE-001', null);
        Test.stopTest();

        System.assertEquals(UserInfo.getUserId(), casesOf('BORNE-001')[0].OwnerId);
    }

    @IsTest
    static void withoutTechnicianTheCaseGoesToTheQueue() {
        Id queueId = MaintenanceService.maintenanceQueueId();
        System.assertNotEquals(null, queueId, 'The VoltCare_Maintenance queue is deployed with this code');

        Test.startTest();
        fault('BORNE-002', 'E04');
        Test.stopTest();

        System.assertEquals(queueId, casesOf('BORNE-002')[0].OwnerId);
    }

    @IsTest
    static void theManagerCanReassignTheCase() {
        fault('BORNE-002', 'E04');
        Case ticket = casesOf('BORNE-002')[0];

        Test.startTest();
        ticket.OwnerId = UserInfo.getUserId();
        update as system ticket;
        Test.stopTest();

        System.assertEquals(UserInfo.getUserId(), casesOf('BORNE-002')[0].OwnerId);
    }

    // ---- ENSA-27: no duplicates ----

    @IsTest
    static void twoFaultsGiveOneCase() {
        Test.startTest();
        fault('BORNE-001', 'E01');
        Borne__c b = borne('BORNE-001');
        b.Statut__c = 'En charge';
        update as system b;
        fault('BORNE-001', 'E03');
        Test.stopTest();

        System.assertEquals(1, casesOf('BORNE-001').size());
    }

    @IsTest
    static void aHighScoreOnABorneWithAnOpenCaseOpensNothing() {
        fault('BORNE-001', 'E01');

        Test.startTest();
        score('BORNE-001', 90);
        score('BORNE-001', 92);
        Test.stopTest();

        System.assertEquals(1, casesOf('BORNE-001').size());
    }

    @IsTest
    static void aBatchOfTwoHundredFaultEventsGivesOneCasePerBorne() {
        List<Borne_Telemetrie__e> events = new List<Borne_Telemetrie__e>();
        Datetime t0 = Datetime.newInstanceGmt(2027, 1, 2, 10, 0, 0);
        for (Integer i = 0; i < 200; i++) {
            Boolean first = Math.mod(i, 2) == 0;
            events.add(
                new Borne_Telemetrie__e(
                    Type__c = 'STATUT',
                    Message_Id__c = 'msg-' + i,
                    Borne_Code__c = first ? 'BORNE-001' : 'BORNE-002',
                    Station_Code__c = first ? 'ST-MARRAKECH-01' : 'ST-RABAT-01',
                    Horodatage__c = t0.addSeconds(i),
                    Statut__c = 'Hors service',
                    Code_Erreur__c = 'E01'
                )
            );
        }

        Test.startTest();
        EventBus.publish(events);
        Test.stopTest();

        System.assertEquals(2, [SELECT COUNT() FROM Case WITH SYSTEM_MODE]);
    }

    @IsTest
    static void afterTheCaseClosesANewFaultOpensANewCase() {
        fault('BORNE-001', 'E01');
        close(casesOf('BORNE-001')[0]);

        Test.startTest();
        fault('BORNE-001', 'E05');
        Test.stopTest();

        List<Case> cases = casesOf('BORNE-001');
        System.assertEquals(2, cases.size());
        System.assert(cases[0].IsClosed);
        System.assert(!cases[1].IsClosed);
    }

    // ---- ENSA-28: closing ----

    @IsTest
    static void closingTheCasePutsTheBorneBackInService() {
        fault('BORNE-001', 'E02');
        Datetime before = borne('BORNE-001').Derniere_Maintenance__c;

        Test.startTest();
        close(casesOf('BORNE-001')[0]);
        Test.stopTest();

        Borne__c b = borne('BORNE-001');
        System.assertEquals('Disponible', b.Statut__c);
        System.assertEquals(null, b.Code_Erreur__c);
        System.assert(b.Derniere_Maintenance__c > before, 'The last maintenance date moves to the close date');
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void aBorneWithAnotherOpenCaseStaysAsItIs() {
        fault('BORNE-001', 'E02');
        Borne__c b = borne('BORNE-001');
        insert as system new Case(Subject = 'Signalement client', Type = 'Signalement client', Borne__c = b.Id);

        Test.startTest();
        close(casesOf('BORNE-001')[0]);
        Test.stopTest();

        System.assertEquals('Hors service', borne('BORNE-001').Statut__c);
    }

    @IsTest
    static void updatingACaseWithoutClosingItChangesNothing() {
        fault('BORNE-001', 'E02');
        Case ticket = casesOf('BORNE-001')[0];

        Test.startTest();
        ticket.Status = 'Working';
        update as system ticket;
        Test.stopTest();

        System.assertEquals('Hors service', borne('BORNE-001').Statut__c);
    }

    @IsTest
    static void aCaseWithoutBorneClosesNormally() {
        Case ticket = new Case(Subject = 'Sans borne', Type = 'Signalement client');
        insert as system ticket;

        Test.startTest();
        close(ticket);
        Test.stopTest();

        System.assert([SELECT IsClosed FROM Case WHERE Id = :ticket.Id WITH SYSTEM_MODE].IsClosed);
    }

    // ---- Failures: logged, and never block the save ----

    private static Integration_Log__c onlyLog() {
        List<Integration_Log__c> logs = [
            SELECT Sens__c, Integration__c, Code__c, Borne__c, Message__c
            FROM Integration_Log__c
            WITH SYSTEM_MODE
        ];
        System.assertEquals(1, logs.size(), 'One failure, one log row');
        System.assertEquals('Interne', logs[0].Sens__c);
        System.assertEquals('Maintenance', logs[0].Integration__c);
        return logs[0];
    }

    /** A closed Case in memory, with values the database would never hold. */
    private static Case closedCase(Id ticketId, Id borneId, String closedDate) {
        return (Case) JSON.deserialize(
            JSON.serialize(
                new Map<String, Object>{
                    'Id' => ticketId,
                    'Borne__c' => borneId,
                    'IsClosed' => true,
                    'ClosedDate' => closedDate
                }
            ),
            Case.class
        );
    }

    @IsTest
    static void aCaseThatCantBeSavedIsLoggedAndTheFaultIsKept() {
        // A station can't own a Case, so the insert is refused.
        MaintenanceService.queueIdCache = [
            SELECT Id
            FROM Station__c
            WHERE Code_Station__c = 'ST-RABAT-01'
            WITH SYSTEM_MODE
        ].Id;

        Test.startTest();
        fault('BORNE-002', 'E04');
        Test.stopTest();

        System.assertEquals('Hors service', borne('BORNE-002').Statut__c, 'The save goes through');
        System.assertEquals(0, casesOf('BORNE-002').size());
        Integration_Log__c log = onlyLog();
        System.assertEquals('ECHEC_CASE', log.Code__c);
        System.assertEquals(borne('BORNE-002').Id, log.Borne__c);
        System.assert(String.isNotBlank(log.Message__c), 'The reason is kept');
    }

    @IsTest
    static void anErrorWhileOpeningCasesIsLoggedAndTheFaultIsKept() {
        MaintenanceService.simulerEchecCreation = true;

        Test.startTest();
        fault('BORNE-001', 'E01');
        Test.stopTest();

        System.assertEquals('Hors service', borne('BORNE-001').Statut__c, 'The save goes through');
        System.assertEquals(0, casesOf('BORNE-001').size());
        Integration_Log__c log = onlyLog();
        System.assertEquals('ECHEC_CASE', log.Code__c);
        System.assert(log.Message__c.contains('1 borne(s)'), log.Message__c);
        System.assert(log.Message__c.contains('Échec simulé'), log.Message__c);
    }

    @IsTest
    static void aBorneThatCantBeReleasedIsLogged() {
        fault('BORNE-001', 'E02');
        Case ticket = casesOf('BORNE-001')[0];
        Id borneId = borne('BORNE-001').Id;
        // Salesforce refuses dates before 1700, so the borne can't be updated.
        Case closed = closedCase(ticket.Id, borneId, '1600-01-01T00:00:00.000Z');

        Test.startTest();
        MaintenanceService.closeCases(new List<Case>{ closed }, new Map<Id, Case>{ ticket.Id => ticket });
        Test.stopTest();

        System.assertEquals('Hors service', borne('BORNE-001').Statut__c, 'The borne is not released');
        Integration_Log__c log = onlyLog();
        System.assertEquals('ECHEC_CLOTURE', log.Code__c);
        System.assertEquals(borneId, log.Borne__c);
        System.assert(String.isNotBlank(log.Message__c), 'The reason is kept');
    }

    @IsTest
    static void anErrorWhileReleasingBornesIsLogged() {
        fault('BORNE-001', 'E02');
        Case ticket = casesOf('BORNE-001')[0];
        // A station Id where a borne Id is expected makes the release throw.
        Id stationId = [SELECT Id FROM Station__c WHERE Code_Station__c = 'ST-RABAT-01' WITH SYSTEM_MODE].Id;
        Case closed = closedCase(ticket.Id, stationId, '2027-01-02T10:00:00.000Z');

        Test.startTest();
        MaintenanceService.closeCases(new List<Case>{ closed }, new Map<Id, Case>{ ticket.Id => ticket });
        Test.stopTest();

        System.assertEquals('Hors service', borne('BORNE-001').Statut__c);
        Integration_Log__c log = onlyLog();
        System.assertEquals('ECHEC_CLOTURE', log.Code__c);
        System.assert(log.Message__c.startsWith('Bornes non remises en service'), log.Message__c);
    }

    // ---- Helpers ----

    @IsTest
    static void subjectsNameTheBorneAndTheOrigin() {
        Borne__c b = [
            SELECT
                Id,
                Name,
                Code_Borne__c,
                Code_Erreur__c,
                Score_Risque__c,
                Risque_Eleve__c,
                Station__r.Name,
                Station__r.Code_Station__c,
                Station__r.Technicien__c,
                Station__r.Technicien__r.IsActive
            FROM Borne__c
            WHERE Code_Borne__c = 'BORNE-002'
            WITH SYSTEM_MODE
        ];
        b.Code_Erreur__c = 'E04';
        b.Score_Risque__c = 77;

        Case panne = MaintenanceService.buildCase(b, MaintenanceService.TYPE_PANNE, null);
        Case risque = MaintenanceService.buildCase(b, MaintenanceService.TYPE_RISQUE, null);

        System.assertEquals('Panne E04 - BORNE-002', panne.Subject);
        System.assertEquals('Risque élevé (score 77) - BORNE-002', risque.Subject);
        System.assertEquals(null, MaintenanceService.ownerFor(b, null), 'No technician and no queue: default owner');
    }
}
