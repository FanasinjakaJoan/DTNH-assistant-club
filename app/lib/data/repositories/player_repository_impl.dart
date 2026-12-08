import '../../domain/entities/player.dart';
import '../../domain/entities/sync_metadata.dart';
import '../../domain/enums/team_category.dart';
import '../../domain/repositories/player_repository.dart';
import '../../domain/repositories/sync_queue_repository.dart';
import '../local/dao/player_dao.dart';
import '../remote/sync_payloads.dart';
import 'offline_repository.dart';

/// Implémentation locale du roster, **offline-first**.
///
/// Toute écriture va d'abord dans Hive puis dans la file ; le réseau n'est
/// jamais sur le chemin critique. Un joueur créé hors-ligne reçoit un UUID v4
/// client : deux téléphones ne peuvent pas produire le même identifiant, et le
/// serveur fait un upsert idempotent.
class PlayerRepositoryImpl with OfflineMutationSupport
    implements PlayerRepository {
  PlayerRepositoryImpl({
    required PlayerDao dao,
    required SyncQueueRepository queue,
  })  : _dao = dao,
        _queue = queue;

  final PlayerDao _dao;

  @override
  final SyncQueueRepository queue;

  @override
  Stream<List<Player>> watchAll() => _dao.watchAll();

  @override
  Future<List<Player>> all() async => _dao.getAll();

  @override
  Future<List<Player>> byCategory(TeamCategory category) async =>
      _dao.byCategory(category, includeArchived: true);

  @override
  Future<List<Player>> activeByCategory(TeamCategory category) async =>
      _dao.byCategory(category);

  @override
  Future<void> upsert(Player player) async {
    final now = DateTime.now();
    final existing = _dao.byId(player.id);
    final status = existing == null
        ? SyncStatus.pendingCreate
        : SyncStatus.pendingUpdate;
    final meta = (existing?.meta ?? SyncMeta.localOnly(now)).markDirty(
      status: status,
      at: now,
    );
    final toStore = player.copyWith(updatedAt: now, meta: meta);
    await _dao.put(toStore);
    await queue.enqueue(
      mutationFor(
        entityType: SyncEntityType.player,
        entityId: toStore.id,
        payload: SyncPayloads.player(toStore),
        status: status,
      ),
    );
  }

  @override
  Future<void> upsertAll(List<Player> players) async {
    for (final player in players) {
      await upsert(player);
    }
  }

  @override
  Future<void> archive(String playerId) async {
    final player = _dao.byId(playerId);
    if (player == null) return;
    await upsert(
      player.copyWith(isActive: false, updatedAt: DateTime.now()),
    );
  }

  /// Suppression **logique** (tombstone) : la fiche disparaît de l'interface,
  /// reste en base jusqu'à confirmation serveur, puis la suppression part.
  @override
  Future<void> delete(String playerId) async {
    final player = _dao.byId(playerId);
    if (player == null) return;
    final now = DateTime.now();
    final meta = player.meta.markDeleted(at: now, serverUpdatedAt: null);
    await _dao.put(player.withMeta(meta) as Player);
    await queue.enqueue(
      mutationFor(
        entityType: SyncEntityType.player,
        entityId: playerId,
        payload: SyncPayloads.tombstone(playerId),
        status: SyncStatus.pendingDelete,
      ),
    );
  }
}
