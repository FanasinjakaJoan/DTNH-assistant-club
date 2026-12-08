import 'package:uuid/uuid.dart';

import '../../domain/entities/sync_metadata.dart';
import '../../domain/entities/sync_queue_item.dart';
import '../../domain/enums/sync_enums.dart';
import '../../domain/repositories/sync_queue_repository.dart';
import '../local/dao/sync_queue_dao.dart';

/// Implémentation de l'outbox sur Hive.
///
/// ### Coalescence (une entité = un envoi)
///
/// Une seule mutation non confirmée par entité. Si le staff corrige un pointage
/// trois fois hors-ligne, un seul envoi partira, avec le dernier état — c'est
/// exactement la sémantique « upsert » du serveur.
///
/// ### Annulation d'une création supprimée hors-ligne
///
/// Créer puis supprimer avant synchro ne doit *rien* envoyer : l'item est retiré
/// de la file et l'entité locale disparaît. Sans cette règle, le serveur
/// recevrait une création suivie d'une suppression, et un échec partiel
/// laisserait une ligne fantôme dans la base du club.
class SyncQueueRepositoryImpl implements SyncQueueRepository {
  SyncQueueRepositoryImpl({
    required SyncQueueDao dao,
    Uuid uuid = const Uuid(),
  })  : _dao = dao,
        _uuid = uuid;

  final SyncQueueDao _dao;
  final Uuid _uuid;

  @override
  Future<SyncQueueItem?> enqueue(SyncMutation mutation) async {
    final now = DateTime.now();
    final existing = _dao.findPendingFor(
      entityType: mutation.entityType,
      entityId: mutation.entityId,
    );

    // Création supprimée avant d'être partie : on annule tout.
    if (mutation.status == SyncStatus.pendingDelete &&
        existing != null &&
        existing.isCreate) {
      await _dao.deleteByIds(<String>[existing.id]);
      return null;
    }

    final SyncStatus nextStatus;
    if (existing == null) {
      nextStatus = mutation.status;
    } else if (existing.isCreate) {
      // La création n'est pas encore partie : la modification est fusionnée
      // dans l'item de création (une seule requête, aucune update inutile).
      nextStatus = mutation.status == SyncStatus.pendingUpdate
          ? SyncStatus.pendingCreate
          : mutation.status;
    } else {
      nextStatus = mutation.status;
    }

    final item = existing == null
        ? SyncQueueItem(
            id: _uuid.v4(),
            entityType: mutation.entityType,
            entityId: mutation.entityId,
            operation: mutation.operation,
            payload: mutation.payload,
            createdAt: now,
            updatedAt: now,
            seq: _dao.nextSequence(),
            syncStatus: nextStatus,
            dependsOn: List<String>.unmodifiable(mutation.dependsOn),
            idempotencyKey: _uuid.v4(),
          )
        : existing.copyWith(
            operation: mutation.operation,
            payload: mutation.payload,
            status: SyncState.pending,
            syncStatus: nextStatus,
            clearLastError: true,
            clearNextAttemptAt: true,
            updatedAt: now,
            dependsOn: List<String>.unmodifiable(mutation.dependsOn),
          );

    await _dao.put(item);
    await _dao.applyPendingState(
      entityType: mutation.entityType,
      entityId: mutation.entityId,
      status: nextStatus,
    );
    return item;
  }

  @override
  Future<List<SyncQueueItem>> pendingBatch({
    required int limit,
    int maxAttempts = 8,
    DateTime? now,
    bool force = false,
  }) =>
      Future<List<SyncQueueItem>>.value(
        _dao.pendingBatch(
          limit: limit,
          maxAttempts: maxAttempts,
          now: now,
          force: force,
        ),
      );

  @override
  Stream<List<SyncQueueItem>> watchAll() => _dao.watchAll();

  @override
  Stream<SyncQueueCounters> watchCounters() =>
      _dao.watchAll().map(SyncQueueCounters.fromItems);

  @override
  Future<SyncQueueCounters> counters() async =>
      SyncQueueCounters.fromItems(_dao.getAll());

  @override
  Future<SyncQueueItem?> findById(String itemId) async => _dao.byId(itemId);

  @override
  Future<void> markSynced({
    required List<String> itemIds,
    required String batchId,
  }) =>
      _dao.markSynced(ids: itemIds, batchId: batchId);

  @override
  Future<void> markError({
    required String itemId,
    required String error,
    String? batchId,
    DateTime? retryAt,
  }) =>
      _dao.markError(
        itemId: itemId,
        error: error,
        batchId: batchId,
        retryAt: retryAt,
      );

  @override
  Future<void> markConflict({
    required String itemId,
    required List<String> fields,
    String? message,
  }) =>
      _dao.markConflict(itemId: itemId, fields: fields, message: message);

  @override
  Future<void> resetForRetry(String itemId) => _dao.resetForRetry(itemId);

  @override
  Future<void> discard(String itemId) =>
      _dao.deleteByIds(<String>[itemId]);

  @override
  Future<void> clearSynced() => _dao.clearSynced();

  @override
  Future<void> applySyncedState({
    required SyncEntityType entityType,
    required List<String> entityIds,
    required DateTime syncedAt,
  }) =>
      _dao.applySyncedState(
        entityType: entityType,
        entityIds: entityIds,
        syncedAt: syncedAt,
      );

  @override
  Future<void> applyErrorState({
    required SyncEntityType entityType,
    required List<String> entityIds,
  }) =>
      _dao.applyErrorState(entityType: entityType, entityIds: entityIds);

  @override
  Future<void> applyPendingState({
    required SyncEntityType entityType,
    required String entityId,
    SyncStatus status = SyncStatus.pendingUpdate,
  }) =>
      _dao.applyPendingState(
        entityType: entityType,
        entityId: entityId,
        status: status,
      );
}
