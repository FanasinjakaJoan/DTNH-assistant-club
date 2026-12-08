import '../core/errors/app_exception.dart';
import '../data/local/dao/sync_queue_dao.dart';
import '../data/local/dao/sync_state_dao.dart';
import '../data/remote/apps_script_client.dart';
import '../data/remote/sync_payloads.dart';
import '../data/remote/sync_transport_models.dart';
import '../domain/entities/attendance_entry.dart';
import '../domain/entities/financial_transaction.dart';
import '../domain/entities/player.dart';
import '../domain/entities/sync_metadata.dart';
import '../domain/enums/sync_enums.dart';
import '../domain/repositories/settings_repository.dart';
import '../domain/repositories/sync_queue_repository.dart';
import '../domain/sync/conflict_policy.dart';
import 'sync_engine.dart';

/// Résultat du service de pull, pour les logs et l'UI.
class PullReport {
  const PullReport({
    required this.fetched,
    required this.applied,
    required this.skipped,
    required this.conflicts,
    required this.deletions,
    this.serverTime,
    this.hasMore = false,
    this.error,
    this.skippedReason,
  });

  final int fetched;
  final int applied;
  final int skipped;
  final int conflicts;
  final int deletions;
  final DateTime? serverTime;
  final bool hasMore;
  final String? error;

  /// Renseigné quand le pull n'est pas supporté par la cible (Apps Script).
  final String? skippedReason;

  bool get isSupported => skippedReason == null;

  static PullReport unsupported(String reason) => PullReport(
        fetched: 0,
        applied: 0,
        skipped: 0,
        conflicts: 0,
        deletions: 0,
        skippedReason: reason,
      );

  @override
  String toString() => 'PullReport(fetched: $fetched, applied: $applied, '
      'skipped: $skipped, conflicts: $conflicts, deletions: $deletions)';
}

/// Service de synchronisation **descendante** (serveur -> local).
///
/// ### Delta sync
///
/// Le curseur (`since` + `cursor`) est persisté dans `sync_state_v1` **après**
/// application des enregistrements : si l'application est tuée en plein pull,
/// le prochain démarrage rejoue les mêmes pages au lieu de les sauter.
///
/// ### Règles d'application
///
/// 1. Une entité dont une **écriture locale n'est pas poussée** n'est jamais
///    écrasée (`ConflictPolicy.shouldApplyRemote`) : c'est la garantie « le pull
///    n'efface pas le travail hors-ligne ».
/// 2. Un enregistrement serveur `is_deleted` devient un **tombstone local**
///    (`meta.isDeleted`) : il disparaît de l'interface, sans perdre la trace.
/// 3. En cas de conflit réel (les deux côtés ont bougé), la politique LWW
///    tranche et les champs en conflit sont **signalés** à l'utilisateur.
class PullService {
  PullService({
    required SyncQueueRepository queue,
    required SyncQueueDao entities,
    required SyncStateDao state,
    required AppsScriptClient client,
    required SettingsRepository settings,
    ConflictPolicy policy = const ConflictPolicy(),
  })  : _queue = queue,
        _entities = entities,
        _state = state,
        _client = client,
        _settings = settings,
        _policy = policy;

  final SyncQueueRepository _queue;
  final SyncQueueDao _entities;
  final SyncStateDao _state;
  final AppsScriptClient _client;
  final SettingsRepository _settings;
  final ConflictPolicy _policy;

  /// Taille de page demandée au serveur.
  static const int pageSize = 500;

  /// Hauteur maximale de pages par passage (borne le temps et la batterie).
  static const int maxPages = 5;

  /// `true` si la cible active sait faire un pull.
  bool get isSupported => _settings.current.syncTarget.supportsPull;

  /// Exécute un pull de delta.
  ///
  /// [full] ignore le curseur et repart de l'origine : utilisé après un
  /// arbitrage de conflit « version serveur » pour réappliquer l'état distant.
  Future<PullReport> pull({bool full = false}) async {
    final settings = _settings.current;
    if (!settings.syncTarget.supportsPull) {
      return PullReport.unsupported(
        'La cible « ${settings.syncTargetLabel} » ne gère pas encore la '
        'synchronisation descendante (pull). Les saisies locales restent '
        'protégées localement.',
      );
    }

    final persisted = _state.read();
    var fetched = 0;
    var applied = 0;
    var skipped = 0;
    var conflicts = 0;
    var deletions = 0;
    final startWatermark = full
        ? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true)
        : (persisted.lastPulledAt ?? persisted.lastServerTime);
    var since = startWatermark;
    var cursor = full ? null : persisted.cursor;
    DateTime? serverTime = persisted.lastServerTime;
    var hasMore = false;

    // Point d'eau (watermark) : l'horodatage **le plus récent réellement reçu**.
    //
    // ⚠️ On ne persiste surtout pas `result.serverTime` comme borne du prochain
    // delta : c'est l'heure à laquelle le serveur a *traité* la requête, donc
    // postérieure aux lignes renvoyées. Une ligne écrite pendant la pagination
    // (ou pendant l'écriture locale de la page) disparaîtrait alors du delta
    // suivant — une perte silencieuse, exactement ce que le hors-ligne doit
    // exclure. La borne d'eau n'avance que sur des lignes effectivement lues,
    // et ne peut donc que rejouer un delta, jamais en sauter un.
    var watermark = since;

    try {
      for (var page = 0; page < maxPages; page++) {
        final result = await _client.pull(
          webhookUrl: settings.activeSyncUrl,
          secret: settings.activeSyncSecret,
          since: since,
          cursor: cursor,
          limit: pageSize,
        );
        final maxReceived = _maxUpdatedAt(result);
        final pageStats = await _applyPage(result);
        fetched += result.count;
        applied += pageStats.applied;
        skipped += pageStats.skipped;
        conflicts += pageStats.conflicts;
        deletions += pageStats.deletions;
        hasMore = result.hasMore;
        serverTime = result.serverTime ?? serverTime;
        cursor = result.cursor;
        if (maxReceived != null &&
            (watermark == null || maxReceived.isAfter(watermark))) {
          watermark = maxReceived;
        }
        if (!result.hasMore) break;
      }

      final stamped = serverTime ?? DateTime.now().toUtc();
      // Si la pagination n'est pas terminée, on garde le curseur : le prochain
      // passage reprend exactement à la page suivante.
      final nextSince = hasMore ? startWatermark : (watermark ?? since);
      await _state.recordPullSuccess(
        serverTime: nextSince ?? stamped,
        applied: applied,
        cursor: cursor,
      );
      return PullReport(
        fetched: fetched,
        applied: applied,
        skipped: skipped,
        conflicts: conflicts,
        deletions: deletions,
        serverTime: stamped,
        hasMore: hasMore,
      );
    } on Object catch (error) {
      final message = error is AppException
          ? error.message
          : 'Pull impossible : $error';
      await _state.recordPullFailure(message);
      return PullReport(
        fetched: fetched,
        applied: applied,
        skipped: skipped,
        conflicts: conflicts,
        deletions: deletions,
        error: message,
      );
    }
  }

  /// Horodatage le plus récent d'une page (tous types confondus), ou `null` si
  /// la page ne porte aucune date exploitable.
  static DateTime? _maxUpdatedAt(PullPage page) {
    DateTime? max;
    for (final rows in page.records.values) {
      for (final row in rows) {
        final at = _remoteUpdatedAtOrNull(row);
        if (at == null) continue;
        if (max == null || at.isAfter(max)) max = at;
      }
    }
    return max;
  }

  /// Applique une page d'enregistrements distants.
  Future<_PageStats> _applyPage(PullPage page) async {
    var applied = 0;
    var skipped = 0;
    var conflicts = 0;
    var deletions = 0;

    for (final entry in page.records.entries) {
      for (final row in entry.value) {
        final outcome = await _applyRecord(entry.key, row);
        applied += outcome.applied ? 1 : 0;
        skipped += outcome.skipped ? 1 : 0;
        conflicts += outcome.conflict ? 1 : 0;
        deletions += outcome.deleted ? 1 : 0;
      }
    }
    return _PageStats(
      applied: applied,
      skipped: skipped,
      conflicts: conflicts,
      deletions: deletions,
    );
  }

  Future<_RecordOutcome> _applyRecord(
    SyncEntityType entityType,
    Map<String, dynamic> row,
  ) async {
    final remoteId = _remoteId(row);
    if (remoteId == null) return const _RecordOutcome.skipped();
    final remoteAt = _remoteUpdatedAt(row);
    final remoteDeleted = _isRemoteDeleted(row);

    final local = _entities.entityById(entityType, remoteId);
    final localMeta = _metaOf(local);

    if (local == null) {
      if (remoteDeleted) {
        // Suppression d'une ligne inconnue : rien à faire localement.
        return const _RecordOutcome.progress(deleted: true);
      }
      final entity = _decode(entityType, row, _remoteMeta(remoteId, remoteAt));
      if (entity == null) return const _RecordOutcome.skipped();
      await _entities.applyRemote(entityType: entityType, entity: entity);
      return const _RecordOutcome.progress(applied: true);
    }

    final shouldApply = _policy.shouldApplyRemote(
      local: localMeta,
      remoteUpdatedAt: remoteAt,
      remoteRevision: _remoteRevision(row),
    );
    if (!shouldApply) {
      // Le serveur n'a rien de plus récent : on garde la version locale,
      // qui partira au prochain push.
      return _RecordOutcome.progress(
        skipped: true,
        conflict: localMeta.hasConflict,
      );
    }

    if (remoteDeleted) {
      final tombstone = localMeta.copyWith(
        isDeleted: true,
        localUpdatedAt: remoteAt,
        serverUpdatedAt: remoteAt,
      ).markSynced(serverUpdatedAt: remoteAt);
      await _entities.applyRemote(
        entityType: entityType,
        entity: _withMeta(entityType, local, tombstone),
      );
      return const _RecordOutcome.progress(applied: true, deleted: true);
    }

    final hadPendingWork = localMeta.hasPendingWork;
    final meta = _remoteMeta(remoteId, remoteAt, source: localMeta);
    final entity = _decode(entityType, row, meta);
    if (entity == null) return _RecordOutcome.progress(skipped: true);

    await _entities.applyRemote(entityType: entityType, entity: entity);
    return _RecordOutcome.progress(
      applied: true,
      conflict: hadPendingWork && _policy.fieldLevelMerge,
    );
  }

  SyncMeta _remoteMeta(
    String id,
    DateTime remoteAt, {
    SyncMeta? source,
  }) {
    final base = source ?? SyncMeta.localOnly(remoteAt);
    return base
        .copyWith(
          isDeleted: false,
          revision: base.revision + 1,
          conflictFields: const <String>[],
        )
        .markSynced(serverUpdatedAt: remoteAt, revision: base.revision + 1);
  }

  SyncMeta _metaOf(Object? entity) {
    if (entity is AttendanceEntry) return entity.meta;
    if (entity is FinancialTransaction) return entity.meta;
    if (entity is Player) return entity.meta;
    return SyncMeta.localOnly(DateTime.now());
  }

  Object _withMeta(SyncEntityType type, Object entity, SyncMeta meta) {
    switch (type) {
      case SyncEntityType.attendance:
        return (entity as AttendanceEntry).withMeta(meta);
      case SyncEntityType.transaction:
        return (entity as FinancialTransaction).withMeta(meta);
      case SyncEntityType.player:
        return (entity as Player).withMeta(meta);
    }
  }

  Object? _decode(
    SyncEntityType type,
    Map<String, dynamic> row,
    SyncMeta meta,
  ) {
    switch (type) {
      case SyncEntityType.attendance:
        return SyncPayloads.attendanceFromRemote(row, meta);
      case SyncEntityType.transaction:
        return SyncPayloads.transactionFromRemote(row, meta);
      case SyncEntityType.player:
        return SyncPayloads.playerFromRemote(row, meta);
    }
  }

  static String? _remoteId(Map<String, dynamic> row) {
    final value = row['id'];
    final text = value?.toString().trim();
    return (text == null || text.isEmpty) ? null : text;
  }

  static DateTime _remoteUpdatedAt(Map<String, dynamic> row) =>
      _remoteUpdatedAtOrNull(row) ?? DateTime.now().toUtc();

  /// Version nullable : utilisée pour le point d'eau, où une date absente doit
  /// **ne pas** être remplacée par « maintenant » (sinon le delta suivant
  /// sauterait tout ce qui a été écrit entre-temps).
  static DateTime? _remoteUpdatedAtOrNull(Map<String, dynamic> row) {
    for (final key in <String>['updated_at', 'updatedAt', 'server_updated_at']) {
      final value = row[key];
      if (value == null) continue;
      final parsed = DateTime.tryParse(value.toString());
      if (parsed != null) return parsed.toUtc();
    }
    return null;
  }

  static int _remoteRevision(Map<String, dynamic> row) {
    final value = row['revision'];
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  static bool _isRemoteDeleted(Map<String, dynamic> row) {
    final raw = row['is_deleted'] ?? row['deleted'] ?? row['isDeleted'];
    if (raw is bool) return raw;
    return raw?.toString() == 'true';
  }
}

class _PageStats {
  const _PageStats({
    required this.applied,
    required this.skipped,
    required this.conflicts,
    required this.deletions,
  });

  final int applied;
  final int skipped;
  final int conflicts;
  final int deletions;
}

class _RecordOutcome {
  const _RecordOutcome({
    this.applied = false,
    this.skipped = false,
    this.conflict = false,
    this.deleted = false,
  });

  const _RecordOutcome.skipped()
      : applied = false,
        skipped = true,
        conflict = false,
        deleted = false;

  factory _RecordOutcome.progress({
    bool applied = false,
    bool skipped = false,
    bool conflict = false,
    bool deleted = false,
  }) =>
      _RecordOutcome(
        applied: applied,
        skipped: skipped,
        conflict: conflict,
        deleted: deleted,
      );

  final bool applied;
  final bool skipped;
  final bool conflict;
  final bool deleted;
}
