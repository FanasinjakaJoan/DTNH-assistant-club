import '../../domain/entities/sync_metadata.dart';

/// Résultat du test de vie du serveur (`action: ping`).
class ServerPingResult {
  const ServerPingResult({
    required this.reachable,
    this.message,
    this.serverTime,
    this.identity,
    this.latency,
    this.error,
  });

  /// Le serveur a répondu à une requête authentifiée.
  final bool reachable;

  /// Message serveur (utile pour l'écran Synchro).
  final String? message;

  /// Heure serveur : sert à corriger la dérive d'horloge du téléphone.
  final DateTime? serverTime;

  /// Moyen d'authentification reconnu (`google` ou `secret`).
  final String? identity;

  /// Aller-retour mesuré (affiché dans l'écran Réseau).
  final Duration? latency;

  /// Message lisible quand le serveur n'est pas joignable.
  final String? error;

  bool get hasClockSkew {
    final server = serverTime;
    if (server == null) return false;
    final delta = DateTime.now().toUtc().difference(server.toUtc()).abs();
    return delta > const Duration(minutes: 2);
  }
}

/// État du serveur vu par le moniteur de connectivité.
enum ProbeState {
  /// Aucun test encore exécuté.
  unknown,

  /// Test en cours.
  checking,

  /// Interface réseau présente et serveur joignable.
  online,

  /// Interface présente mais serveur injoignable (portail captif, panne).
  unreachable,

  /// Aucune interface réseau.
  offline,
}

/// Résultat d'un pull de delta (serveur -> local).
class PullResult {
  const PullResult({
    required this.fetched,
    required this.applied,
    required this.skippedLocalPending,
    required this.conflicts,
    this.serverTime,
    this.hasMore = false,
    this.cursor,
    this.message,
  });

  /// Nombre d'enregistrements reçus.
  final int fetched;

  /// Nombre d'enregistrements écrits en base locale.
  final int applied;

  /// Nombre ignorés parce qu'une écriture locale n'était pas encore poussée.
  final int skippedLocalPending;

  /// Nombre de conflits détectés (fusion ou arbitrage nécessaire).
  final int conflicts;

  /// Horodatage serveur haut de la page (curseur `since` suivant).
  final DateTime? serverTime;

  /// D'autres pages sont disponibles (`hasMore`).
  final bool hasMore;

  /// Curseur persistant à enregistrer après application.
  final String? cursor;

  final String? message;

  bool get isEmpty => fetched == 0;

  static PullResult disabled(String reason) => PullResult(
        fetched: 0,
        applied: 0,
        skippedLocalPending: 0,
        conflicts: 0,
        message: reason,
      );

  @override
  String toString() => 'PullResult(fetched: $fetched, applied: $applied, '
      'skipped: $skippedLocalPending, conflicts: $conflicts, '
      'serverTime: $serverTime)';
}

/// État d'une page de delta renvoyée par le serveur.
class PullPage {
  const PullPage({
    required this.records,
    required this.serverTime,
    this.hasMore = false,
    this.cursor,
    this.message,
  });

  /// Enregistrements par type d'entité, dans le format du serveur.
  final Map<SyncEntityType, List<Map<String, dynamic>>> records;

  /// `serverTime` du lot (à utiliser comme `since` du prochain pull).
  final DateTime? serverTime;

  final bool hasMore;

  /// Curseur de pagination à renvoyer tel quel pour la page suivante.
  final String? cursor;

  final String? message;

  int get count =>
      records.values.fold(0, (total, list) => total + list.length);

  bool get isEmpty => count == 0;

  static const PullPage empty =
      PullPage(records: <SyncEntityType, List<Map<String, dynamic>>>{}, serverTime: null);
}
