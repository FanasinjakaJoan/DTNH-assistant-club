import 'package:hive/hive.dart';

import '../../../domain/entities/attendance_entry.dart';
import '../../../domain/enums/attendance_status.dart';
import '../../../domain/enums/sync_enums.dart';
import '../../../domain/enums/team_category.dart';
import '../hive_type_ids.dart';
import 'adapter_utils.dart';

/// Adapter Hive **écrit à la main** : pas de `build_runner`, pas de fichier
/// `.g.dart` à committer, donc un projet qui compile dès le clone.
///
/// Ordre de lecture/écriture strictement identique — c'est le seul invariant
/// à respecter lors d'une évolution du schéma (en incrémentant la version).
///
/// Historique : **v1** = champs d'origine (statut `PENDING`/`SYNCED`/`ERROR`) ;
/// **v2** = bloc [SyncMeta] (`sync_status`, horodatages UTC, tombstone,
/// révision) en fin d'enregistrement. La v1 reste lisible et migre à la volée.
class AttendanceEntryAdapter extends TypeAdapter<AttendanceEntry> {
  @override
  final int typeId = HiveTypeIds.attendanceEntry;

  /// Version écrite pour les nouveaux enregistrements.
  static const int currentVersion = 2;

  @override
  AttendanceEntry read(BinaryReader reader) {
    final version = reader.readByte();
    switch (version) {
      case 2:
        return _readV2(reader);
      case 1:
        final id = reader.readString();
        final sessionId = reader.readString();
        final sessionDate = readDate(reader);
        final recordedAt = readDate(reader);
        final category = TeamCategory.fromCode(reader.readString());
        final playerId = reader.readString();
        final playerName = reader.readString();
        final jerseyNumber = readNullableInt(reader);
        final status = AttendanceStatus.fromCode(reader.readString());
        final authorId = reader.readString();
        final authorName = reader.readString();
        final note = readNullableString(reader);
        final syncState = SyncState.fromCode(reader.readString());
        final syncedAt = readNullableDate(reader);
        final updatedAt = readDate(reader);
        return AttendanceEntry(
          id: id,
          sessionId: sessionId,
          sessionDate: sessionDate,
          recordedAt: recordedAt,
          category: category,
          playerId: playerId,
          playerName: playerName,
          jerseyNumber: jerseyNumber,
          status: status,
          authorId: authorId,
          authorName: authorName,
          note: note,
          updatedAt: updatedAt,
          meta: SyncMeta.legacy(
            statusCode: syncState.code,
            syncedAt: syncedAt,
            updatedAt: updatedAt,
          ),
        );
      default:
        throw HiveError(
          'Version d\'adapter AttendanceEntry inconnue : $version',
        );
    }
  }

  /// v2 : champs v1 puis bloc de métadonnées.
  AttendanceEntry _readV2(BinaryReader reader) {
    final id = reader.readString();
    final sessionId = reader.readString();
    final sessionDate = readDate(reader);
    final recordedAt = readDate(reader);
    final category = TeamCategory.fromCode(reader.readString());
    final playerId = reader.readString();
    final playerName = reader.readString();
    final jerseyNumber = readNullableInt(reader);
    final status = AttendanceStatus.fromCode(reader.readString());
    final authorId = reader.readString();
    final authorName = reader.readString();
    final note = readNullableString(reader);
    final updatedAt = readDate(reader);
    final meta = readMeta(reader);
    return AttendanceEntry(
      id: id,
      sessionId: sessionId,
      sessionDate: sessionDate,
      recordedAt: recordedAt,
      category: category,
      playerId: playerId,
      playerName: playerName,
      jerseyNumber: jerseyNumber,
      status: status,
      authorId: authorId,
      authorName: authorName,
      note: note,
      updatedAt: updatedAt,
      meta: meta,
    );
  }

  @override
  void write(BinaryWriter writer, AttendanceEntry obj) {
    writer.writeByte(currentVersion);
    writer.writeString(obj.id);
    writer.writeString(obj.sessionId);
    writeDate(writer, obj.sessionDate);
    writeDate(writer, obj.recordedAt);
    writer.writeString(obj.category.code);
    writer.writeString(obj.playerId);
    writer.writeString(obj.playerName);
    writeNullableInt(writer, obj.jerseyNumber);
    writer.writeString(obj.status.code);
    writer.writeString(obj.authorId);
    writer.writeString(obj.authorName);
    writeNullableString(writer, obj.note);
    writeDate(writer, obj.updatedAt);
    writeMeta(writer, obj.meta);
  }
}
