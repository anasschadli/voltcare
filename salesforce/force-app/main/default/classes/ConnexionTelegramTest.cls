@IsTest
private class ConnexionTelegramTest {
    private static final String CODE = 'abc123';

    /** Answers in place of Telegram, per Bot API method, and keeps the calls. */
    private class FauxTelegram implements HttpCalloutMock {
        final Map<String, String> results;
        final Map<String, String> bodies = new Map<String, String>();

        FauxTelegram(Map<String, String> results) {
            this.results = results;
        }

        public HttpResponse respond(HttpRequest request) {
            String name = request.getEndpoint().substringAfterLast('/');
            bodies.put(name, request.getBody());
            HttpResponse response = new HttpResponse();
            response.setStatusCode(results.containsKey(name) ? 200 : 403);
            response.setBody('{"ok":true,"result":' + results.get(name) + '}');
            return response;
        }
    }

    private static FauxTelegram telegram(Map<String, String> results) {
        FauxTelegram mock = new FauxTelegram(results);
        Test.setMock(HttpCalloutMock.class, mock);
        return mock;
    }

    private static String received(String text, String chatType) {
        return '[{"update_id":1,"edited_message":{}},{"update_id":2,"message":{"text":"' +
            text +
            '","chat":{"id":1733895069123,"type":"' +
            chatType +
            '"}}}]';
    }

    private static void setMe(String chatId, String code) {
        update as system new User(Id = UserInfo.getUserId(), Telegram_Chat_Id__c = chatId, Telegram_Code__c = code);
    }

    private static User me() {
        return [
            SELECT Telegram_Chat_Id__c, Telegram_Code__c
            FROM User
            WHERE Id = :UserInfo.getUserId()
            WITH SYSTEM_MODE
        ];
    }

    private static List<Integration_Log__c> logs() {
        return [SELECT Code__c, Integration__c FROM Integration_Log__c WITH SYSTEM_MODE];
    }

    @IsTest
    static void theLinkCarriesACodeKeptForTheUser() {
        setMe(null, null);
        telegram(new Map<String, String>{ 'getMe' => '{"username":"voltcare_bot"}' });

        Test.startTest();
        ConnexionTelegram.Etat etat = ConnexionTelegram.lireEtat();
        Test.stopTest();

        String code = me().Telegram_Code__c;
        System.assertEquals(32, code.length());
        System.assertEquals('https://t.me/voltcare_bot?start=' + code, etat.lien);
        System.assertEquals('voltcare_bot', etat.bot);
        System.assertEquals(false, etat.connecte);
        System.assertEquals(null, etat.erreur);
    }

    @IsTest
    static void reloadingThePageKeepsTheSameCode() {
        setMe(null, CODE);
        telegram(new Map<String, String>{ 'getMe' => '{"username":"voltcare_bot"}' });

        Test.startTest();
        ConnexionTelegram.Etat etat = ConnexionTelegram.lireEtat();
        Test.stopTest();

        System.assert(etat.lien.endsWith('?start=' + CODE), etat.lien);
    }

    @IsTest
    static void theRightCodeConnectsTheUser() {
        setMe(null, CODE);
        FauxTelegram mock = telegram(
            new Map<String, String>{ 'getUpdates' => received('/start ' + CODE, 'private'), 'sendMessage' => '{}' }
        );

        Test.startTest();
        ConnexionTelegram.Etat etat = ConnexionTelegram.verifier();
        Test.stopTest();

        System.assertEquals(true, etat.connecte);
        System.assertEquals('1733895069123', me().Telegram_Chat_Id__c);
        System.assertEquals(null, me().Telegram_Code__c, 'The code works once');
        System.assert(mock.bodies.get('sendMessage').contains('1733895069123'), 'The bot confirms');
    }

    @IsTest
    static void anotherCodeDoesNotConnectTheUser() {
        setMe(null, CODE);
        telegram(new Map<String, String>{ 'getUpdates' => received('/start other', 'private'), 'sendMessage' => '{}' });

        Test.startTest();
        ConnexionTelegram.Etat etat = ConnexionTelegram.verifier();
        Test.stopTest();

        System.assertEquals(false, etat.connecte);
        System.assertEquals(ConnexionTelegram.MESSAGE_ABSENT, etat.erreur);
        System.assertEquals(null, me().Telegram_Chat_Id__c);
        System.assertEquals(CODE, me().Telegram_Code__c, 'The user can try again');
    }

    @IsTest
    static void aGroupChatIsRefused() {
        setMe(null, CODE);
        telegram(new Map<String, String>{ 'getUpdates' => received('/start ' + CODE, 'group'), 'sendMessage' => '{}' });

        Test.startTest();
        ConnexionTelegram.Etat etat = ConnexionTelegram.verifier();
        Test.stopTest();

        System.assertEquals(false, etat.connecte);
        System.assertEquals(null, me().Telegram_Chat_Id__c);
    }

    @IsTest
    static void aTelegramFailureIsShownAndLogged() {
        setMe(null, CODE);
        telegram(new Map<String, String>());

        Test.startTest();
        ConnexionTelegram.Etat etat = ConnexionTelegram.verifier();
        Test.stopTest();

        System.assertEquals(false, etat.connecte);
        System.assertEquals(ConnexionTelegram.ERREUR_TELEGRAM, etat.erreur);
        System.assertEquals(1, logs().size());
        System.assertEquals('ECHEC_CONNEXION', logs()[0].Code__c);
        System.assertEquals('Telegram', logs()[0].Integration__c);
    }

    @IsTest
    static void aConnectedUserCanTestThenDisconnect() {
        setMe('42', null);
        FauxTelegram mock = telegram(new Map<String, String>{ 'sendMessage' => '{}' });

        Test.startTest();
        System.assertEquals(true, ConnexionTelegram.lireEtat().connecte);
        ConnexionTelegram.Etat etat = ConnexionTelegram.envoyerTest();
        ConnexionTelegram.deconnecter();
        Test.stopTest();

        System.assertEquals(null, etat.erreur);
        System.assert(mock.bodies.get('sendMessage').contains('"42"'), mock.bodies.get('sendMessage'));
        System.assertEquals(null, me().Telegram_Chat_Id__c);
    }

    /** A technician has no access to the two User fields: the page still works. */
    @IsTest
    static void aTechnicianCanConnect() {
        User technician = new User(
            FirstName = 'Test',
            LastName = 'Technicien',
            Alias = 'tgtech',
            Email = 'technicien@example.com',
            Username = 'technicien.' + System.currentTimeMillis() + '@voltcare.example.com',
            TimeZoneSidKey = 'Africa/Casablanca',
            LocaleSidKey = 'fr_FR',
            LanguageLocaleKey = 'fr',
            EmailEncodingKey = 'UTF-8',
            ProfileId = [SELECT Id FROM Profile WHERE Name IN ('Standard User', 'Utilisateur standard') LIMIT 1].Id,
            Telegram_Code__c = CODE
        );
        insert as system technician;
        PermissionSet access = [SELECT Id FROM PermissionSet WHERE Name = 'VoltCare_Technicien' WITH SYSTEM_MODE];
        insert as system new PermissionSetAssignment(AssigneeId = technician.Id, PermissionSetId = access.Id);
        telegram(
            new Map<String, String>{ 'getUpdates' => received('/start ' + CODE, 'private'), 'sendMessage' => '{}' }
        );

        ConnexionTelegram.Etat etat;
        Test.startTest();
        System.runAs(technician) {
            etat = ConnexionTelegram.verifier();
        }
        Test.stopTest();

        System.assertEquals(true, etat.connecte);
        User after = [SELECT Telegram_Chat_Id__c FROM User WHERE Id = :technician.Id WITH SYSTEM_MODE];
        System.assertEquals('1733895069123', after.Telegram_Chat_Id__c);
    }
}
