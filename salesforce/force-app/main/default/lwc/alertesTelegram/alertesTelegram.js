import { LightningElement, api } from 'lwc';
import lireEtat from '@salesforce/apex/ConnexionTelegram.lireEtat';
import verifier from '@salesforce/apex/ConnexionTelegram.verifier';
import envoyerTest from '@salesforce/apex/ConnexionTelegram.envoyerTest';
import deconnecter from '@salesforce/apex/ConnexionTelegram.deconnecter';

const ERREUR_INATTENDUE = 'Une erreur est survenue. Rechargez la page et réessayez.';

export default class AlertesTelegram extends LightningElement {
    /** For the home page: hides the card when the page opens already connected. */
    @api masquerSiConnecte = false;

    charge = false;
    enCours = false;
    cache = false;
    connecte = false;
    lien;
    bot;
    erreur;
    succes;

    async connectedCallback() {
        await this.executer(lireEtat);
        this.cache = this.masquerSiConnecte && this.connecte;
        this.charge = true;
    }

    get visible() {
        return !this.cache && (this.charge || !this.masquerSiConnecte);
    }

    get aConnecter() {
        return this.charge && !this.connecte;
    }

    get verifierInactif() {
        return this.enCours || !this.lien;
    }

    async handleVerifier() {
        if (await this.executer(verifier)) {
            this.succes = 'Votre compte Telegram est connecté.';
        }
    }

    async handleTest() {
        if (await this.executer(envoyerTest)) {
            this.succes = 'Message envoyé. Regardez Telegram.';
        }
    }

    async handleDeconnecter() {
        // The link needs a new code after a disconnection.
        await this.executer(async () => {
            await deconnecter();
            return lireEtat();
        });
    }

    handleRecharger() {
        return this.executer(lireEtat);
    }

    /** Runs an Apex call and shows its state. True when there is no error. */
    async executer(appel) {
        this.enCours = true;
        this.erreur = undefined;
        this.succes = undefined;
        try {
            const etat = await appel();
            this.connecte = etat.connecte;
            this.lien = etat.lien || this.lien;
            this.bot = etat.bot || this.bot;
            this.erreur = etat.erreur;
        } catch {
            this.erreur = ERREUR_INATTENDUE;
        } finally {
            this.enCours = false;
        }
        return !this.erreur;
    }
}
