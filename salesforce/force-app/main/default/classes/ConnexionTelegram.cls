/**
 * "Alertes Telegram" page: each user links their own Telegram account, which
 * fills in User.Telegram_Chat_Id__c (BF-09, ENSA-39).
 *
 * The page opens the bot with a one-time code in the link. When the user
 * presses Start, Telegram sends "/start <code>" to the bot, and verifier()
 * looks for it. The code proves who wrote: a Telegram name does not.
 * Telegram keeps the messages a bot has not read for 24 hours.
 *
 * Every method works on the running user only. Telegram errors come back in
 * Etat.erreur: throwing would undo the Integration_Log__c row.
 */
public without sharing class ConnexionTelegram {
    public static final String CODE_ECHEC_CONNEXION = 'ECHEC_CONNEXION';
    public static final String ERREUR_TELEGRAM = 'Telegram ne répond pas pour le moment. Réessayez dans quelques minutes.';
    public static final String MESSAGE_ABSENT = 'Nous n\'avons pas encore reçu votre message. Ouvrez Telegram, appuyez sur « Démarrer », puis vérifiez à nouveau.';

    public class Etat {
        @AuraEnabled
        public Boolean connecte = false;
        /** Opens the bot with the user's code. Only when not connected. */
        @AuraEnabled
        public String lien;
        @AuraEnabled
        public String bot;
        @AuraEnabled
        public String erreur;
    }

    /** Is the user connected? If not, prepares their link to the bot. */
    @AuraEnabled
    public static Etat lireEtat() {
        Etat etat = new Etat();
        User person = moi();
        if (person.Telegram_Chat_Id__c != null) {
            etat.connecte = true;
            return etat;
        }
        try {
            Map<String, Object> bot = (Map<String, Object>) TelegramApi.appeler('getMe', new Map<String, Object>());
            etat.bot = (String) bot.get('username');
        } catch (TelegramApi.TelegramException e) {
            return echec(etat, e);
        }
        String code = person.Telegram_Code__c;
        if (code == null) {
            code = EncodingUtil.convertToHex(Crypto.generateAesKey(128));
            update as system new User(Id = person.Id, Telegram_Code__c = code);
        }
        etat.lien = 'https://t.me/' + etat.bot + '?start=' + code;
        return etat;
    }

    /** Looks for the user's code in the messages the bot received. */
    @AuraEnabled
    public static Etat verifier() {
        Etat etat = new Etat();
        User person = moi();
        if (person.Telegram_Chat_Id__c != null) {
            etat.connecte = true;
            return etat;
        }
        String chatId;
        try {
            chatId = person.Telegram_Code__c == null ? null : chercherChat(person.Telegram_Code__c);
            if (chatId == null) {
                etat.erreur = MESSAGE_ABSENT;
                return etat;
            }
            TelegramApi.envoyerMessage(chatId, '✅ C\'est bon, vous recevrez ici les alertes de panne VoltCare.');
        } catch (TelegramApi.TelegramException e) {
            return echec(etat, e);
        }
        update as system new User(Id = person.Id, Telegram_Chat_Id__c = chatId, Telegram_Code__c = null);
        etat.connecte = true;
        return etat;
    }

    @AuraEnabled
    public static Etat envoyerTest() {
        Etat etat = new Etat();
        User person = moi();
        if (person.Telegram_Chat_Id__c == null) {
            return etat;
        }
        etat.connecte = true;
        try {
            TelegramApi.envoyerMessage(
                person.Telegram_Chat_Id__c,
                'Message de test VoltCare : vos alertes de panne arriveront ici.'
            );
        } catch (TelegramApi.TelegramException e) {
            return echec(etat, e);
        }
        return etat;
    }

    /** Stops the user's alerts. The next connection gets a new code. */
    @AuraEnabled
    public static void deconnecter() {
        update as system new User(Id = UserInfo.getUserId(), Telegram_Chat_Id__c = null, Telegram_Code__c = null);
    }

    private static User moi() {
        return [
            SELECT Id, Telegram_Chat_Id__c, Telegram_Code__c
            FROM User
            WHERE Id = :UserInfo.getUserId()
            WITH SYSTEM_MODE
        ];
    }

    private static String chercherChat(String code) {
        // The newest 100 messages: without an offset Telegram gives the oldest.
        Object updates = TelegramApi.appeler('getUpdates', new Map<String, Object>{ 'offset' => -100, 'limit' => 100 });
        for (Object item : (List<Object>) updates) {
            Map<String, Object> message = (Map<String, Object>) ((Map<String, Object>) item).get('message');
            if (message == null || message.get('text') != '/start ' + code) {
                continue;
            }
            Map<String, Object> chat = (Map<String, Object>) message.get('chat');
            if (chat.get('type') == 'private') {
                return String.valueOf(chat.get('id'));
            }
        }
        return null;
    }

    private static Etat echec(Etat etat, Exception e) {
        IntegrationLogger.add(
            IntegrationLogger.sortant(
                IntegrationLogger.INTEGRATION_TELEGRAM,
                CODE_ECHEC_CONNEXION,
                null,
                null,
                e.getMessage()
            )
        );
        IntegrationLogger.flush();
        etat.erreur = ERREUR_TELEGRAM;
        return etat;
    }
}
