import '../../../domain/entities/attendance_entry.dart';
import '../../../domain/entities/financial_transaction.dart';
import '../../../domain/entities/player.dart';
import '../../../domain/entities/sync_metadata.dart';
import '../../../domain/entities/sync_queue_item.dart';
import '../../../domain/enums/sync_enums.dart';
import '../hive_type_ids.dart';
import '../local_database.dart';

/// Accès bas niveau à la file d'attente (outbox) et à l'application des
/// changements distants sur les entités.
///
/// Deux responsabilités volontairement regroupées :
/// 1. **écriture** de la file (enqueue, coalescence, backoff, ordonnancement) ;
/// 2. **projection** des métadonnées sur les entités (`applySyncedState`,
///    `applyRemote`, tombstones), car une seule écriture doit couvrir les deux
///    pour rester cohérente après une coupure.
class SyncQueueDao {
  SyncQueueDao(this._db);

  final LocalDatabase _db;

  // ---------------------------------------------------------------------------
  // Lecture
  // ---------------------------------------------------------------------------

  /// Tous les items, triés par **séquence** (ordre chronologique strict).
  ///
  /// Les items écrits par une version antérieure n'ont pas de séquence : on la
  /// reconstruit depuis `createdAt` (et l'ordre d'itération Hive en cas
  /// d'égalité), de façon stable et sans réécrire la box à la lecture.
  List<SyncQueueItem> getAll() {
    final items = _db.syncQueueBox.values.toList();
    _ensureSequences(items);
    items.sort(_bySequence);
    return items;
  }

  SyncQueueItem? byId(String id) {
    final item = _db.syncQueueBox.get(id);
    if (item == null || item.seq > 0) return item;
    return item.copyWith(seq: _sequenceOf(item, getAll()));
  }

  /// Item encore en attente pour une entité : sert à **fusionner** les
  /// écritures successives (pointer deux fois la même séance ne crée pas deux
  /// envois). Les conflits sont fusionnés aussi (une correction manuelle
  /// remplace l'état conflictuel).
  SyncQueueItem? findPendingFor({
    required SyncEntityType entityType,
    required String entityId,
  }) {
    for (final item in getAll()) {
      if (item.entityType == entityType &&
          item.entityId == entityId &&
          (item.isPending || item.isConflict)) {
        return item;
      }
    }
    return null;
  }

  /// Prochain numéro de séquence (monotone).
  int nextSequence() {
    var max = 0;
    for (final item in _db.syncQueueBox.values) {
      if (item.seq > max) max = item.seq;
    }
    return max + 1;
  }

  /// Lot FIFO prêt à partir : non synchronisé, tentatives restantes, backoff
  /// expiré, et **dépendances satisfaites**.
  ///
  /// Une dépendance est satisfaite si l'item référencé n'est plus dans la file
  /// (donc confirmé) ou s'il est déjà inclus dans ce lot — dans ce dernier cas
  /// il le précède, car la file est triée par séquence.
  List<SyncQueueItem> pendingBatch({
    required int limit,
    int maxAttempts = 8,
    DateTime? now,
    SyncEntityType? entityType,
    bool force = false,
  }) {
    final clock = now ?? DateTime.now();
    final all = getAll();
    final outstandingIds = <String>{
      for (final item in all)
        if (item.status != SyncState.synced) item.id,
    };
    final confirmedEntities = <String>{
      for (final item in all)
        if (item.status == SyncState.synced)
          _entityKey(item.entityType, item.entityId),
    };

    final eligible = <SyncQueueItem>[];
    final batchIds = <String>{};
    for (final item in all) {
      if (item.status == SyncState.synced) continue;
      if (item.attempts >= maxAttempts) continue;
      if (entityType != null && item.entityType != entityType) continue;
      // `force` = synchro manuelle : le staff a demandé un essai immédiat, le
      // backoff des tentatives automatiques ne s'applique pas.
      if (!force && !item.isDue(clock)) continue;

      // Dépendance jamais confirmée : soit elle est déjà dans ce lot (et la
      // séquence garantit qu'elle part avant), soit on n'envoie pas encore la
      // ligne dépendante : une entité référencée doit exister côté serveur.
      var blocked = false;
      for (final dependency in item.dependsOn) {
        if (batchIds.contains(dependency)) continue;
        if (outstandingIds.contains(dependency)) {
          blocked = true;
          break;
        }
        if (!confirmedEntities.contains(dependency)) {
          blocked = true;
          break;
        }
      }
      if (blocked) continue;

      eligible.add(item);
      batchIds.add(item.id);
      if (eligible.length >= limit) break;
    }
    return eligible;
  }

  /// Compteurs par statut détaillé (écran Synchro, badges).
  Map<SyncStatus, int> countByStatus() {
    final counts = <SyncStatus, int>{};
    for (final item in _db.syncQueueBox.values) {
      counts.update(item.syncStatus, (value) => value + 1, ifAbsent: () => 1);
    }
    return counts;
  }

  int count(SyncState status) =>
      _db.syncQueueBox.values.where((item) => item.status == status).length;

  int countOutstanding() => _db.syncQueueBox.values
      .where((item) => item.status != SyncState.synced)
      .length;

  // ---------------------------------------------------------------------------
  // Écriture de la file
  // ---------------------------------------------------------------------------

  Future<void> put(SyncQueueItem item) async {
    await _db.syncQueueBox.put(item.id, item);
    _db.notify(DbStore.syncQueue);
  }

  Future<void> putAll(List<SyncQueueItem> items) async {
    if (items.isEmpty) return;
    await _db.syncQueueBox.putAll({for (final i in items) i.id: i});
    _db.notify(DbStore.syncQueue);
  }

  Future<void> deleteByIds(Iterable<String> ids) async {
    final list = ids.toList();
    if (list.isEmpty) return;
    await _db.syncQueueBox.deleteAll(list);
    _db.notify(DbStore.syncQueue);
  }

  Future<void> markSynced({
    required Iterable<String> ids,
    required String batchId,
  }) async {
    final now = DateTime.now();
    final updates = <String, SyncQueueItem>{};
    for (final id in ids) {
      final item = _db.syncQueueBox.get(id);
      if (item == null) continue;
      updates[id] = item.copyWith(
        status: SyncState.synced,
        attempts: item.attempts + 1,
        clearLastError: true,
        clearNextAttemptAt: true,
        syncedAt: now,
        updatedAt: now,
        batchId: batchId,
        conflictFields: const <String>[],
      );
    }
    await putAll(updates.values.toList());
    // `serverUpdatedAt` n'est pas stocké sur l'item : l'appelant propage
    // l'horodatage serveur aux entités via [applySyncedState], source unique
    // de vérité pour le Last-Write-Wins.
  }

  /// Échec : la tentative est comptée et la date de réessai est décalée par un
  /// **backoff exponentiel plafonné** (2 s, 4 s, 8 s, … 16 min).
  Future<void> markError({
    required String itemId,
    required String error,
    String? batchId,
    DateTime? retryAt,
  }) async {
    final item = _db.syncQueueBox.get(itemId);
    if (item == null) return;
    final now = DateTime.now();
    final attempts = item.attempts + 1;
    await put(
      item.copyWith(
        status: SyncState.error,
        attempts: attempts,
        lastError: _truncate(error),
        updatedAt: now,
        batchId: batchId,
        nextAttemptAt: retryAt ?? backoffFor(attempts),
      ),
    );
  }

  /// Date du prochain essai pour `attempts` échecs : 2 s, 4 s, 8 s … plafonnée
  /// à 16 min (au-delà, le filet périodique et la reprise d'app suffisent).
  static DateTime backoffFor(int attempts, {DateTime? from}) {
    const base = Duration(seconds: 2);
    const ceiling = Duration(minutes: 16);
    var delay = base * (1 << (attempts - 1).clamp(0, 20));
    if (delay > ceiling) delay = ceiling;
    return (from ?? DateTime.now()).toUtc().add(delay);
  }

  /// Annule le backoff et l'échec d'un item (réessai manuel).
  Future<void> resetForRetry(String itemId) async {
    final item = _db.syncQueueBox.get(itemId);
    if (item == null || item.status == SyncState.synced) return;
    await put(
      item.copyWith(
        status: SyncState.pending,
        attempts: 0,
        clearLastError: true,
        clearNextAttemptAt: true,
        updatedAt: DateTime.now(),
      ),
    );
  }

  /// Marque un conflit (l'entité sera poussée en `conflict` pour arbitrage).
  Future<void> markConflict({
    required String itemId,
    required List<String> fields,
    String? message,
  }) async {
    final item = _db.syncQueueBox.get(itemId);
    if (item == null) return;
    await put(
      item.copyWith(
        status: SyncState.error,
        syncStatus: SyncStatus.conflict,
        conflictFields: fields,
        lastError: message ?? 'Écriture concurrente détectée.',
        updatedAt: DateTime.now(),
        clearNextAttemptAt: true,
      ),
    );
  }

  Future<void> clearSynced() async {
    final syncedIds = _db.syncQueueBox.values
        .where((item) => item.status == SyncState.synced)
        .map((item) => item.id)
        .toList();
    if (syncedIds.isEmpty) return;
    await _db.syncQueueBox.deleteAll(syncedIds);
    _db.notify(DbStore.syncQueue);
  }

  Stream<List<SyncQueueItem>> watchAll() async* {
    yield getAll();
    // `yield*` (et non `await for`) : un `await for` en attente ne se
    // laisse pas annuler, ce qui bloque `dispose()` de ses abonnés.
    yield* _db.watch(DbStore.syncQueue).map((_) => getAll());
  }

  // ---------------------------------------------------------------------------
  // Projection des métadonnées sur les entités
  // ---------------------------------------------------------------------------

  /// Propage l'état « synchronisé » aux entités métier.
  Future<void> applySyncedState({
    required SyncEntityType entityType,
    required Iterable<String> entityIds,
    required DateTime syncedAt,
  }) =>
      _patchEntities(
        entityType,
        entityIds,
        (meta) => meta.copyWith(revision: meta.revision + 1).markSynced(
          serverUpdatedAt: syncedAt.toUtc(),
        ),
      );

  /// Propage l'état d'erreur : les métadonnées restent `pending_*` (la donnée
  /// n'est pas perdue) mais la pastille passe en erreur pour l'utilisateur.
  Future<void> applyErrorState({
    required SyncEntityType entityType,
    required Iterable<String> entityIds,
  }) async {
    for (final id in entityIds) {
      await applyPendingState(entityType: entityType, entityId: id);
    }
  }

  /// Propage l'état « en attente » (écriture locale non confirmée).
  Future<void> applyPendingState({
    required SyncEntityType entityType,
    required String entityId,
    required SyncStatus status,
  }) =>
      _patchEntities(
        entityType,
        <String>[entityId],
        (meta) => meta.copyWith(status: status),
      );

  /// Applique un enregistrement **distant** (résultat de pull) : remplace la
  /// version locale, ou la marque supprimée si le serveur la déclare telle.
  ///
  /// Le verdict (`shouldApply`) est rendu par la politique de conflits : une
  /// saisie locale non envoyée n'est jamais écrasée.
  Future<void> applyRemote({
    required SyncEntityType entityType,
    required Object entity,
  }) async {
    await _putEntity(entityType, entity);
    _db.notify(_storeOf(entityType));
  }

  Future<void> deleteEntity({
    required SyncEntityType entityType,
    required String entityId,
  }) async {
    switch (entityType) {
      case SyncEntityType.attendance:
        await _db.attendanceBox.delete(entityId);
      case SyncEntityType.transaction:
        await _db.transactionBox.delete(entityId);
      case SyncEntityType.player:
        await _db.playerBox.delete(entityId);
    }
    _db.notify(_storeOf(entityType));
  }

  /// Charge une entité par identifiant (utilisé par le pull et les conflits).
  Object? entityById(SyncEntityType entityType, String id) {
    switch (entityType) {
      case SyncEntityType.attendance:
        return _db.attendanceBox.get(id);
      case SyncEntityType.transaction:
        return _db.transactionBox.get(id);
      case SyncEntityType.player:
        return _db.playerBox.get(id);
    }
  }

  /// Toutes les entités d'un type, tombstones et conflits compris.
  List<Object> entitiesOf(SyncEntityType entityType) {
    switch (entityType) {
      case SyncEntityType.attendance:
        return _db.attendanceBox.values.toList();
      case SyncEntityType.transaction:
        return _db.transactionBox.values.toList();
      case SyncEntityType.player:
        return _db.playerBox.values.toList();
    }
  }

  Future<void> _putEntity(SyncEntityType entityType, Object entity) async {
    switch (entityType) {
      case SyncEntityType.attendance:
        final entry = entity as AttendanceEntry;
        await _db.attendanceBox.put(entry.id, entry);
      case SyncEntityType.transaction:
        final tx = entity as FinancialTransaction;
        await _db.transactionBox.put(tx.id, tx);
      case SyncEntityType.player:
        final player = entity as Player;
        await _db.playerBox.put(player.id, player);
    }
  }

  Future<void> _patchEntities(
    SyncEntityType entityType,
    Iterable<String> ids,
    SyncMeta Function(SyncMeta meta) update,
  ) async {
    final targets = ids.toSet();
    if (targets.isEmpty) return;

    switch (entityType) {
      case SyncEntityType.attendance:
        final updates = <String, AttendanceEntry>{};
        for (final entry in _db.attendanceBox.values) {
          if (targets.contains(entry.id)) {
            updates[entry.id] = entry.withMeta(update(entry.meta))
                as AttendanceEntry;
          }
        }
        if (updates.isNotEmpty) {
          await _db.attendanceBox.putAll(updates);
          _db.notify(DbStore.attendance);
        }
      case SyncEntityType.transaction:
        final updates = <String, FinancialTransaction>{};
        for (final tx in _db.transactionBox.values) {
          if (targets.contains(tx.id)) {
            updates[tx.id] =
                tx.withMeta(update(tx.meta)) as FinancialTransaction;
          }
        }
        if (updates.isNotEmpty) {
          await _db.transactionBox.putAll(updates);
          _db.notify(DbStore.transactions);
        }
      case SyncEntityType.player:
        final updates = <String, Player>{};
        for (final player in _db.playerBox.values) {
          if (targets.contains(player.id)) {
            updates[player.id] = player.withMeta(update(player.meta)) as Player;
          }
        }
        if (updates.isNotEmpty) {
          await _db.playerBox.putAll(updates);
          _db.notify(DbStore.players);
        }
    }
  }

  DbStore _storeOf(SyncEntityType entityType) {
    switch (entityType) {
      case SyncEntityType.attendance:
        return DbStore.attendance;
      case SyncEntityType.transaction:
        return DbStore.transactions;
      case SyncEntityType.player:
        return DbStore.players;
    }
  }

  static String _entityKey(SyncEntityType type, String entityId) =>
      '${type.code}:$entityId';

  static int _bySequence(SyncQueueItem a, SyncQueueItem b) {
    final bySeq = a.seq.compareTo(b.seq);
    if (bySeq != 0) return bySeq;
    return a.createdAt.compareTo(b.createdAt);
  }

  int _sequenceOf(SyncQueueItem item, List<SyncQueueItem> ordered) {
    for (var i = 0; i < ordered.length; i++) {
      if (ordered[i].id == item.id) return i + 1;
    }
    return ordered.length + 1;
  }

  /// Donne une séquence aux items d'une version antérieure (sans les écrire).
  void _ensureSequences(List<SyncQueueItem> items) {
    if (items.every((item) => item.seq > 0)) return;
    items.sort(
      (a, b) => a.createdAt.compareTo(b.createdAt),
    );
    for (var i = 0; i < items.length; i++) {
      if (items[i].seq == 0) {
        items[i] = items[i].copyWith(seq: i + 1);
      }
    }
  }

  String _truncate(String value) =>
      value.length <= 400 ? value : '${value.substring(0, 400)}…';
}
