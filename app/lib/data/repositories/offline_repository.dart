import '../../domain/enums/sync_enums.dart';
import '../../domain/repositories/sync_queue_repository.dart';
import '../remote/sync_payloads.dart';

/// Socle commun des dépôts **offline-first** (Write-Ahead local + outbox).
///
/// Une écriture métier suit toujours le même chemin, jamais bloquant :
///
/// ```
/// UI ──► Hive (source de vérité, statut pending_*) ──► outbox ──► (réseau plus tard)
/// ```
///
/// Cette classe factorise les deux points délicats :
/// - le calcul du statut (`pending_create` / `pending_update`) ;
/// - la construction de la mutation de file (charge utile complète, opération,
///   dépendances), pour que les trois dépôts se comportent identiquement.
mixin OfflineMutationSupport {
  SyncQueueRepository get queue;

  /// Mutation à mettre en file pour une entité écrite localement.
  SyncMutation mutationFor({
    required SyncEntityType entityType,
    required String entityId,
    required Map<String, dynamic> payload,
    required SyncStatus status,
    List<String> dependsOn = const <String>[],
  }) {
    final operation = status == SyncStatus.pendingDelete
        ? SyncOperation.delete
        : SyncOperation.upsert;
    return SyncMutation(
      entityType: entityType,
      entityId: entityId,
      payload: payload,
      status: status,
      operation: operation,
      dependsOn: dependsOn,
    );
  }

  /// Charge utile d'un tombstone : identifiant + drapeau de suppression.
  Map<String, dynamic> tombstonePayload(String id) =>
      SyncPayloads.tombstone(id);
}
