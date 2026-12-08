import '../../domain/entities/financial_transaction.dart';
import '../../domain/entities/sync_metadata.dart';
import '../../domain/repositories/sync_queue_repository.dart';
import '../../domain/repositories/transaction_repository.dart';
import '../../domain/sync/conflict_policy.dart';
import '../local/dao/transaction_dao.dart';
import '../remote/sync_payloads.dart';
import 'offline_repository.dart';

/// Implémentation locale des transactions financières (offline-first).
class TransactionRepositoryImpl with OfflineMutationSupport
    implements TransactionRepository {
  TransactionRepositoryImpl({
    required TransactionDao dao,
    required SyncQueueRepository queue,
  })  : _dao = dao,
        _queue = queue;

  final TransactionDao _dao;

  @override
  final SyncQueueRepository queue;

  @override
  Stream<List<FinancialTransaction>> watchAll() => _dao.watchAll();

  @override
  Future<List<FinancialTransaction>> all() async => _dao.getAll();

  @override
  Future<FinancialTransaction?> findById(String id) async => _dao.byId(id);

  @override
  Future<void> save(FinancialTransaction transaction) async {
    final now = DateTime.now();
    final existing = _dao.byId(transaction.id);
    final status = existing == null
        ? SyncStatus.pendingCreate
        : SyncStatus.pendingUpdate;
    final meta = (existing?.meta ?? SyncMeta.localOnly(now)).markDirty(
      status: status,
      at: now,
    );
    final toStore = transaction.copyWith(updatedAt: now, meta: meta);
    await _dao.put(toStore);

    // Fusion au niveau des champs : seul le delta part quand l'entité était
    // déjà synchronisée. Une création part toujours en entier.
    final payload = status == SyncStatus.pendingUpdate && existing != null
        ? _patchPayload(existing, toStore)
        : SyncPayloads.transaction(toStore);

    await queue.enqueue(
      mutationFor(
        entityType: SyncEntityType.transaction,
        entityId: toStore.id,
        payload: payload,
        status: status,
      ),
    );
  }

  /// Suppression **logique** : la ligne disparaît de l'interface immédiatement,
  /// le tombstone reste en base jusqu'à la confirmation du serveur.
  ///
  /// Supprimer une transaction jamais synchronisée annule simplement sa
  /// création : aucune requête réseau n'est émise (voir `SyncQueueRepository`).
  @override
  Future<void> delete(String id) async {
    final existing = _dao.byId(id);
    if (existing == null) return;
    final now = DateTime.now();
    final meta = existing.meta.markDeleted(at: now, serverUpdatedAt: null);
    await _dao.put(existing.withMeta(meta) as FinancialTransaction);
    await queue.enqueue(
      mutationFor(
        entityType: SyncEntityType.transaction,
        entityId: id,
        payload: SyncPayloads.tombstone(id),
        status: SyncStatus.pendingDelete,
      ),
    );
  }

  /// Champs réellement modifiés (+ identifiant, obligatoire côté serveur).
  Map<String, dynamic> _patchPayload(
    FinancialTransaction before,
    FinancialTransaction after,
  ) {
    final previous = SyncPayloads.transaction(before);
    final next = SyncPayloads.transaction(after);
    final changed = changedFields(before: previous, after: next);
    return <String, dynamic>{
      'id': after.id,
      for (final key in changed)
        if (next.containsKey(key)) key: next[key],
      'updatedAt': next['updatedAt'],
    };
  }
}
