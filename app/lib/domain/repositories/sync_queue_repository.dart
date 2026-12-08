import '../entities/sync_metadata.dart';
import '../entities/sync_queue_item.dart';
import '../enums/sync_enums.dart';

/// Résultat agrégé de la file d'attente (compteurs pour l'écran Synchro).
class SyncQueueCounters {
  const SyncQueueCounters({
    this.pending = 0,
    this.error = 0,
    this.synced = 0,
    this.conflicts = 0,
    this.pendingCreate = 0,
    this.pendingUpdate = 0,
    this.pendingDelete = 0,
  });

  final int pending;
  final int error;
  final int synced;

  /// Conflits d'écriture en attente d'arbitrage.
  final int conflicts;

  /// Détail par nature de mutation (badges, écran Synchro).
  final int pendingCreate;
  final int pendingUpdate;
  final int pendingDelete;

  /// Tout ce qui n'est pas encore confirmé par le serveur (en attente **ou**
  /// en erreur) : c'est ce compteur qui pilote les badges de l'interface.
  int get outstanding => pending + error;

  /// En attente réelle (hors échecs et hors conflits).
  int get pendingOnly => pending - conflicts;

  bool get isEmpty => pending == 0 && synced == 0 && error == 0;

  bool get hasConflicts => conflicts > 0;

  SyncQueueCounters copyWith({
    int? pending,
    int? error,
    int? synced,
    int? conflicts,
    int? pendingCreate,
    int? pendingUpdate,
    int? pendingDelete,
  }) =>
      SyncQueueCounters(
        pending: pending ?? this.pending,
        error: error ?? this.error,
        synced: synced ?? this.synced,
        conflicts: conflicts ?? this.conflicts,
        pendingCreate: pendingCreate ?? this.pendingCreate,
        pendingUpdate: pendingUpdate ?? this.pendingUpdate,
        pendingDelete: pendingDelete ?? this.pendingDelete,
      );

  /// Construit les compteurs depuis une liste d'items (une seule lecture).
  factory SyncQueueCounters.fromItems(Iterable<SyncQueueItem> items) {
    var pending = 0;
    var error = 0;
    var synced = 0;
    var conflicts = 0;
    var creates = 0;
    var updates = 0;
    var deletes = 0;
    for (final item in items) {
      if (item.status == SyncState.synced) {
        synced++;
        continue;
      }
      if (item.syncStatus == SyncStatus.conflict) conflicts++;
      if (item.status == SyncState.error) {
        error++;
      } else {
        pending++;
      }
      switch (item.syncStatus) {
        case SyncStatus.pendingCreate:
          creates++;
        case SyncStatus.pendingUpdate:
          updates++;
        case SyncStatus.pendingDelete:
          deletes++;
        case SyncStatus.conflict:
        case SyncStatus.localOnly:
        case SyncStatus.synced:
          break;
      }
    }
    return SyncQueueCounters(
      pending: pending,
      error: error,
      synced: synced,
      conflicts: conflicts,
      pendingCreate: creates,
      pendingUpdate: updates,
      pendingDelete: deletes,
    );
  }
}

/// Mutation à enregistrer dans la file.
class SyncMutation {
  const SyncMutation({
    required this.entityType,
    required this.entityId,
    required this.payload,
    required this.status,
    this.operation = SyncOperation.upsert,
    this.dependsOn = const <String>[],
  });

  final SyncEntityType entityType;
  final String entityId;

  /// Charge utile **complète** (ce que le serveur doit écrire).
  final Map<String, dynamic> payload;

  /// Statut détaillé de l'entité (`pending_create`, `pending_update`…).
  final SyncStatus status;

  final SyncOperation operation;

  /// Entités qui doivent être confirmées avant celle-ci (ex. joueur -> pointage).
  final List<String> dependsOn;
}

/// Contrat de la file d'attente de synchronisation (outbox).
abstract interface class SyncQueueRepository {
  /// Ajoute — ou **fusionne** avec l'item existant — une mutation.
  ///
  /// Règles de fusion :
  /// - un `pending_create` modifié reste un `pending_create` (aucune requête
  ///   supplémentaire) ;
  /// - un `pending_update` redevient `pending_create` s'il s'avère que la
  ///   création n'était pas partie ;
  /// - un `pending_create` supprimé avant envoi **annule l'item** : rien ne
  ///   part, ni création ni suppression ;
  /// - un `pending_update` supprimé devient une suppression (`pending_delete`).
  Future<SyncQueueItem?> enqueue(SyncMutation mutation);

  /// Lot FIFO prêt à partir.
  ///
  /// [force] ignore le backoff individuel (`nextAttemptAt`) : c'est le cas
  /// d'une synchronisation **manuelle**, où le staff demande un essai immédiat.
  Future<List<SyncQueueItem>> pendingBatch({
    required int limit,
    int maxAttempts = 8,
    DateTime? now,
    bool force = false,
  });

  Stream<List<SyncQueueItem>> watchAll();

  /// Compteurs réactifs : émet à chaque écriture dans la file.
  ///
  /// Utilisé par le planificateur pour déclencher un envoi dès qu'une donnée
  /// est mise en file, sans que le staff ait à presser un bouton.
  Stream<SyncQueueCounters> watchCounters();

  Future<SyncQueueCounters> counters();

  Future<void> markSynced({
    required List<String> itemIds,
    required String batchId,
  });

  Future<void> markError({
    required String itemId,
    required String error,
    String? batchId,
    DateTime? retryAt,
  });

  Future<void> markConflict({
    required String itemId,
    required List<String> fields,
    String? message,
  });

  Future<void> resetForRetry(String itemId);

  /// Vérifie qu'un item est encore PENDING avant de marquer l'entité comme
  /// synchronisée (évite les courses entre deux envois concurrents).
  Future<SyncQueueItem?> findById(String itemId);

  /// Abandonne une mutation locale (l'utilisateur choisit la version serveur).
  Future<void> discard(String itemId);

  Future<void> clearSynced();

  /// Met à jour l'état de synchronisation des entités après un envoi réussi.
  Future<void> applySyncedState({
    required SyncEntityType entityType,
    required List<String> entityIds,
    required DateTime syncedAt,
  });

  Future<void> applyErrorState({
    required SyncEntityType entityType,
    required List<String> entityIds,
  });

  Future<void> applyPendingState({
    required SyncEntityType entityType,
    required String entityId,
    SyncStatus status = SyncStatus.pendingUpdate,
  });
}
