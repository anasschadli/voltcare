@IsTest
private class IntegrationLoggerTest {
    @IsTest
    static void entrantRowIsSavedOnFlush() {
        IntegrationLogger.add(
            IntegrationLogger.entrant(
                IntegrationLogger.INTEGRATION_PLATFORM_EVENT,
                'BORNE_INCONNUE',
                'msg-1',
                null,
                'Borne BORNE-999 introuvable'
            )
        );
        System.assertEquals(1, IntegrationLogger.pendingCount());

        Test.startTest();
        Integer saved = IntegrationLogger.flush();
        Test.stopTest();

        System.assertEquals(1, saved);
        System.assertEquals(0, IntegrationLogger.pendingCount());
        Integration_Log__c log = [
            SELECT Sens__c, Integration__c, Code__c, Reference__c, Message__c
            FROM Integration_Log__c
            WITH SYSTEM_MODE
        ];
        System.assertEquals('Entrant', log.Sens__c);
        System.assertEquals('Platform Event', log.Integration__c);
        System.assertEquals('BORNE_INCONNUE', log.Code__c);
        System.assertEquals('msg-1', log.Reference__c);
        System.assertEquals('Borne BORNE-999 introuvable', log.Message__c);
    }

    @IsTest
    static void sortantRowKeepsTheBorneAndCutsLongValues() {
        Station__c station = new Station__c(
            Name = 'Station test',
            Code_Station__c = 'ST-TEST-01',
            Secteur__c = 'Marrakech Gueliz'
        );
        insert as system station;
        Borne__c borne = new Borne__c(
            Name = 'BORNE-001',
            Code_Borne__c = 'BORNE-001',
            Station__c = station.Id,
            Statut__c = 'Disponible',
            Date_Installation__c = Date.newInstance(2024, 1, 1),
            Derniere_Maintenance__c = Datetime.newInstanceGmt(2026, 12, 1, 8, 0, 0),
            Nb_Sessions_Total__c = 0,
            Puissance_Nominale_kW__c = 22
        );
        insert as system borne;

        String longReference = 'r'.repeat(50);
        Integer saved = IntegrationLogger.save(
            new List<Integration_Log__c>{
                IntegrationLogger.sortant(
                    IntegrationLogger.INTEGRATION_API_IA,
                    'FENETRE_INCOMPLETE_AVEC_UN_CODE_BEAUCOUP_TROP_LONG',
                    longReference,
                    borne.Id,
                    'x'.repeat(40000)
                )
            }
        );

        System.assertEquals(1, saved);
        Integration_Log__c log = [SELECT Sens__c, Code__c, Reference__c, Borne__c, Message__c FROM Integration_Log__c WITH SYSTEM_MODE];
        System.assertEquals('Sortant', log.Sens__c);
        System.assertEquals(borne.Id, log.Borne__c);
        System.assertEquals(40, log.Code__c.length());
        System.assertEquals(36, log.Reference__c.length());
        System.assertEquals(32768, log.Message__c.length());
    }

    @IsTest
    static void aRowThatCantBeSavedDoesNotThrow() {
        // 'Inconnue' is not a value of the restricted Integration__c picklist.
        IntegrationLogger.add(IntegrationLogger.entrant('Inconnue', 'X', 'msg-2', null, 'test'));
        IntegrationLogger.add(null);

        Integer saved = IntegrationLogger.flush();

        System.assertEquals(0, saved);
        System.assertEquals(0, [SELECT COUNT() FROM Integration_Log__c WITH SYSTEM_MODE]);
        System.assertEquals(0, IntegrationLogger.flush());
        System.assertEquals(0, IntegrationLogger.save(null));
    }

    @IsTest
    static void cutLeavesShortValuesAlone() {
        System.assertEquals(null, IntegrationLogger.cut(null, 5));
        System.assertEquals('abc', IntegrationLogger.cut('abc', 5));
        System.assertEquals('abcde', IntegrationLogger.cut('abcdefgh', 5));
    }

    @IsTest
    static void anInternalFailureIsSavedAsInterne() {
        Integer saved = IntegrationLogger.save(
            new List<Integration_Log__c>{
                IntegrationLogger.interne(IntegrationLogger.INTEGRATION_MAINTENANCE, 'ECHEC_CASE', null, null, 'test')
            }
        );

        System.assertEquals(1, saved);
        Integration_Log__c log = [SELECT Sens__c, Integration__c FROM Integration_Log__c];
        System.assertEquals('Interne', log.Sens__c);
        System.assertEquals('Maintenance', log.Integration__c);
    }
}
