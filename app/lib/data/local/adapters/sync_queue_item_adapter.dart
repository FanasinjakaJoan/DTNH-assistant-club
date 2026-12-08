import 'dart:convert';

import 'package:hive/hive.dart';

import '../../../domain/entities/sync_queue_item.dart';
import '../../../domain/enums/sync_enums.dart';
import '../hive_type_ids.dart';
import 'adapter_utils.dart';

/// Adapter Hive de la file d'attente.
///
/// Historique : **v1** = champs d'origine ; **v2** = séquence monotone,
/// dépendances, clé d'idempotence, backoff (`nextAttemptAt`) et statut détaillé
/// (`syncStatus`). La v1 reste lisible : le statut est dérivé de l'ancien
/// `SyncState` et la séquence est reconstruite par le DAO.
///
/// La charge utile JSON est stockée **sous forme de chaîne** : Hive ne sait pas
/// sérialiser proprement des `Map<String, dynamic>` imbriquées, et conserver la
/// chaîne garantit que le payload renvoyé au Sheet est exactement celui généré
/// au moment du pointage.
class SyncQueueItemAdapter extends TypeAdapter<SyncQueueItem> {
  @override
  final int typeId = HiveTypeIds.syncQueueItem;

  /// Version écrite pour les nouveaux enregistrements.
  static const int currentVersion = 2;

  @override
  SyncQueueItem read(BinaryReader reader) {
    final version = reader.readByte();
    switch (version) {
      case 2:
        return _readV2(reader);
      case 1:
        final id = reader.readString();
        final entityType =
            SyncEntityType.tryParse(reader.readString()) ??
                SyncEntityType.attendance;
        final entityId = reader.readString();
        final operation = SyncOperation.fromCode(reader.readString());
        final payloadJson = reader.readString();
        final status = SyncState.fromCode(reader.readString());
        final attempts = reader.readInt();
        final lastError = readNullableString(reader);
        final createdAt = readDate(reader);
        final updatedAt = readDate(reader);
        final syncedAt = readNullableDate(reader);
        final batchId = readNullableString(reader);

        final payload = _decodePayload(payloadJson);

        return SyncQueueItem(
          id: id,
          entityType: entityType,
          entityId: entityId,
          operation: operation,
          payload: payload,
          status: status,
          syncStatus: _statusFromLegacy(status, operation),
          attempts: attempts,
          lastError: lastError,
          createdAt: createdAt,
          updatedAt: updatedAt,
          syncedAt: syncedAt,
          batchId: batchId,
        );
      default:
        throw HiveError('Version d\'adapter SyncQueueItem inconnue : $version');
    }
  }

  SyncStatus _statusFromLegacy(SyncState status, SyncOperation operation) {
    if (status == SyncState.synced) return SyncStatus.synced;
    return operation == SyncOperation.delete
        ? SyncStatus.pendingDelete
        : SyncStatus.pendingCreate;
  }

  /// v2 : champs v1 puis les champs d'ordonnancement.
  SyncQueueItem _readV2(BinaryReader reader) {
    final id = reader.readString();
    final entityType =
        SyncEntityType.tryParse(reader.readString()) ?? SyncEntityType.attendance;
    final entityId = reader.readString();
    final operation = SyncOperation.fromCode(reader.readString());
    final payloadJson = reader.readString();
    final status = SyncState.fromCode(reader.readString());
    final attempts = reader.readInt();
    final lastError = readNullableString(reader);
    final createdAt = readDate(reader);
    final updatedAt = readDate(reader);
    final syncedAt = readNullableDate(reader);
    final batchId = readNullableString(reader);
    final syncStatus = SyncStatus.fromCode(reader.readString());
    final seq = reader.readInt();
    final idempotencyKey = readNullableString(reader);
    final nextAttemptAt = readNullableDate(reader);
    final dependsOnCount = reader.readInt();
    final dependsOn = <String>[];
    for (var i = 0; i < dependsOnCount; i++) {
      dependsOn.add(reader.readString());
    }
    final conflictCount = reader.readInt();
    final conflictFields = <String>[];
    for (var i = 0; i < conflictCount; i++) {
      conflictFields.add(reader.readString());
    }
    return SyncQueueItem(
      id: id,
      entityType: entityType,
      entityId: entityId,
      operation: operation,
      payload: _decodePayload(payloadJson),
      status: status,
      syncStatus: syncStatus,
      seq: seq,
      idempotencyKey: idempotencyKey,
      nextAttemptAt: nextAttemptAt,
      dependsOn: List<String>.unmodifiable(dependsOn),
      conflictFields: List<String>.unmodifiable(conflictFields),
      attempts: attempts,
      lastError: lastError,
      createdAt: createdAt,
      updatedAt: updatedAt,
      syncedAt: syncedAt,
      batchId: batchId,
    );
  }

  Map<String, dynamic> _decodePayload(String payloadJson) {
    try {
      final decoded = jsonDecode(payloadJson);
      return decoded is Map
          ? Map<String, dynamic>.from(decoded)
          : <String, dynamic>{};
    } on FormatException {
      return <String, dynamic>{};
    }
  }

  @override
  void write(BinaryWriter writer, SyncQueueItem obj) {
    writer.writeByte(currentVersion);
    writer.writeString(obj.id);
    writer.writeString(obj.entityType.code);
    writer.writeString(obj.entityId);
    writer.writeString(obj.operation.code);
    writer.writeString(jsonEncode(obj.payload));
    writer.writeString(obj.status.code);
    writer.writeInt(obj.attempts);
    writeNullableString(writer, obj.lastError);
    writeDate(writer, obj.createdAt);
    writeDate(writer, obj.updatedAt);
    writeNullableDate(writer, obj.syncedAt);
    writeNullableString(writer, obj.batchId);
    writer.writeString(obj.syncStatus.code);
    writer.writeInt(obj.seq);
    writeNullableString(writer, obj.idempotencyKey);
    writeNullableDate(writer, obj.nextAttemptAt);
    writer.writeInt(obj.dependsOn.length);
    for (final dependency in obj.dependsOn) {
      writer.writeString(dependency);
    }
    writer.writeInt(obj.conflictFields.length);
    for (final field in obj.conflictFields) {
      writer.writeString(field);
    }
  }
}
