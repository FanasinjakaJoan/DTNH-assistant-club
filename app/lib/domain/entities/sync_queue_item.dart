import '../enums/sync_enums.dart';

/// Élément de la file d'attente de synchronisation (**outbox**).
///
/// Chaque écriture locale crée (ou **fusionne**) un item. Le moteur ne fait que
/// consommer cette file : si l'application est tuée ou le téléphone hors-ligne
/// pendant des jours, aucune donnée n'est perdue et rien n'est envoyé deux fois.
///
/// Un item porte trois informations qui rendent la file **transactionnelle** :
/// - [seq] donne l'ordre chronologique **strict** (un compteur monotone, plus
///   fiable que deux `DateTime.now()` identiques sur un téléphone rapide) ;
/// - [dependsOn] permet d'imposer qu'une entité (ex. un joueur) parte avant
///   celles qui la référencent (ex. un pointage) ;
/// - [idempotencyKey] voyage dans un en-tête HTTP : rejouer un lot après une
///   coupure ne crée jamais de doublon.
class SyncQueueItem {
  SyncQueueItem({
    required this.id,
    required this.entityType,
    required this.entityId,
    required this.operation,
    required this.payload,
    required this.createdAt,
    required this.updatedAt,
    this.seq = 0,
    this.status = SyncState.pending,
    this.syncStatus = SyncStatus.pendingCreate,
    this.attempts = 0,
    this.lastError,
    this.syncedAt,
    this.batchId,
    this.idempotencyKey,
    this.dependsOn = const <String>[],
    this.nextAttemptAt,
    this.conflictFields = const <String>[],
  });

  /// UUID de l'item de file (clé Hive et identifiant dans `results[]`).
  final String id;

  final SyncEntityType entityType;

  /// Identifiant de l'entité métier concernée (clé de coalescence).
  final String entityId;

  final SyncOperation operation;

  /// Charge utile JSON prête à être envoyée (champs nommés, pas de positions).
  final Map<String, dynamic> payload;

  final SyncState status;

  /// Statut détaillé persisté (`pending_create`, `pending_update`…).
  ///
  /// [status] reste la projection d'affichage : un seul statut, deux niveaux de
  /// lecture, pour ne pas casser l'écran Synchro existant.
  final SyncStatus syncStatus;

  /// Position dans la file (monotone, croissant) : l'ordre exact des mutations.
  final int seq;

  /// Identifiants d'items qui doivent être confirmés avant celui-ci.
  final List<String> dependsOn;

  /// Clé d'idempotence envoyée dans `X-Idempotency-Key` (une par item).
  final String? idempotencyKey;

  final int attempts;

  /// Date à partir de laquelle l'item redevient éligible (backoff exponentiel).
  final DateTime? nextAttemptAt;

  /// Dernier message d'erreur (technique ou renvoyé par le serveur).
  final String? lastError;

  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? syncedAt;

  /// Identifiant du lot d'envoi (traçabilité côté serveur).
  final String? batchId;

  /// Champs en conflit (fusion au niveau champ).
  final List<String> conflictFields;

  /// Onglet Google Sheets cible, dérivé du type d'entité.
  String get sheetName => entityType.sheetName;

  bool get isPending => syncStatus.isPending;

  bool get isConflict => syncStatus == SyncStatus.conflict;

  bool get canRetry => status != SyncState.synced;

  bool get isCreate => syncStatus == SyncStatus.pendingCreate;

  bool get isUpdate => syncStatus == SyncStatus.pendingUpdate;

  bool get isDelete => operation == SyncOperation.delete;

  /// Éligible à un envoi à l'instant [now] (backoff non expiré ?).
  bool isDue(DateTime now) =>
      nextAttemptAt == null || !nextAttemptAt!.isAfter(now);

  SyncQueueItem copyWith({
    SyncEntityType? entityType,
    String? entityId,
    SyncOperation? operation,
    Map<String, dynamic>? payload,
    SyncState? status,
    SyncStatus? syncStatus,
    int? seq,
    List<String>? dependsOn,
    String? idempotencyKey,
    int? attempts,
    String? lastError,
    bool clearLastError = false,
    DateTime? nextAttemptAt,
    bool clearNextAttemptAt = false,
    DateTime? createdAt,
    DateTime? updatedAt,
    DateTime? syncedAt,
    bool clearSyncedAt = false,
    String? batchId,
    List<String>? conflictFields,
  }) {
    return SyncQueueItem(
      id: id,
      entityType: entityType ?? this.entityType,
      entityId: entityId ?? this.entityId,
      operation: operation ?? this.operation,
      payload: payload ?? this.payload,
      status: status ?? this.status,
      syncStatus: syncStatus ?? this.syncStatus,
      seq: seq ?? this.seq,
      dependsOn: dependsOn ?? this.dependsOn,
      idempotencyKey: idempotencyKey ?? this.idempotencyKey,
      attempts: attempts ?? this.attempts,
      lastError: clearLastError ? null : (lastError ?? this.lastError),
      nextAttemptAt: clearNextAttemptAt
          ? null
          : (nextAttemptAt ?? this.nextAttemptAt),
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      syncedAt: clearSyncedAt ? null : (syncedAt ?? this.syncedAt),
      batchId: batchId ?? this.batchId,
      conflictFields: conflictFields ?? this.conflictFields,
    );
  }

  @override
  String toString() =>
      'SyncQueueItem(#$seq ${entityType.code}/$entityId, '
      '${syncStatus.code}, attempts: $attempts)';
}
