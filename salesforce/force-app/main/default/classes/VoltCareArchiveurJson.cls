/** Plain JSON archive files, with no compression (ENSA-38 fallback). */
public class VoltCareArchiveurJson implements VoltCareArchiveur {
    public String extension() {
        return '.json';
    }

    public Blob compresser(String nomFichier, String contenu) {
        return Blob.valueOf(contenu);
    }

    public String lire(Blob archive) {
        return archive == null ? null : archive.toString();
    }
}
