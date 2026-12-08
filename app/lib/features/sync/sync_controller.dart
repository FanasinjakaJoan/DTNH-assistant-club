import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/app_exception.dart';
import '../../di/providers.dart';
import '../../domain/entities/sync_metadata.dart';
import '../../domain/entities/sync_queue_item.dart';
import '../../domain/enums/sync_enums.dart';
import '../../domain/sync/auth_session_store.dart';
import '../../data/remote/sync_transport_models.dart';
import '../../sync/connectivity_monitor.dart';
import '../../sync/sync_engine.dart';
import '../../sync/sync_scheduler.dart';
import '../auth/auth_controller.dart';
import '../settings/settings_controller.dart';

/// État runtime de la synchronisation (volatile, non persisté).
class SyncRuntimeState {
  const SyncRuntimeState({
    this.isOnline = true,
    this.isSyncing = false,
    this.lastReport,
    this.lastError,
    this.linkStatus = LinkStatus.interfaceOnly,
    this.lastProbe,
    this.lastPullError,
  });

  /// Le serveur du club est-il réellement joignable (pas seulement le Wi-Fi) ?
  final bool isOnline;
  final bool isSyncing;
  final SyncReport? lastReport;
  final String? lastError;

  /// Diagnostic réseau complet (hors-ligne, portail captif, en ligne).
  final LinkStatus linkStatus;

  /// Dernier test de vie (latence, identité, heure serveur).
  final ServerPingResult? lastProbe;

  final String? lastPullError;

  bool get isOffline => linkStatus == LinkStatus.offline;

  /// Interface présente mais serveur muet.
  bool get isUnreachable => linkStatus == LinkStatus.unreachable;

  SyncRuntimeState copyWith({
    bool? isOnline,
    bool? isSyncing,
    SyncReport? lastReport,
    String? lastError,
    bool clearError = false,
    LinkStatus? linkStatus,
    ServerPingResult? lastProbe,
    String? lastPullError,
    bool clearPullError = false,
  }) {
    return SyncRuntimeState(
      isOnline: isOnline ?? this.isOnline,
      isSyncing: isSyncing ?? this.isSyncing,
      lastReport: lastReport ?? this.lastReport,
      lastError: clearError ? null : (lastError ?? this.lastError),
      linkStatus: linkStatus ?? this.linkStatus,
      lastProbe: lastProbe ?? this.lastProbe,
      lastPullError:
          clearPullError ? null : (lastPullError ?? this.lastPullError),
    );
  }
}

final syncControllerProvider =
    NotifierProvider<SyncController, SyncRuntimeState>(SyncController.new);

/// Orchestrateur côté UI : écoute le réseau réel, déclenche les envois, expose
/// l'état (badge global, compteurs, conflits).
class SyncController extends Notifier<SyncRuntimeState>
    with WidgetsBindingObserver {
  SyncScheduler? _scheduler;
  bool _disposed = false;

  @override
  SyncRuntimeState build() {
    ref.onDispose(() {
      _disposed = true;
      WidgetsBinding.instance.removeObserver(this);
      // `SyncScheduler.dispose()` est asynchrone (il annule des minuteurs et
      // ferme des flux). On ne l'attend pas ici : le provider est déjà retiré,
      // et attendre dans un callback `onDispose` bloque le conteneur Riverpod.
      unawaited(_scheduler?.dispose() ?? Future<void>.value());
    });

    final scheduler = SyncScheduler(
      engine: ref.watch(syncEngineProvider),
      settings: ref.watch(settingsRepositoryProvider),
      // Chaque écriture en file déclenche un envoi automatique.
      queueChanges: ref.watch(syncQueueRepositoryProvider).watchCounters(),
      // Moniteur partagé : une seule sonde réseau pour toute l'application.
      monitor: ref.watch(connectivityMonitorProvider),
      sessionStore: ref.watch(sessionStoreProvider),
      refreshSession: _refreshSession,
    );

    scheduler
      ..onConnectivityChanged = (online) {
        if (_disposed) return;
        state = state.copyWith(
          isOnline: online,
          linkStatus: scheduler.linkStatus,
        );
      }
      ..onLinkStatusChanged = (status) {
        if (_disposed) return;
        state = state.copyWith(
          linkStatus: status,
          isOnline: status == LinkStatus.online,
          lastProbe: scheduler.monitor.lastProbe,
        );
      }
      ..onSyncingChanged = (syncing) {
        if (_disposed) return;
        state = state.copyWith(isSyncing: syncing);
      }
      ..onSyncCompleted = (report) {
        if (_disposed) return;
        state = state.copyWith(
          isSyncing: false,
          lastReport: report,
          lastError: report.error,
          lastPullError: report.pulledAt == null ? report.error : null,
          clearError: report.error == null,
          clearPullError: report.pulledAt != null,
        );
        ref.read(settingsProvider.notifier).reload();
      }
      ..onSyncFailed = (error) {
        if (_disposed) return;
        state = state.copyWith(
          isSyncing: false,
          lastError: _messageOf(error),
        );
      };

    _scheduler = scheduler;
    WidgetsBinding.instance.addObserver(this);
    // Démarrage non bloquant : l'UI ne doit jamais attendre le réseau.
    Future<void>.microtask(scheduler.start);

    // Configuration du club : dès qu'une session Google existe (ou est
    // rétablie au rechargement d'une page web), l'URL et le secret de la cible
    // Sheets sont récupérés automatiquement.
    ref.listen<AuthState>(authControllerProvider, (previous, next) {
      if (next.isSignedIn && previous?.user?.id != next.user?.id) {
        _scheduleConfigRefresh();
      }
    }, fireImmediately: true);

    return const SyncRuntimeState();
  }

  /// Rafraîchit le jeton de session expiré (appelé par le planificateur juste
  /// avant de vider la file).
  Future<AuthSessionSnapshot?> _refreshSession(
    AuthSessionSnapshot snapshot,
  ) async {
    try {
      final service = ref.read(authServiceProvider);
      final token = await service.sessionAccessToken();
      if (token == null) return null;
      return snapshot.copyWith(
        accessToken: token,
        accessTokenExpiresAt: service.sessionExpiresAt(),
        cachedAt: DateTime.now().toUtc(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Programme une récupération de configuration hors du cycle de `build`.
  void _scheduleConfigRefresh({bool force = false}) {
    Future<void>.microtask(() => _refreshClubConfig(force: force));
  }

  Future<void> _refreshClubConfig({bool force = false}) async {
    try {
      // `loadFromServer` recharge l'état après succès : l'UI voit la nouvelle
      // cible sans redémarrage.
      final outcome = await ref
          .read(settingsProvider.notifier)
          .loadFromServer(force: force);
      if (_disposed) return;
      if (outcome == ClubConfigOutcome.applied ||
          outcome == ClubConfigOutcome.appliedWithoutSheets) {
        final counters = await ref.read(syncQueueRepositoryProvider).counters();
        if (!_disposed && counters.outstanding > 0) {
          _scheduler?.triggerBackgroundSync();
        }
      }
    } catch (error) {
      debugPrint('Configuration du club indisponible : $error');
    }
  }

  /// Reprise au premier plan : les minuteurs ont pu être suspendus pendant la
  /// veille, on reteste le serveur et on relance un passage.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (!ref.read(settingsProvider).isClubConfigFetched) {
        _scheduleConfigRefresh();
      }
      _scheduler?.onAppResumed();
    }
  }

  /// Recharge la configuration du club (bouton « Actualiser » de l'écran).
  ///
  /// `loadFromServer` fait déjà le `reload()` : inutile de le doubler.
  Future<ClubConfigOutcome> refreshClubConfig() =>
      ref.read(settingsProvider.notifier).loadFromServer(force: true);

  /// Synchronisation manuelle (bouton « Synchroniser maintenant »).
  Future<SyncReport?> syncNow() async {
    final scheduler = _scheduler;
    if (scheduler == null) return null;
    state = state.copyWith(isSyncing: true, clearError: true);
    try {
      final report = await scheduler.syncNow();
      if (_disposed) return report;
      state = state.copyWith(
        isSyncing: false,
        lastReport: report,
        lastError: report.error,
        clearError: report.error == null,
        lastProbe: scheduler.monitor.lastProbe,
      );
      ref.read(settingsProvider.notifier).reload();
      return report;
    } on AppException catch (error) {
      if (_disposed) return null;
      state = state.copyWith(isSyncing: false, lastError: error.message);
      return null;
    } catch (error) {
      if (_disposed) return null;
      state = state.copyWith(isSyncing: false, lastError: _messageOf(error));
      return null;
    }
  }

  /// Force un test de joignabilité (bouton « Tester »).
  Future<bool> recheckNetwork() async {
    final scheduler = _scheduler;
    if (scheduler == null) return false;
    final online = await scheduler.checkOnline();
    if (_disposed) return online;
    state = state.copyWith(
      isOnline: online,
      linkStatus: scheduler.linkStatus,
      lastProbe: scheduler.monitor.lastProbe,
    );
    return online;
  }

  /// Déclenche la phase descendante uniquement (delta).
  Future<void> pullNow() async {
    final pull = ref.read(pullServiceProvider);
    state = state.copyWith(isSyncing: true, clearPullError: true);
    final report = await pull.pull();
    if (_disposed) return;
    state = state.copyWith(
      isSyncing: false,
      isOnline: state.isOnline,
      lastPullError: report.error,
      clearPullError: report.error == null,
    );
  }

  /// Arbitrage de conflit : **conserver la version serveur** (abandon du local).
  Future<void> keepRemoteVersion(SyncQueueItem item) async {
    await ref.read(syncQueueRepositoryProvider).discard(item.id);
    final pull = ref.read(pullServiceProvider);
    final report = await pull.pull(full: true);
    if (_disposed) return;
    state = state.copyWith(
      lastPullError: report.error,
      clearPullError: report.error == null,
    );
  }

  /// Arbitrage de conflit : **conserver la version locale** (elle repartira).
  Future<void> keepLocalVersion(SyncQueueItem item) async {
    await ref.read(syncQueueRepositoryProvider).resetForRetry(item.id);
    await syncNow();
  }

  /// Teste le webhook depuis les réglages ; renvoie le message serveur.
  Future<String> testConnection() async {
    if (!ref.read(settingsProvider).hasSyncTarget) {
      await _refreshClubConfig(force: true);
      if (!ref.read(settingsProvider).hasSyncTarget) {
        throw const SyncConfigurationException(
          'Aucune cible de synchronisation : connectez-vous avec Google '
          '(la configuration du club est alors récupérée automatiquement) ou '
          'renseignez une URL.',
        );
      }
    }
    final message = await ref.read(syncEngineProvider).testConnection();
    ref.read(settingsProvider.notifier).reload();
    return message;
  }

  Future<void> retryItem(String itemId) async {
    await ref.read(syncQueueRepositoryProvider).resetForRetry(itemId);
    await syncNow();
  }

  Future<void> retryAllErrors() async {
    final items =
        ref.read(syncQueueItemsProvider).valueOrNull ?? const <SyncQueueItem>[];
    for (final item in items) {
      if (item.status == SyncState.error && !item.isConflict) {
        await ref.read(syncQueueRepositoryProvider).resetForRetry(item.id);
      }
    }
    await syncNow();
  }

  /// Nettoie l'historique des envois réussis (garde la file légère).
  Future<void> clearHistory() =>
      ref.read(syncQueueRepositoryProvider).clearSynced();

  /// Répartition des statuts persistés des entités (badgets de l'interface).
  Map<SyncStatus, int> get statusBreakdown =>
      ref.read(syncStatusBreakdownProvider);
}

String _messageOf(Object error) {
  if (error is AppException) return error.message;
  return 'Erreur inattendue : $error';
}
