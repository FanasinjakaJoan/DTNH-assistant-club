import 'dart:async';

import '../data/remote/apps_script_client.dart';
import '../data/remote/sync_transport_models.dart';
import '../domain/repositories/settings_repository.dart';
import 'network_status.dart';

/// Ce que le moniteur sait de la connexion, à un instant donné.
enum LinkStatus {
  /// Aucune interface réseau active (mode avion, zone blanche).
  offline,

  /// Interface active, serveur pas encore testé.
  interfaceOnly,

  /// Interface active **et** serveur du club joignable : on peut synchroniser.
  online,

  /// Interface active mais serveur injoignable (portail captif, panne, DNS).
  unreachable,
}

/// Moniteur de connectivité **réelle** et déclencheur de synchronisation.
///
/// Trois limites de `connectivity_plus` sont corrigées ici :
///
/// 1. **L'interface ne prouve rien.** Un Wi-Fi de gymnase peut être associé et
///    n'offrir aucun accès (portail captif, DHCP sans passerelle). On teste donc
///    la **joignabilité du serveur** via l'action `ping` de la cible active.
/// 2. **Les micro-coupures.** Le passage `offline -> online` est *debouncé*
///    (3 s par défaut) : le temps que le portail s'authentifie, sinon un lot
///    part trop tôt, échoue, et consomme une tentative de backoff.
/// 3. **Les signaux manqués.** Un rattrapage périodique re-teste le serveur,
///    même sans événement d'interface (changement d'antenne, sortie de veille).
///
/// Le moniteur ne dépend pas de Flutter : il est testable avec un faux
/// [NetworkStatus] et un faux client HTTP.
class ConnectivityMonitor {
  ConnectivityMonitor({
    required SettingsRepository settings,
    required AppsScriptClient client,
    NetworkStatus? network,
    this.onlineDebounce = const Duration(seconds: 3),
    this.retryInterval = const Duration(minutes: 1),
    this.healthCheckInterval = const Duration(minutes: 5),
    this.clock = DateTime.now,
  })  : _settings = settings,
        _client = client,
        _network = network ?? ConnectivityNetworkStatus();

  final SettingsRepository _settings;
  final AppsScriptClient _client;
  final NetworkStatus _network;

  /// Délai avant de déclarer « en ligne » après une transition d'interface.
  final Duration onlineDebounce;

  /// Fréquence de re-test quand l'interface est là mais le serveur muet.
  final Duration retryInterval;

  /// Filet de sécurité : re-test complet même sans événement réseau.
  final Duration healthCheckInterval;

  /// Horloge injectable (tests déterministes).
  final DateTime Function() clock;

  final StreamController<LinkStatus> _changes =
      StreamController<LinkStatus>.broadcast();
  final StreamController<ServerPingResult> _probes =
      StreamController<ServerPingResult>.broadcast();

  StreamSubscription<bool>? _networkSubscription;
  Timer? _debounce;
  Timer? _retryTimer;
  Timer? _healthTimer;
  LinkStatus _status = LinkStatus.interfaceOnly;
  ServerPingResult? _lastProbe;
  bool _interfaceUp = true;
  bool _probing = false;
  bool _disposed = false;

  LinkStatus get status => _status;

  bool get isOnline => _status == LinkStatus.online;

  /// Dernier test de vie complet (latence, identité, heure serveur).
  ServerPingResult? get lastProbe => _lastProbe;

  /// Flux des changements de [LinkStatus] (jamais de doublons consécutifs).
  Stream<LinkStatus> get changes => _changes.stream;

  /// Flux de chaque test de joignabilité (affichage, diagnostics).
  Stream<ServerPingResult> get probes => _probes.stream;

  Future<void> start() async {
    _interfaceUp = await _network.checkOnline();
    _setStatus(_interfaceUp ? LinkStatus.interfaceOnly : LinkStatus.offline);

    _networkSubscription = _network.changes.listen(_onInterfaceChanged);

    if (healthCheckInterval > Duration.zero) {
      _healthTimer = Timer.periodic(healthCheckInterval, (_) {
        unawaited(probe(reason: 'health'));
      });
    }

    // Premier test immédiat : si une file attend depuis le dernier lancement,
    // elle peut partir sans attendre un événement réseau.
    unawaited(probe(reason: 'startup'));
  }

  /// Re-teste la joignabilité du serveur, avec un debounce quand l'interface
  /// vient de revenir.
  Future<void> probe({String reason = 'manual'}) async {
    if (_disposed) return;
    if (!_interfaceUp) {
      _setStatus(LinkStatus.offline);
      _scheduleRetry();
      return;
    }
    if (_probing) return;
    _probing = true;
    // Un test de fond ne doit pas faire clignoter « en ligne » -> « vérif… ».
    if (_status != LinkStatus.online) _setStatus(LinkStatus.interfaceOnly);
    try {
      final settings = _settings.current;
      if (!settings.hasSyncTarget) {
        // Rien à joindre (configuration absente) : on ne bloque pas l'UI sur
        // un « hors-ligne » trompeur, mais on ne déclenche rien.
        _setStatus(LinkStatus.unreachable);
        return;
      }
      final result = await _client.probe(
        webhookUrl: settings.activeSyncUrl,
        secret: settings.activeSyncSecret,
      );
      if (_disposed) return;
      _lastProbe = result;
      if (!_probes.isClosed) _probes.add(result);
      if (result.reachable) {
        _setStatus(LinkStatus.online);
        _retryTimer?.cancel();
      } else {
        _setStatus(LinkStatus.unreachable);
        _scheduleRetry();
      }
    } finally {
      _probing = false;
    }
  }

  /// À appeler au retour au premier plan : les minuteurs système ont pu être
  /// suspendus, un test immédiat rattrape le temps perdu.
  Future<void> onAppResumed() => probe(reason: 'resume');

  /// `true` si un test immédiat est nécessaire (l'interface a changé).
  void notifyInterfaceChanged() {
    unawaited(probe(reason: 'interface'));
  }

  void _onInterfaceChanged(bool online) {
    if (_disposed) return;
    final wasUp = _interfaceUp;
    _interfaceUp = online;
    if (!online) {
      _debounce?.cancel();
      _setStatus(LinkStatus.offline);
      return;
    }
    if (!wasUp) {
      // Transition hors-ligne -> interface : on attend la fin de la
      // négociation (portail captif) avant de tester le serveur.
      _debounce?.cancel();
      _debounce = Timer(onlineDebounce, () {
        unawaited(probe(reason: 'transition'));
      });
    }
  }

  void _scheduleRetry() {
    if (retryInterval <= Duration.zero) return;
    _retryTimer?.cancel();
    _retryTimer = Timer(retryInterval, () {
      unawaited(probe(reason: 'retry'));
    });
  }

  void _setStatus(LinkStatus next) {
    if (_status == next) return;
    _status = next;
    if (!_changes.isClosed) _changes.add(next);
  }

  /// Applique l'heure serveur (dérive d'horloge) : renvoie la date corrigée.
  ///
  /// Sert au LWW : si le téléphone du staff a une horloge décalée de 10 min,
  /// ses écritures perdraient toujours contre le serveur.
  DateTime correctedNow() {
    final server = _lastProbe?.serverTime;
    if (server == null) return clock().toUtc();
    final local = clock().toUtc();
    final drift = local.difference(server);
    if (drift.abs() <= const Duration(seconds: 30)) return local;
    return server;
  }

  Future<void> dispose() async {
    _disposed = true;
    _debounce?.cancel();
    _retryTimer?.cancel();
    _healthTimer?.cancel();
    await _networkSubscription?.cancel();
    _networkSubscription = null;
    await _changes.close();
    await _probes.close();
  }
}

/// Lecture du libellé français d'un [LinkStatus] (partagé avec l'UI).
String linkStatusLabel(LinkStatus status, {bool isSyncing = false, int? pending}) {
  if (isSyncing) return 'Synchronisation en cours';
  switch (status) {
    case LinkStatus.online:
      return (pending ?? 0) > 0 ? 'En ligne · envoi en attente' : 'En ligne';
    case LinkStatus.interfaceOnly:
      return 'Vérification du serveur…';
    case LinkStatus.unreachable:
      return 'Serveur injoignable';
    case LinkStatus.offline:
      return 'Hors-ligne · sauvegarde locale active';
  }
}
