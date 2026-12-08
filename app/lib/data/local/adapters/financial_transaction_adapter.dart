import 'package:hive/hive.dart';

import '../../../domain/entities/financial_transaction.dart';
import '../../../domain/enums/sync_enums.dart';
import '../../../domain/enums/transaction_enums.dart';
import '../hive_type_ids.dart';
import 'adapter_utils.dart';

/// Adapter Hive écrit à la main pour [FinancialTransaction].
///
/// Historique : **v1** = champs d'origine ; **v2** = bloc [SyncMeta] en fin
/// d'enregistrement. La v1 reste lisible et migre à la volée.
class FinancialTransactionAdapter extends TypeAdapter<FinancialTransaction> {
  @override
  final int typeId = HiveTypeIds.financialTransaction;

  /// Version écrite pour les nouveaux enregistrements.
  static const int currentVersion = 2;

  @override
  FinancialTransaction read(BinaryReader reader) {
    final version = reader.readByte();
    switch (version) {
      case 2:
        return _readV2(reader);
      case 1:
        final id = reader.readString();
        final date = readDate(reader);
        final flow = TransactionFlow.fromCode(reader.readString());
        final category = TransactionCategory.fromCode(reader.readString());
        final amount = reader.readInt();
        final paymentMethod = PaymentMethod.fromCode(reader.readString());
        final details = readNullableString(reader);
        final playerName = readNullableString(reader);
        final staffName = readNullableString(reader);
        final eventName = readNullableString(reader);
        final periodMonth = readNullableString(reader);
        final authorId = reader.readString();
        final authorName = reader.readString();
        final createdAt = readDate(reader);
        final updatedAt = readDate(reader);
        final syncState = SyncState.fromCode(reader.readString());
        final syncedAt = readNullableDate(reader);
        return FinancialTransaction(
          id: id,
          date: date,
          flow: flow,
          category: category,
          amount: amount,
          paymentMethod: paymentMethod,
          details: details,
          playerName: playerName,
          staffName: staffName,
          eventName: eventName,
          periodMonth: periodMonth,
          authorId: authorId,
          authorName: authorName,
          createdAt: createdAt,
          updatedAt: updatedAt,
          meta: SyncMeta.legacy(
            statusCode: syncState.code,
            syncedAt: syncedAt,
            updatedAt: updatedAt,
          ),
        );
      default:
        throw HiveError(
          'Version d\'adapter FinancialTransaction inconnue : $version',
        );
    }
  }

  /// v2 : champs v1 puis bloc de métadonnées.
  FinancialTransaction _readV2(BinaryReader reader) {
    final id = reader.readString();
    final date = readDate(reader);
    final flow = TransactionFlow.fromCode(reader.readString());
    final category = TransactionCategory.fromCode(reader.readString());
    final amount = reader.readInt();
    final paymentMethod = PaymentMethod.fromCode(reader.readString());
    final details = readNullableString(reader);
    final playerName = readNullableString(reader);
    final staffName = readNullableString(reader);
    final eventName = readNullableString(reader);
    final periodMonth = readNullableString(reader);
    final authorId = reader.readString();
    final authorName = reader.readString();
    final createdAt = readDate(reader);
    final updatedAt = readDate(reader);
    final meta = readMeta(reader);
    return FinancialTransaction(
      id: id,
      date: date,
      flow: flow,
      category: category,
      amount: amount,
      paymentMethod: paymentMethod,
      details: details,
      playerName: playerName,
      staffName: staffName,
      eventName: eventName,
      periodMonth: periodMonth,
      authorId: authorId,
      authorName: authorName,
      createdAt: createdAt,
      updatedAt: updatedAt,
      meta: meta,
    );
  }

  @override
  void write(BinaryWriter writer, FinancialTransaction obj) {
    writer.writeByte(currentVersion);
    writer.writeString(obj.id);
    writeDate(writer, obj.date);
    writer.writeString(obj.flow.code);
    writer.writeString(obj.category.code);
    writer.writeInt(obj.amount);
    writer.writeString(obj.paymentMethod.code);
    writeNullableString(writer, obj.details);
    writeNullableString(writer, obj.playerName);
    writeNullableString(writer, obj.staffName);
    writeNullableString(writer, obj.eventName);
    writeNullableString(writer, obj.periodMonth);
    writer.writeString(obj.authorId);
    writer.writeString(obj.authorName);
    writeDate(writer, obj.createdAt);
    writeDate(writer, obj.updatedAt);
    writeMeta(writer, obj.meta);
  }
}
