/**
 * How the archive job (ENSA-38) turns its JSON into a file, and back.
 *
 * Two versions: VoltCareArchiveurZip (zipped, Compression namespace) and
 * VoltCareArchiveurJson (plain JSON). The job loads the zip one by name, so
 * if the org can't compile it, delete VoltCareArchiveurZip and its test and the
 * job writes plain JSON instead.
 */
public interface VoltCareArchiveur {
    /** File extension, with the dot: '.zip' or '.json'. */
    String extension();

    /** Packs the JSON text; nomFichier is the name of the JSON file inside a zip. */
    Blob compresser(String nomFichier, String contenu);

    /** Reads back the JSON text of a file made by compresser(). */
    String lire(Blob archive);
}
