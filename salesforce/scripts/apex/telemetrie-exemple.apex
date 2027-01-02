// Manual check of the ENSA-18 trigger after a deploy:
//   sf apex run --file scripts/apex/telemetrie-exemple.apex
// Creates a demo station and borne if they don't exist, then publishes a fault.
// Look at BORNE-DEMO afterwards: status Hors service, code E02, one reading.
Station__c station;
List<Station__c> stations = [SELECT Id FROM Station__c WHERE Code_Station__c = 'ST-DEMO-01'];
if (stations.isEmpty()) {
    station = new Station__c(Name = 'Station démo', Code_Station__c = 'ST-DEMO-01', Secteur__c = 'Marrakech Gueliz');
    insert station;
} else {
    station = stations[0];
}
if ([SELECT COUNT() FROM Borne__c WHERE Code_Borne__c = 'BORNE-DEMO'] == 0) {
    insert new Borne__c(
        Name = 'BORNE-DEMO',
        Code_Borne__c = 'BORNE-DEMO',
        Station__c = station.Id,
        Statut__c = 'Disponible',
        Date_Installation__c = Date.today().addYears(-1),
        Derniere_Maintenance__c = Datetime.now().addDays(-30),
        Nb_Sessions_Total__c = 0,
        Puissance_Nominale_kW__c = 22
    );
}
Datetime now = Datetime.now();
String suffix = String.valueOf(now.getTime());
List<Database.SaveResult> results = EventBus.publish(
    new List<Borne_Telemetrie__e>{
        new Borne_Telemetrie__e(
            Type__c = 'MESURE',
            Message_Id__c = 'demo-mesure-' + suffix,
            Borne_Code__c = 'BORNE-DEMO',
            Station_Code__c = 'ST-DEMO-01',
            Horodatage__c = now,
            Statut__c = 'En charge',
            Tension_V__c = 230,
            Courant_A__c = 32,
            Puissance_kW__c = 7.36,
            Temperature_C__c = 68.5,
            SoC_Pct__c = 40,
            Compteur_Energie_kWh__c = 1000,
            Duree_Session_Min__c = 20,
            Code_Erreur__c = 'E01',
            Serie_Erreurs__c = 1
        ),
        new Borne_Telemetrie__e(
            Type__c = 'STATUT',
            Message_Id__c = 'demo-statut-' + suffix,
            Borne_Code__c = 'BORNE-DEMO',
            Station_Code__c = 'ST-DEMO-01',
            Horodatage__c = now.addSeconds(1),
            Statut__c = 'Hors service',
            Statut_Precedent__c = 'En charge',
            Code_Erreur__c = 'E02'
        )
    }
);
System.debug(results);
