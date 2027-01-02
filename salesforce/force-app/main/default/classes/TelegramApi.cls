/**
 * Calls the Telegram Bot API (BF-09, ENSA-39).
 *
 * The bot token is part of the Bot API URL, so it lives in the URL of the
 * VoltCare_Telegram Named Credential, created in Setup and never in the repo.
 * Errors never quote it.
 */
public inherited sharing class TelegramApi {
    public static final String ENDPOINT = 'callout:VoltCare_Telegram/';
    public static final Integer TIMEOUT_MS = 10000;

    public class TelegramException extends Exception {
    }

    /** Calls a Bot API method and returns its "result". Throws only TelegramException. */
    public static Object appeler(String methode, Map<String, Object> parametres) {
        HttpResponse response;
        try {
            HttpRequest request = new HttpRequest();
            request.setEndpoint(ENDPOINT + methode);
            request.setMethod('POST');
            request.setHeader('Content-Type', 'application/json; charset=UTF-8');
            request.setTimeout(TIMEOUT_MS);
            request.setBody(JSON.serialize(parametres));
            response = new Http().send(request);
        } catch (Exception e) {
            throw new TelegramException(sansJeton('Appel à Telegram en échec : ' + e.getMessage()));
        }
        if (response.getStatusCode() != 200) {
            throw new TelegramException(
                sansJeton('Telegram a répondu ' + response.getStatusCode() + ' : ' + response.getBody())
            );
        }
        try {
            return ((Map<String, Object>) JSON.deserializeUntyped(response.getBody())).get('result');
        } catch (Exception e) {
            throw new TelegramException('Réponse de Telegram illisible.');
        }
    }

    public static void envoyerMessage(String chatId, String texte) {
        appeler('sendMessage', new Map<String, Object>{ 'chat_id' => chatId, 'text' => texte });
    }

    /** An error can quote the URL, which holds the bot token. */
    private static String sansJeton(String value) {
        return value.replaceAll('bot[0-9]+(:|%3A)[A-Za-z0-9_-]+', 'bot***');
    }
}
