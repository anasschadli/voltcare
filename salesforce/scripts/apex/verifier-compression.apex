// Checks that Apex zip support (Compression namespace) works in this org (ENSA-38).
// Run BEFORE the first deploy of the archive job:
//   sf apex run --file scripts/apex/verifier-compression.apex
// "Compression OK" in the output: deploy everything as is.
// A compile error on Compression: delete classes/VoltCareArchiveurZip* before
// deploying; the job then writes plain JSON files.
Compression.ZipWriter writer = new Compression.ZipWriter();
writer.addEntry('test.json', Blob.valueOf('{"ok":true}'));
Blob zip = writer.getArchive();

Compression.ZipReader reader = new Compression.ZipReader(zip);
String back;
for (Compression.ZipEntry entry : reader.getEntries()) {
    back = reader.extract(entry).toString();
}
System.debug(back == '{"ok":true}' ? 'Compression OK' : 'Compression KO: ' + back);
