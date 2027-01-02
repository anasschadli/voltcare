@IsTest
private class NotificationTechnicienTest {
    private static User newUser(String alias) {
        return new User(
            FirstName = 'Test',
            LastName = alias,
            Alias = alias,
            Email = alias + '@example.com',
            Username = alias + '.' + System.currentTimeMillis() + '@voltcare.example.com',
            TimeZoneSidKey = 'Africa/Casablanca',
            LocaleSidKey = 'fr_FR',
            LanguageLocaleKey = 'fr',
            EmailEncodingKey = 'UTF-8',
            ProfileId = UserInfo.getProfileId()
        );
    }

    @TestSetup
    static void createNetwork() {
        List<User> technicians = new List<User>{ newUser('tech1'), newUser('tech2') };
        System.runAs(new User(Id = UserInfo.getUserId())) {
            insert as system technicians;
        }
        Station__c station = new Station__c(
            Name = 'Station Marrakech Gueliz',
            Code_Station__c = 'ST-MARRAKECH-01',
            Secteur__c = 'Marrakech Gueliz',
            Technicien__c = technicians[0].Id
        );
        insert as system station;
        insert as system new Borne__c(
            Name = 'BORNE-001',
            Code_Borne__c = 'BORNE-001',
            Station__c = station.Id,
            Statut__c = 'Disponible',
            Date_Installation__c = Date.newInstance(2024, 3, 1),
            Derniere_Maintenance__c = Datetime.newInstanceGmt(2026, 12, 1, 8, 0, 0),
            Nb_Sessions_Total__c = 0,
            Puissance_Nominale_kW__c = 22
        );
    }

    private static Id technician(String alias) {
        return [SELECT Id FROM User WHERE Alias = :alias AND Email = :alias + '@example.com' WITH SYSTEM_MODE].Id;
    }

    private static void changeBorne(String statut, String code, Decimal score) {
        Borne__c borne = [SELECT Id FROM Borne__c WITH SYSTEM_MODE LIMIT 1];
        borne.Statut__c = statut;
        borne.Code_Erreur__c = code;
        borne.Score_Risque__c = score;
        update as system borne;
    }

    private static Case ticket() {
        return [
            SELECT
                Id,
                CaseNumber,
                OwnerId,
                IsClosed,
                Type,
                Code_Erreur__c,
                Borne__c,
                Borne__r.Code_Borne__c,
                Borne__r.Score_Risque__c,
                Borne__r.Station__r.Name,
                Borne__r.Station__r.Code_Station__c
            FROM Case
            WITH SYSTEM_MODE
        ];
    }

    private static void assertSentOnceTo(Id userId) {
        Id caseId = ticket().Id;
        System.assertEquals(
            new List<String>{ 'notification ' + caseId + ' ' + userId, 'email ' + caseId + ' ' + userId },
            NotificationTechnicien.envoisEnTest
        );
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
    }

    @IsTest
    static void aFaultIsAnnouncedToTheTechnician() {
        Test.startTest();
        changeBorne('Hors service', 'E02', null);
        Test.stopTest();

        assertSentOnceTo(technician('tech1'));
        String text = NotificationTechnicien.details(ticket());
        for (String part : new List<String>{ 'BORNE-001', 'ST-MARRAKECH-01', 'Panne', 'E02' }) {
            System.assert(text.contains(part), part + ' is missing from: ' + text);
        }
    }

    @IsTest
    static void aHighRiskIsAnnouncedWithItsScore() {
        Test.startTest();
        changeBorne('Disponible', null, 85);
        Test.stopTest();

        assertSentOnceTo(technician('tech1'));
        String text = NotificationTechnicien.details(ticket());
        System.assert(text.contains('Risque élevé, score 85'), text);
    }

    @IsTest
    static void aReassignedCaseIsAnnouncedToTheNewTechnicianOnly() {
        changeBorne('Hors service', 'E02', null);
        Id tech2 = technician('tech2');

        Test.startTest();
        update as system new Case(Id = ticket().Id, OwnerId = tech2);
        Test.stopTest();

        // The first job, started before the change, sees that the owner is another user.
        assertSentOnceTo(tech2);
    }

    @IsTest
    static void otherChangesAndOwnPickUpsAreSilent() {
        changeBorne('Hors service', 'E02', null);
        Case before = ticket();
        Case mine = before.clone(true, true);
        mine.OwnerId = UserInfo.getUserId();
        Integer jobs = Limits.getQueueableJobs();

        NotificationTechnicien.planifier(new List<Case>{ before }, new Map<Id, Case>{ before.Id => before });
        NotificationTechnicien.planifier(new List<Case>{ mine }, new Map<Id, Case>{ before.Id => before });

        System.assertEquals(jobs, Limits.getQueueableJobs());
    }

    @IsTest
    static void theQueueGetsNothing() {
        Station__c station = [SELECT Id FROM Station__c WITH SYSTEM_MODE];
        station.Technicien__c = null;
        update as system station;

        Test.startTest();
        changeBorne('Hors service', 'E02', null);
        Test.stopTest();

        System.assertEquals(MaintenanceService.maintenanceQueueId(), ticket().OwnerId);
        System.assertEquals(new List<String>(), NotificationTechnicien.envoisEnTest);
    }

    @IsTest
    static void aFailureIsLoggedAndTheCaseStays() {
        NotificationTechnicien.simulerEchec = true;

        Test.startTest();
        changeBorne('Hors service', 'E02', null);
        Test.stopTest();

        System.assertNotEquals(null, ticket().Id);
        Set<String> codes = new Set<String>();
        for (Integration_Log__c row : [SELECT Code__c, Integration__c FROM Integration_Log__c WITH SYSTEM_MODE]) {
            System.assertEquals('Maintenance', row.Integration__c);
            codes.add(row.Code__c);
        }
        System.assertEquals(new Set<String>{ 'ECHEC_NOTIFICATION', 'ECHEC_EMAIL' }, codes);
    }
}
