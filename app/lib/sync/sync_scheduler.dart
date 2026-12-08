import 'dart:async';

import '../domain/repositories/settings_repository.dart';
import '../domain/repositories/sync_queue_repository.dart';
import '../domain/sync/auth_session_store.dart';
import 'connectivity_monitor.dart';
import 'network_status.dart';
import 'sync_engine.dart';

/// Surveille le réseau réel et déclenche la synchronisation automatique.
///
/// Cinq déclencheurs, pour qu'aucune donnée ne reste bloquée en local :
/// 1. **écriture locale** — une mise en file (pointage, paiement, joueur) est
///    suivie d'un envoi après un debounce court : le staff n'a rien à faire ;
/// 2. **retour en ligne** — transition hors-ligne -> serveur joignable, avec un
///    debounce de 3 s (voir [ConnectivityMonitor]) ;
/// 3. **reprise de l'application** — un téléphone reste souvent en veille
///    plusieurs jours entre deux séances ; on re-tente à chaque retour au
///    premier plan ;
/// 4. **filet de sécurité périodique** — un minuteur de session (5 min)
///    rattrape un signal de connectivité manqué ;
/// 5. **après un pull** : les données reçues peuvent en débloquer d'autres
///    (configuration, roster) — le prochain cycle repart automatiquement.
///
/// Chaque déclencheur vérifie qu'il reste réellement des éléments à envoyer ou
/// un delta à récupérer : sans ce filtre, `lastSyncAt` avancerait à vide.
class SyncScheduler {
  SyncScheduler({
    required SyncEngine engine,
    required SettingsRepository settings,
    NetworkStatus? network,
    Stream<SyncQueueCounters>? queueChanges,
    ConnectivityMonitor? monitor,
    AuthSessionStore? sessionStore,
    SessionRefresher? refreshSession,
    this.debounce = const Duration(seconds: 3),
    this.writeDebounce = const Duration(seconds: 2),
    this.periodicInterval = const Duration(minutes: 5),
    this.enablePeriodic = true,
    this.pullInterval = const Duration(minutes: 10),
    this.clock = DateTime.now,
  })  : _engine = engine,
        _settings = settings,
        _monitor = monitor ??
            ConnectivityMonitor(
              settings: settings,
              // Le moniteur utilise le même transport que le moteur : une
              // seule session, une seule configuration.
              client: engine.client,
              network: network,
            ),
        _queueChanges = queueChanges,
        _sessionStore = sessionStore,
        _refreshSession = refreshSession,
        _ownsMonitor = monitor == null;

  final SyncEngine _engine;
  final SettingsRepository _settings;
  final ConnectivityMonitor _monitor;

  /// Flux émis à chaque écriture dans la file (null = déclencheur désactivé).
  final Stream<SyncQueueCounters>? _queueChanges;

  /// Session persistée (jeton, rôles) : relue au démarrage pour rester
  /// utilisable hors-ligne.
  final AuthSessionStore? _sessionStore;

  /// Rafraîchit le jeton de session **avant** de vider la file.
  final SessionRefresher? _refreshSession;

  final bool _ownsMonitor;

  final Duration debounce;

  /// Délai après une écriture locale : assez court pour que le staff voie la
  /// donnée partir, assez long pour regrouper un pointage de 15 joueurs en un
  /// seul lot (chaque joueur génère une écriture distincte).
  final Duration writeDebounce;

  /// Intervalle du filet de sécurité en session (0 = désactivé).
  final Duration periodicInterval;
  final bool enablePeriodic;

  /// Fréquence du pull **périodique** (en plus du pull qui suit un push).
  final Duration pullInterval;

  final DateTime Function() clock;

  StreamSubscription<SyncQueueCounters>? _queueSubscription;
  StreamSubscription<LinkStatus>? _linkSubscription;
  Timer? _debounceTimer;
  Timer? _periodicTimer;
  Timer? _pullTimer;
  LinkStatus _link = LinkStatus.interfaceOnly;
  bool _isRunning = false;
  bool _disposed = false;
  DateTime? _lastPullAt;
  String? _lastPullError;

  /// Un déclenchement demandé pendant un envoi en cours est mémorisé au lieu
  /// d'être perdu : c'est ce qui garantit qu'une donnée saisie pendant la
  /// synchronisation précédente finit bien par partir.
  bool _resyncRequested = false;

  /// Backoff automatique après un échec (2 s, 4 s…), sans bloquer l'UI.
  Timer? _retryTimer;
  int _consecutiveFailures = 0;

  /// Callbacks branchés sur l'UI (état réseau + compte-rendu).
  void Function(bool isOnline)? onConnectivityChanged;
  void Function(LinkStatus status)? onLinkStatusChanged;
  void Function(SyncReport report)? onSyncCompleted;
  void Function(Object error)? onSyncFailed;
  void Function(bool isSyncing)? onSyncingChanged;

  /// Test de joignabilité réel exposé à l'UI (latence, identité, heure serveur).
  ConnectivityMonitor get monitor => _monitor;

  /// Le réseau est-il réellement utilisable (serveur joignable) ?
  bool get isOnline => _monitor.isOnline;

  LinkStatus get linkStatus => _link;

  String? get lastPullError => _lastPullError;

  /// Démarre le moniteur et branche les déclencheurs.
  ///
  /// Le flux de changements est écouté **après** `_monitor.start()` : la
  /// première valeur est lue directement sur le moniteur, ce qui évite un
  /// double abonnement sur le même flux.
  Future<void> start() async {
    await _monitor.start();
    _link = _monitor.status;
    onLinkStatusChanged?.call(_link);
    onConnectivityChanged?.call(_monitor.isOnline);

    _linkSubscription = _monitor.changes.listen((status) {
      final wasOnline = _link == LinkStatus.online;
      _link = status;
      onLinkStatusChanged?.call(status);
      onConnectivityChanged?.call(_monitor.isOnline);
      if (status == LinkStatus.online && !wasOnline) {
        // Retour en ligne : le jeton de session est rafraîchi **avant** la
        // synchro, sinon un envoi part avec un JWT expiré et échoue en 401.
        _scheduleAuto();
      }
    });

    // Chaque écriture dans la file déclenche un envoi : c'est ce qui rend la
    // synchronisation invisible pour le staff (aucun bouton à presser).
    _queueSubscription = _queueChanges?.listen((counters) {
      if (counters.outstanding > 0) {
        _scheduleAuto(write: true);
      }
    });

    if (enablePeriodic && periodicInterval > Duration.zero) {
      _periodicTimer = Timer.periodic(periodicInterval, (_) {
        _scheduleAuto();
      });
    }

    if (pullInterval > Duration.zero) {
      _pullTimer = Timer.periodic(pullInterval, (_) {
        if (_monitor.isOnline) _schedulePull();
      });
    }

    // Un premier passage au démarrage : l'application peut avoir été fermée
    // avec des éléments encore en attente (pointage de la veille hors-ligne).
    _scheduleAuto();
  }

  /// À appeler quand l'application revient au premier plan.
  void onAppResumed() {
    unawaited(_monitor.onAppResumed());
    // Un pull est retenté à chaque reprise si le dernier a échoué ou date.
    _scheduleAuto(pull: true);
  }

  /// Force un essai de synchronisation (bouton « Synchroniser maintenant »).
  Future<SyncReport> syncNow() async {
    _debounceTimer?.cancel();
    _retryTimer?.cancel();
    _resyncRequested = false;
    onSyncingChanged?.call(true);
    try {
      await _refreshSessionIfNeeded();
      // Synchro manuelle : on ignore le backoff des tentatives automatiques.
      final report = await _engine.drain(force: true);
      _onReport(report);
      return report;
    } catch (error) {
      _onFailure(error);
      rethrow;
    } finally {
      onSyncingChanged?.call(false);
    }
  }

  Future<bool> checkOnline() async {
    await _monitor.probe(reason: 'manual-check');
    return _monitor.isOnline;
  }

  /// Synchronisation silencieuse (retour réseau, reprise, minuteur).
  Future<void> triggerBackgroundSync() async {
    _scheduleAuto();
  }

  /// Déclenche le pull seul (sans push) — utilisé par l'écran Synchro.
  Future<void> triggerPull() async {
    _schedulePull();
  }

  /// Déclenche si — et seulement si — l'appareil est réellement en ligne, la
  /// synchronisation automatique activée et la file non vide.
  void _scheduleAuto({bool write = false, bool pull = false}) {
    if (_disposed) return;
    if (!_settings.current.autoSyncEnabled) return;
    if (!_monitor.isOnline) return;
    if (pull) {
      _schedulePull();
      return;
    }
    // La vérification de la file est asynchrone : `_runScheduled` l'ignore si
    // elle est vide entre-temps. Un pull peut rester utile même avec une file
    // vide, d'où le paramètre `pull`.
    _scheduleSync(write: write);
  }

  void _schedulePull() {
    if (_disposed) return;
    if (!_settings.current.autoSyncEnabled) return;
    if (_lastPullAt != null &&
        clock().difference(_lastPullAt!) < const Duration(minutes: 2)) {
      return;
    }
    _scheduleSync(pullOnly: true);
  }

  void _scheduleSync({bool write = false, bool pullOnly = false}) {
    if (_disposed) return;
    if (_isRunning) {
      _resyncRequested = true;
      return;
    }
    _debounceTimer?.cancel();
    _debounceTimer = Timer(
      pullOnly ? writeDebounce : (write ? writeDebounce : debounce),
      () => unawaited(_runScheduled(pullOnly: pullOnly)),
    );
  }

  Future<void> _runScheduled({bool pullOnly = false}) async {
    if (_disposed || _isRunning) return;
    if (!_settings.current.autoSyncEnabled) return;
    _isRunning = true;
    _resyncRequested = false;
    onSyncingChanged?.call(true);
    try {
      await _refreshSessionIfNeeded();
      final outstanding = await _engine.hasOutstanding();
      // `drain` pousse la file puis applique le delta descendant ; appelé avec
      // un seul lot quand il n'y a rien à pousser, il ne fait que le pull.
      if (outstanding) {
        final report = await _engine.drain();
        _lastPullAt = clock();
        _onReport(report);
      } else if (pullOnly || _engine.supportsPull) {
        final report = await _engine.drain(maxBatches: 1);
        _lastPullAt = clock();
        _onReport(report);
      }
    } catch (error) {
      _onFailure(error);
    } finally {
      _isRunning = false;
      onSyncingChanged?.call(false);
      // Des données sont arrivées pendant l'envoi : on repart pour un tour.
      if (_resyncRequested && !_disposed) {
        _scheduleSync();
      }
    }
  }

  /// Rafraîchit la session **avant** la synchro si elle est expirée.
  ///
  /// Un échec n'est jamais bloquant : on tente la synchro avec le jeton
  /// courant (il peut encore être accepté) ; un 401 restera réessayable après
  /// le rafraîchissement du prochain cycle.
  Future<void> _refreshSessionIfNeeded() async {
    final refresh = _refreshSession;
    final store = _sessionStore;
    if (refresh == null || store == null) return;
    final snapshot = store.read();
    if (snapshot == null) return;
    if (!snapshot.isExpired) return;
    try {
      final refreshed = await refresh(snapshot);
      if (refreshed != null) await store.write(refreshed);
    } catch (_) {
      // Hors-ligne ou serveur indisponible : on continue, sans perdre la file.
    }
  }

  void _onReport(SyncReport report) {
    if (_disposed) return;
    if (report.error != null) {
      _consecutiveFailures++;
      _scheduleRetry();
    } else {
      _consecutiveFailures = 0;
    }
    if (report.pulledAt != null) _lastPullAt = clock();
    _lastPullError = report.error;
    onSyncCompleted?.call(report);
  }

  void _onFailure(Object error) {
    if (_disposed) return;
    _consecutiveFailures++;
    _scheduleRetry();
    onSyncFailed?.call(error);
  }

  /// Backoff automatique : 2 s, 4 s, 8 s… plafonné à 5 min.
  void _scheduleRetry() {
    if (_disposed) return;
    if (!_settings.current.autoSyncEnabled) return;
    _retryTimer?.cancel();
    final delaySeconds = 2 << (_consecutiveFailures.clamp(1, 8) - 1);
    final delay = Duration(seconds: delaySeconds > 300 ? 300 : delaySeconds);
    _retryTimer = Timer(delay, () {
      if (!_disposed && _monitor.isOnline) _scheduleAuto();
    });
  }

  /// Attend la fin d'une synchronisation en cours (tests, écrans bloquants).
  bool get isRunning => _isRunning;

  DateTime? get lastPullAt => _lastPullAt;

  Future<void> dispose() async {
    _disposed = true;
    _debounceTimer?.cancel();
    _periodicTimer?.cancel();
    _pullTimer?.cancel();
    _retryTimer?.cancel();
    _debounceTimer = null;
    _periodicTimer = null;
    _pullTimer = null;
    _retryTimer = null;
    await _queueSubscription?.cancel();
    _queueSubscription = null;
    await _linkSubscription?.cancel();
    _linkSubscription = null;
    if (_ownsMonitor) await _monitor.dispose();
  }
}

/// Rafraîchit une session expirée : `null` si le rafraîchissement échoue.
typedef SessionRefresher = Future<AuthSessionSnapshot?> Function(
  AuthSessionSnapshot snapshot,
);
