import '../../../domain/sync/sync_state_entity.dart';
import '../../local/local_database.dart';

/// Accès bas niveau à l'état du moteur de pull (`sync_state_v1`).
///
/// Une seule ligne (clé `state`) : le curseur `since`, le curseur de pagination
/// et les compteurs de diagnostic. Persister cet état est ce qui rend le pull
/// **delta** : au redémarrage, on ne retélécharge pas tout l'historique.
class SyncStateDao {
  SyncStateDao(this._db);

  final LocalDatabase _db;

  static const String _key = 'state';

  SyncStateEntity read() =>
      _db.syncStateBox.get(_key) ?? SyncStateEntity();

  Future<void> write(SyncStateEntity state) async {
    await _db.syncStateBox.put(_key, state);
    _db.notify(DbStore.syncState);
  }

  /// Enregistre un pull réussi : le curseur avance **uniquement** après que
  /// les enregistrements ont été appliqués (jamais avant, sinon une coupure
  /// pendant l'écriture locale ferait perdre un delta pour toujours).
  Future<void> recordPullSuccess({
    required DateTime serverTime,
    required int applied,
    String? cursor,
    DateTime? pushedAt,
  }) =>
      write(
        read().copyWith(
          lastPulledAt: serverTime.toUtc(),
          lastServerTime: serverTime.toUtc(),
          lastPullCount: applied,
          cursor: cursor,
          clearCursor: cursor == null,
          lastPushAt: pushedAt,
          clearLastError: true,
          consecutiveFailures: 0,
        ),
      );

  Future<void> recordPullFailure(String message) {
    final state = read();
    return write(
      state.copyWith(
        lastError: message,
        consecutiveFailures: state.consecutiveFailures + 1,
      ),
    );
  }

  Future<void> recordPushSuccess(DateTime at) =>
      write(read().copyWith(lastPushAt: at.toUtc()));
}
