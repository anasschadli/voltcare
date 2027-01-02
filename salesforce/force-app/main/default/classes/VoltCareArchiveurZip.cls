/**
 * Zipped archive files (ENSA-38), with Apex's Compression namespace.
 *
 * If this class doesn't compile in the org, delete it and
 * VoltCareArchiveurZipTest: the archive job then writes plain JSON files.
 */
public class VoltCareArchiveurZip implements VoltCareArchiveur {
    public String extension() {
        return '.zip';
    }

    public Blob compresser(String nomFichier, String contenu) {
        Compression.ZipWriter writer = new Compression.ZipWriter();
        writer.addEntry(nomFichier, Blob.valueOf(contenu));
        return writer.getArchive();
    }

    public String lire(Blob archive) {
        if (archive == null) {
            return null;
        }
        Compression.ZipReader reader = new Compression.ZipReader(archive);
        for (Compression.ZipEntry entry : reader.getEntries()) {
            if (entry.getName().endsWith('.json')) {
                return reader.extract(entry).toString();
            }
        }
        return null;
    }
}
