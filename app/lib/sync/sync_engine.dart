import 'package:uuid/uuid.dart';

import '../core/errors/app_exception.dart';
import '../data/local/dao/sync_state_dao.dart';
import '../data/remote/apps_script_client.dart';
import '../domain/entities/sync_metadata.dart';
import '../domain/enums/sync_enums.dart';
import '../domain/repositories/settings_repository.dart';
import '../domain/repositories/sync_queue_repository.dart';
import 'pull_service.dart';

/// Compte-rendu d'un passage de synchronisation (affiché dans l'UI et les logs).
class SyncReport {
  const SyncReport({
    required this.attempted,
    required this.succeeded,
    required this.failed,
    required this.completedAt,
    this.pulled = 0,
    this.pullDeletions = 0,
    this.pullConflicts = 0,
    this.pulledAt,
    this.message,
    this.error,
    this.remaining = 0,
    this.phase = SyncPhase.push,
  });

  final int attempted;
  final int succeeded;
  final int failed;
  final DateTime completedAt;

  /// Éléments appliqués depuis le serveur (phase pull).
  final int pulled;

  /// Tombstones appliqués depuis le serveur.
  final int pullDeletions;

  /// Conflits détectés (fusionnés ou signalés).
  final int pullConflicts;

  /// `serverTime` du delta appliqué.
  final DateTime? pulledAt;

  final String? message;
  final String? error;

  /// Nombre d'items encore en attente après ce lot.
  final int remaining;

  /// Phase atteinte (utile aux logs et à l'UI).
  final SyncPhase phase;

  bool get isSuccess => error == null && failed == 0;

  bool get isEmpty => attempted == 0 && pulled == 0;

  int get totalChanges => succeeded + pulled;

  SyncReport copyWith({
    int? pulled,
    int? pullDeletions,
    int? pullConflicts,
    DateTime? pulledAt,
    String? error,
    String? message,
    int? remaining,
    SyncPhase? phase,
  }) =>
      SyncReport(
        attempted: attempted,
        succeeded: succeeded,
        failed: failed,
        completedAt: completedAt,
        pulled: pulled ?? this.pulled,
        pullDeletions: pullDeletions ?? this.pullDeletions,
        pullConflicts: pullConflicts ?? this.pullConflicts,
        pulledAt: pulledAt ?? this.pulledAt,
        message: message ?? this.message,
        error: error ?? this.error,
        remaining: remaining ?? this.remaining,
        phase: phase ?? this.phase,
      );

  static SyncReport idle() => SyncReport(
        attempted: 0,
        succeeded: 0,
        failed: 0,
        completedAt: DateTime.now(),
        message: 'Rien à synchroniser',
      );

  @override
  String toString() =>
      'SyncReport(attempted: $attempted, ok: $succeeded, ko: $failed, '
      'pulled: $pulled, remaining: $remaining, error: $error)';
}

/// Phase du cycle de synchronisation.
enum SyncPhase { idle, push, pull, done }

/// Moteur de synchronisation **bidirectionnel** : outbox + delta pull.
///
/// ### Phase 1 — Push (local -> serveur)
///
/// 1. lit la configuration (cible active, URL, secret) ;
/// 2. récupère les N items dus (`pendingBatch` : FIFO par séquence, backoff
///    expiré, dépendances satisfaites) ;
/// 3. construit un lot **hétérogène** (présences + transactions + joueurs) avec
///    une clé d'idempotence par lot (`X-Idempotency-Key`) ;
/// 4. POST unique vers la cible active (Edge Function Supabase ou Apps Script —
///    même contrat JSON) ;
/// 5. marque chaque item `SYNCED` ou `ERROR` selon la réponse **par item**, et
///    fixe la date du prochain essai (backoff exponentiel 2 s → 16 min) ;
/// 6. propage l'état aux entités (pastille dans les listes) et horodate les
///    métadonnées (`serverUpdatedAt`).
///
/// ### Phase 2 — Pull (serveur -> local)
///
/// Voir [PullService] : delta depuis `lastPulledAt`, jamais d'écrasement d'une
/// saisie locale non envoyée, tombstones distants appliqués.
///
/// Aucune exception de transport ne remonte sans avoir d'abord incrémenté le
/// compteur de tentatives : rien ne peut être perdu silencieusement.
class SyncEngine {
  SyncEngine({
    required SyncQueueRepository queue,
    required AppsScriptClient client,
    required SettingsRepository settings,
    SyncStateDao? syncState,
    PullService? pullService,
    Uuid uuid = const Uuid(),
    DateTime Function() clock = DateTime.now,
  })  : _queue = queue,
        _client = client,
        _settings = settings,
        _syncState = syncState,
        _pullService = pullService,
        _uuid = uuid,
        _clock = clock;

  final SyncQueueRepository _queue;
  final AppsScriptClient _client;
  final SettingsRepository _settings;
  final SyncStateDao? _syncState;
  final PullService? _pullService;
  final Uuid _uuid;
  final DateTime Function() _clock;

  /// Dernier essai de récupération de configuration (anti-rebond).
  DateTime? _lastRecoveryAt;

  /// Le serveur a répondu, mais le club n'utilise pas Google Sheets.
  bool _clubHasNoSheets = false;

  /// Nombre maximum de tentatives avant passage en `ERROR` définitif
  /// (l'item reste réessayable manuellement depuis l'écran Synchro).
  static const int maxAttempts = 8;

  /// Taille d'un lot : compromis entre latence serveur (~1-3 s) et taille de
  /// payload (un pointage de 15 joueurs => 15 items).
  static const int defaultBatchSize = 80;

  /// Transport HTTP partagé (le moniteur de connectivité utilise le même).
  AppsScriptClient get client => _client;

  /// `true` si la cible active sait servir un delta (pull).
  bool get supportsPull =>
      _pullService != null && _settings.current.syncTarget.supportsPull;

  /// Synchronisation complète : push puis pull.
  ///
  /// Le pull n'efface jamais une écriture non poussée ; un échec de pull ne
  /// masque pas un push réussi (le rapport porte les deux).
  Future<SyncReport> synchronize({
    int batchSize = defaultBatchSize,
    bool force = false,
  }) async {
    final push = await pushPending(batchSize: batchSize, force: force);
    final pullService = _pullService;
    if (pullService == null || !_settings.current.syncTarget.supportsPull) {
      return push.copyWith(phase: SyncPhase.done);
    }
    final pull = await pullService.pull();
    final message = _combinedMessage(push, pull);
    return push.copyWith(
      pulled: pull.applied,
      pullDeletions: pull.deletions,
      pullConflicts: pull.conflicts,
      pulledAt: pull.serverTime,
      message: message,
      phase: SyncPhase.done,
    );
  }

  String _combinedMessage(SyncReport push, PullReport pull) {
    final parts = <String>[];
    if (push.attempted > 0) {
      parts.add('${push.succeeded} envoyé(s)');
    }
    if (pull.applied > 0) {
      parts.add('${pull.applied} reçu(s)');
    }
    if (pull.skipped > 0) {
      parts.add('${pull.skipped} conservé(s) en local');
    }
    if (parts.isEmpty) return push.message ?? 'Tout est à jour';
    return parts.join(' · ');
  }

  Future<SyncReport> pushPending({
    int batchSize = defaultBatchSize,
    bool force = false,
  }) async {
    final settings = _settings.current;
    final target = settings.syncTargetLabel;

    if (!settings.hasSyncTarget) {
      // Dernier recours avant d'échouer : si une session Google existe, on
      // (re)demande la configuration du club — c'est exactement le scénario
      // « il suffit de se connecter ».
      final recovered = await _recoverConfiguration();
      if (recovered) {
        return pushPending(batchSize: batchSize, force: force);
      }
      throw SyncConfigurationException(
        _clubHasNoSheets
            ? 'Ce club ne synchronise pas vers Google Sheets (cible '
                '« $target » sans URL). Choisissez la cible « Supabase » dans '
                'Réglages > Synchronisation — elle fonctionne sans saisie.'
            : 'Synchronisation non configurée : aucune URL pour la cible '
                '« $target ». Connectez-vous avec Google (la configuration '
                'du club est alors récupérée automatiquement) ou renseignez '
                'l\'URL dans Réglages > Synchronisation.',
      );
    }

    final items = await _queue.pendingBatch(
      limit: batchSize,
      maxAttempts: maxAttempts,
      now: _clock(),
      force: force,
    );

    if (items.isEmpty) {
      await _settings.recordSyncSuccess(_clock());
      return SyncReport.idle();
    }

    final batchId = _uuid.v4();
    final entries =
        items.map((item) => SheetBatchEntry(item: item)).toList(growable: false);

    SheetBatchResponse response;
    try {
      response = await _client.sendBatch(
        webhookUrl: settings.activeSyncUrl,
        secret: settings.activeSyncSecret,
        deviceId: settings.deviceId,
        batchId: batchId,
        entries: entries,
      );
    } on AppException catch (error) {
      // Échec global : on incrémente les tentatives pour déclencher le backoff
      // exponentiel. Les métadonnées restent `pending_*` : la donnée est
      // toujours là, seule la pastille passe en erreur.
      final failedByType = <SyncEntityType, List<String>>{};
      for (final item in items) {
        await _queue.markError(
          itemId: item.id,
          error: error.message,
          batchId: batchId,
        );
        failedByType
            .putIfAbsent(item.entityType, () => <String>[])
            .add(item.entityId);
      }
      for (final entry in failedByType.entries) {
        await _queue.applyErrorState(
          entityType: entry.key,
          entityIds: entry.value,
        );
      }
      await _settings.recordSyncFailure(error.message);
      final remaining = (await _queue.counters()).outstanding;
      return SyncReport(
        attempted: items.length,
        succeeded: 0,
        failed: items.length,
        completedAt: _clock(),
        error: error.message,
        remaining: remaining,
        phase: SyncPhase.push,
      );
    }

    // Succès partiel : on traite item par item.
    final okIds = <String>[];
    final okEntities = <SyncEntityType, List<String>>{};
    final koEntities = <SyncEntityType, List<String>>{};
    final errorMessages = <String>[];

    for (final item in items) {
      final result = response.resultFor(item.id);
      // Un serveur qui répond `ok: true` sans détail est considéré comme ayant
      // traité le lot : c'est le comportement de repli lorsque le serveur ne
      // renvoie pas de résultat par ligne.
      final treated = result?.ok ?? response.ok;
      if (treated) {
        okIds.add(item.id);
        okEntities
            .putIfAbsent(item.entityType, () => <String>[])
            .add(item.entityId);
      } else {
        final message = result?.error ?? 'Ligne refusée par le serveur';
        errorMessages.add(message);
        await _queue.markError(
          itemId: item.id,
          error: message,
          batchId: batchId,
        );
        koEntities
            .putIfAbsent(item.entityType, () => <String>[])
            .add(item.entityId);
      }
    }

    final serverTime = response.serverTime ?? _clock();
    if (okIds.isNotEmpty) {
      await _queue.markSynced(itemIds: okIds, batchId: batchId);
      for (final entry in okEntities.entries) {
        await _queue.applySyncedState(
          entityType: entry.key,
          entityIds: entry.value,
          syncedAt: serverTime,
        );
      }
      await _syncState?.recordPushSuccess(serverTime);
    }
    for (final entry in koEntities.entries) {
      await _queue.applyErrorState(
        entityType: entry.key,
        entityIds: entry.value,
      );
    }

    final remaining = (await _queue.counters()).outstanding;

    if (okIds.isEmpty && items.isNotEmpty) {
      final message = errorMessages.isEmpty
          ? 'Toutes les lignes ont été refusées par le serveur.'
          : errorMessages.first;
      await _settings.recordSyncFailure(message);
      return SyncReport(
        attempted: items.length,
        succeeded: 0,
        failed: items.length,
        completedAt: _clock(),
        error: message,
        remaining: remaining,
        phase: SyncPhase.push,
      );
    }

    await _settings.recordSyncSuccess(serverTime);
    return SyncReport(
      attempted: items.length,
      succeeded: okIds.length,
      failed: items.length - okIds.length,
      completedAt: _clock(),
      message: remaining > 0
          ? '${okIds.length} élément(s) synchronisé(s) vers $target, '
              '$remaining restant(s)'
          : '${okIds.length} élément(s) synchronisé(s) vers $target',
      remaining: remaining,
      phase: SyncPhase.push,
    );
  }

  /// Vide la file en enchaînant les lots (bouton « Synchroniser maintenant »).
  Future<SyncReport> drain({
    int maxBatches = 10,
    bool includePull = true,
    bool force = false,
  }) async {
    var attempted = 0;
    var succeeded = 0;
    var failed = 0;
    var remaining = 0;
    String? lastMessage;
    String? lastError;
    DateTime? completedAt;

    for (var batch = 0; batch < maxBatches; batch++) {
      final report = await pushPending(force: force);
      attempted += report.attempted;
      succeeded += report.succeeded;
      failed += report.failed;
      remaining = report.remaining;
      lastMessage = report.message ?? lastMessage;
      lastError = report.error ?? lastError;
      completedAt = report.completedAt;
      if (report.attempted == 0) break;
      if (report.succeeded == 0) break; // tout échoue : inutile d'insister
    }

    final aggregated = SyncReport(
      attempted: attempted,
      succeeded: succeeded,
      failed: failed,
      completedAt: completedAt ?? _clock(),
      message: lastMessage,
      error: lastError,
      remaining: remaining,
      phase: SyncPhase.push,
    );

    final pullService = _pullService;
    if (!includePull ||
        pullService == null ||
        !_settings.current.syncTarget.supportsPull) {
      return aggregated.copyWith(phase: SyncPhase.done);
    }

    final pull = await pullService.pull();
    return aggregated.copyWith(
      pulled: pull.applied,
      pullDeletions: pull.deletions,
      pullConflicts: pull.conflicts,
      pulledAt: pull.serverTime,
      message: _combinedMessage(aggregated, pull),
      error: lastError ?? pull.error,
      phase: SyncPhase.done,
    );
  }

  /// Tente de récupérer la configuration du club, une seule fois par passage
  /// (anti-rebond de 60 s).
  ///
  /// Renvoie `true` si une URL de synchronisation est disponible après
  /// l'appel. Volontairement silencieux : c'est un chemin de secours.
  Future<bool> _recoverConfiguration() async {
    final now = _clock();
    if (_lastRecoveryAt != null &&
        now.difference(_lastRecoveryAt!) < const Duration(seconds: 60)) {
      return false;
    }
    _lastRecoveryAt = now;
    try {
      final client = _client;
      if (!await client.hasSession()) return false;
      final settings = _settings.current;
      final endpoint = settings.configEndpoint;
      if (endpoint.trim().isEmpty) return false;
      final club = await client.fetchClubConfig(
        webhookUrl: endpoint,
        secret: settings.configSecret,
      );
      _clubHasNoSheets = !club.hasSheets;
      if (!club.hasSheets) return false;
      await _settings.saveClubConfig(
        webhookUrl: club.webhookUrl ?? '',
        webhookSecret: club.webhookSecret ?? '',
        sheetId: club.sheetId,
      );
      return _settings.current.hasSyncTarget;
    } catch (_) {
      // Échec silencieux : l'appelant produit déjà un message explicite.
      return false;
    }
  }

  Future<String> testConnection() => _client.ping(
        webhookUrl: _settings.current.activeSyncUrl,
        secret: _settings.current.activeSyncSecret,
      );

  /// `true` s'il reste au moins un élément à envoyer (PENDING ou ERROR).
  ///
  /// Permet au planificateur de ne pas déclencher un passage inutile : sans ce
  /// filtre, le filet de sécurité périodique mettrait à jour `lastSyncAt` même
  /// quand rien n'a été envoyé, ce qui rendrait cet indicateur trompeur.
  Future<bool> hasOutstanding() async =>
      (await _queue.counters()).outstanding > 0;
}
