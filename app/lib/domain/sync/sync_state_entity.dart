/// État persistant du moteur de synchronisation **descendante** (pull).
///
/// Il ne vit pas en mémoire : si l'application est tuée après un pull réussi,
/// le prochain démarrage doit repartir du bon curseur (`since`) plutôt que de
/// retélécharger tout l'historique du club (coût réseau et batterie).
class SyncStateEntity {
  SyncStateEntity({
    this.lastPulledAt,
    this.cursor,
    this.lastPushAt,
    this.lastServerTime,
    this.lastPullCount = 0,
    this.lastError,
    this.consecutiveFailures = 0,
  });

  /// Bornes basse du prochain pull (UTC). `null` = pull initial complet.
  DateTime? lastPulledAt;

  /// Curseur opaque renvoyé par le serveur (pagination par clé).
  String? cursor;

  /// Dernier push réussi (UTC).
  DateTime? lastPushAt;

  /// `serverTime` du dernier lot appliqué : sert de `since` et de référence
  /// de dérive d'horloge.
  DateTime? lastServerTime;

  /// Nombre d'enregistrements appliqués au dernier pull.
  int lastPullCount;

  /// Dernier message d'erreur du pull (`null` si OK).
  String? lastError;

  /// Échecs consécutifs : le backoff du pull s'appuie dessus.
  int consecutiveFailures;

  bool get hasPulledOnce => lastPulledAt != null;

  SyncStateEntity copyWith({
    DateTime? lastPulledAt,
    String? cursor,
    bool clearCursor = false,
    DateTime? lastPushAt,
    DateTime? lastServerTime,
    int? lastPullCount,
    String? lastError,
    bool clearLastError = false,
    int? consecutiveFailures,
  }) =>
      SyncStateEntity(
        lastPulledAt: lastPulledAt ?? this.lastPulledAt,
        cursor: clearCursor ? null : (cursor ?? this.cursor),
        lastPushAt: lastPushAt ?? this.lastPushAt,
        lastServerTime: lastServerTime ?? this.lastServerTime,
        lastPullCount: lastPullCount ?? this.lastPullCount,
        lastError: clearLastError ? null : (lastError ?? this.lastError),
        consecutiveFailures: consecutiveFailures ?? this.consecutiveFailures,
      );

  @override
  String toString() => 'SyncStateEntity(pulledAt: $lastPulledAt, '
      'cursor: ${cursor == null ? '—' : '…'}, failures: $consecutiveFailures)';
}
