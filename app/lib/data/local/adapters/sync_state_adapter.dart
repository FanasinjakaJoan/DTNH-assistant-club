import 'package:hive/hive.dart';

import '../../../domain/sync/sync_state_entity.dart';
import '../hive_type_ids.dart';
import 'adapter_utils.dart';

/// Adapter Hive de l'état du moteur de pull (version 1).
class SyncStateAdapter extends TypeAdapter<SyncStateEntity> {
  @override
  final int typeId = HiveTypeIds.syncState;

  @override
  SyncStateEntity read(BinaryReader reader) {
    final version = reader.readByte();
    switch (version) {
      case 1:
        return SyncStateEntity(
          lastPulledAt: readNullableDate(reader),
          cursor: readNullableString(reader),
          lastPushAt: readNullableDate(reader),
          lastServerTime: readNullableDate(reader),
          lastPullCount: reader.readInt(),
          lastError: readNullableString(reader),
          consecutiveFailures: reader.readInt(),
        );
      default:
        throw HiveError('Version d\'adapter SyncState inconnue : $version');
    }
  }

  @override
  void write(BinaryWriter writer, SyncStateEntity obj) {
    writer.writeByte(kAdapterVersion);
    writeNullableDate(writer, obj.lastPulledAt);
    writeNullableString(writer, obj.cursor);
    writeNullableDate(writer, obj.lastPushAt);
    writeNullableDate(writer, obj.lastServerTime);
    writer.writeInt(obj.lastPullCount);
    writeNullableString(writer, obj.lastError);
    writer.writeInt(obj.consecutiveFailures);
  }
}
