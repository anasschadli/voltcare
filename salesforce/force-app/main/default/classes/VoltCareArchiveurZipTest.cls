@IsTest
private class VoltCareArchiveurZipTest {
    @IsTest
    static void aZipReadsBackToTheSameJson() {
        VoltCareArchiveur archiveur = new VoltCareArchiveurZip();
        String json = '{"station":"ST-MARRAKECH-01","mesures":[' + '{"tension_v":229.5},'.repeat(500) + '{}]}';

        Blob zip = archiveur.compresser('archive.json', json);

        System.assertEquals('.zip', archiveur.extension());
        System.assert(zip.size() < json.length(), 'The zip is smaller than the JSON');
        System.assertEquals(json, archiveur.lire(zip));
        System.assertEquals(null, archiveur.lire(null));
    }
}
