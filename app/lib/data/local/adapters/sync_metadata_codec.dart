import '../../../domain/entities/sync_metadata.dart';
import 'adapter_utils.dart';

/// Sérialisation binaire des [SyncMeta] dans les adapters Hive.
///
/// Format (identique dans tous les adapters, ajouté en **fin** de
/// l'enregistrement pour que les versions antérieures restent lisibles) :
///
/// ```
/// status.code   (string)   -- 'pending_create', 'synced', …
/// localUpdatedAt (int ms UTC)
/// serverUpdatedAt (nullable int ms UTC)
/// isDeleted      (bool)
/// revision       (int)
/// conflictFields (int count + strings)
/// ```
void writeMeta(BinaryWriterContract writer, SyncMeta meta) {
  writer.writeString(meta.status.code);
  writer.writeInt(meta.localUpdatedAt.toUtc().millisecondsSinceEpoch);
  final server = meta.serverUpdatedAt;
  writer.writeBool(server != null);
  if (server != null) {
    writer.writeInt(server.toUtc().millisecondsSinceEpoch);
  }
  writer.writeBool(meta.isDeleted);
  writer.writeInt(meta.revision);
  writer.writeInt(meta.conflictFields.length);
  for (final field in meta.conflictFields) {
    writer.writeString(field);
  }
}

/// Lecture symétrique de [writeMeta].
///
/// Un statut persisté par une version antérieure (`PENDING`, `SYNCED`, `ERROR`)
/// est converti par [SyncStatus.fromCode] : jamais d'exception, jamais de
/// donnée inventée.
SyncMeta readMeta(BinaryReaderContract reader) {
  final status = SyncStatus.fromCode(reader.readString());
  final local = DateTime.fromMillisecondsSinceEpoch(reader.readInt(), isUtc: true);
  final hasServer = reader.readBool();
  final server = hasServer
      ? DateTime.fromMillisecondsSinceEpoch(reader.readInt(), isUtc: true)
      : null;
  final isDeleted = reader.readBool();
  final revision = reader.readInt();
  final fieldCount = reader.readInt();
  final fields = <String>[];
  for (var i = 0; i < fieldCount; i++) {
    fields.add(reader.readString());
  }
  return SyncMeta(
    status: status,
    localUpdatedAt: local,
    serverUpdatedAt: server,
    isDeleted: isDeleted || status == SyncStatus.pendingDelete,
    revision: revision,
    conflictFields: List<String>.unmodifiable(fields),
  );
}
