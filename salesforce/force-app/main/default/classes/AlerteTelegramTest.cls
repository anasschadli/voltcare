@IsTest
private class AlerteTelegramTest {
    private static final String CHAT_ID = '111222333';

    /** Answers in place of Telegram and keeps the requests. */
    private class FauxTelegram implements HttpCalloutMock {
        final Integer status;
        final String failure;
        final List<HttpRequest> requests = new List<HttpRequest>();

        FauxTelegram(Integer status, String failure) {
            this.status = status;
            this.failure = failure;
        }

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            if (failure != null) {
                CalloutException e = new CalloutException();
                e.setMessage(failure);
                throw e;
            }
            HttpResponse response = new HttpResponse();
            response.setStatusCode(status);
            response.setBody(status == 200 ? '{"ok":true}' : '{"ok":false,"description":"Forbidden"}');
            return response;
        }
    }

    @TestSetup
    static void createNetwork() {
        // Only the running user has a chat id, whatever the org's users have.
        System.runAs(new User(Id = UserInfo.getUserId())) {
            List<User> people = [SELECT Id FROM User WHERE Telegram_Chat_Id__c != NULL WITH SYSTEM_MODE];
            for (User person : people) {
                person.Telegram_Chat_Id__c = null;
            }
            update as system people;
            update as system new User(Id = UserInfo.getUserId(), Telegram_Chat_Id__c = CHAT_ID);
        }

        Station__c station = new Station__c(
            Name = 'Station Marrakech Gueliz',
            Code_Station__c = 'ST-MARRAKECH-01',
            Secteur__c = 'Marrakech Gueliz',
            Technicien__c = UserInfo.getUserId()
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

    private static void changeBorne(String statut, String code, Decimal score) {
        Borne__c borne = [SELECT Id FROM Borne__c WITH SYSTEM_MODE LIMIT 1];
        borne.Statut__c = statut;
        borne.Code_Erreur__c = code;
        borne.Score_Risque__c = score;
        update as system borne;
    }

    private static Case ticket() {
        return [SELECT Id, CaseNumber, OwnerId, Borne__c FROM Case WITH SYSTEM_MODE];
    }

    private static List<Integration_Log__c> logs() {
        return [
            SELECT Sens__c, Integration__c, Code__c, Reference__c, Borne__c, Message__c
            FROM Integration_Log__c
            WITH SYSTEM_MODE
        ];
    }

    private static void send(FauxTelegram telegram, Id caseId) {
        Test.setMock(HttpCalloutMock.class, telegram);
        Test.startTest();
        new AlerteTelegram(new Set<Id>{ caseId }).execute(null);
        Test.stopTest();
    }

    @IsTest
    static void theTechnicianGetsOneMessageWithTheDetails() {
        changeBorne('Hors service', 'E02', null);
        Case panne = ticket();
        FauxTelegram telegram = new FauxTelegram(200, null);

        send(telegram, panne.Id);

        System.assertEquals(1, telegram.requests.size());
        HttpRequest request = telegram.requests[0];
        System.assertEquals('callout:VoltCare_Telegram/sendMessage', request.getEndpoint());
        System.assertEquals('POST', request.getMethod());
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(request.getBody());
        System.assertEquals(CHAT_ID, body.get('chat_id'));
        String text = (String) body.get('text');
        for (String part : new List<String>{ 'BORNE-001', 'ST-MARRAKECH-01', 'E02', panne.CaseNumber, panne.Id }) {
            System.assert(text.contains(part), part + ' is missing from: ' + text);
        }
        System.assertEquals(0, logs().size());
    }

    @IsTest
    static void aFaultStartsTheAlertAndARefusalIsLogged() {
        AlerteTelegram.actifEnTest = true;
        Test.setMock(HttpCalloutMock.class, new FauxTelegram(403, null));

        Test.startTest();
        changeBorne('Hors service', 'E04', null);
        Test.stopTest(); // runs the job

        Case panne = ticket();
        List<Integration_Log__c> rows = logs();
        System.assertEquals(1, rows.size(), 'The job ran and logged the refusal');
        System.assertEquals('Sortant', rows[0].Sens__c);
        System.assertEquals('Telegram', rows[0].Integration__c);
        System.assertEquals('ECHEC_ENVOI', rows[0].Code__c);
        System.assertEquals(panne.CaseNumber, rows[0].Reference__c);
        System.assertEquals(panne.Borne__c, rows[0].Borne__c);
        System.assert(rows[0].Message__c.contains('403'), rows[0].Message__c);
    }

    @IsTest
    static void aHighRiskCaseSendsNothing() {
        AlerteTelegram.actifEnTest = true;
        Test.setMock(HttpCalloutMock.class, new FauxTelegram(403, null));

        Test.startTest();
        changeBorne('Disponible', null, 90);
        Test.stopTest();

        System.assertNotEquals(null, ticket().Id, 'The Case is there');
        System.assertEquals(0, logs().size(), 'No call, so no refusal to log');
    }

    @IsTest
    static void aFailedCallIsLoggedWithoutTheToken() {
        changeBorne('Hors service', 'E01', null);

        send(new FauxTelegram(0, 'Timeout: https://api.telegram.org/bot123456:AbC-d_9/sendMessage'), ticket().Id);

        List<Integration_Log__c> rows = logs();
        System.assertEquals(1, rows.size());
        System.assertEquals('ECHEC_ENVOI', rows[0].Code__c);
        System.assert(rows[0].Message__c.contains('/bot***/sendMessage'), rows[0].Message__c);
        System.assert(!rows[0].Message__c.contains('AbC-d_9'), 'The token is hidden');
    }

    @IsTest
    static void withoutChatIdNobodyIsCalled() {
        changeBorne('Hors service', 'E01', null);
        Id caseId = ticket().Id;
        System.runAs(new User(Id = UserInfo.getUserId())) {
            update as system new User(Id = UserInfo.getUserId(), Telegram_Chat_Id__c = null);
        }
        FauxTelegram telegram = new FauxTelegram(200, null);

        send(telegram, caseId);

        System.assertEquals(0, telegram.requests.size());
        System.assertEquals(0, logs().size());
    }

    @IsTest
    static void queueMembersAndManagersAreAlertedOnce() {
        Id me = UserInfo.getUserId();
        Id queueId = MaintenanceService.maintenanceQueueId();
        Set<Id> owners = new Set<Id>{ queueId };
        System.runAs(new User(Id = me)) {
            delete as system [SELECT Id FROM GroupMember WHERE GroupId = :queueId WITH SYSTEM_MODE];
            delete as system [
                SELECT Id
                FROM PermissionSetAssignment
                WHERE PermissionSet.Name = :AlerteTelegram.PERMISSION_RESPONSABLE
                WITH SYSTEM_MODE
            ];
            System.assertEquals(new Set<String>(), AlerteTelegram.destinataires(owners).get(queueId));

            insert as system new GroupMember(GroupId = queueId, UserOrGroupId = me);
            System.assertEquals(new Set<String>{ CHAT_ID }, AlerteTelegram.destinataires(owners).get(queueId), 'Queue member');

            PermissionSet manager = [
                SELECT Id
                FROM PermissionSet
                WHERE Name = :AlerteTelegram.PERMISSION_RESPONSABLE
                WITH SYSTEM_MODE
            ];
            insert as system new PermissionSetAssignment(AssigneeId = me, PermissionSetId = manager.Id);
            System.assertEquals(new Set<String>{ CHAT_ID }, AlerteTelegram.destinataires(owners).get(queueId), 'Both: one message');

            delete as system [SELECT Id FROM GroupMember WHERE GroupId = :queueId WITH SYSTEM_MODE];
            System.assertEquals(new Set<String>{ CHAT_ID }, AlerteTelegram.destinataires(owners).get(queueId), 'Manager only');
        }
    }
}
