import '../entities/sync_metadata.dart';

// Les métadonnées de synchronisation (statut persisté, horodatages, tombstones)
// vivent dans `domain/entities/sync_metadata.dart`. Ce fichier les ré-exporte
// pour que les imports historiques (`domain/enums/sync_enums.dart`) continuent
// de fonctionner : aucun autre fichier n'a eu à changer de chemin d'import.
export '../entities/sync_metadata.dart'
    show SyncAware, SyncEntityType, SyncMeta, SyncStateCode, SyncStatus;

/// Statut **d'affichage** dérivé des métadonnées d'une entité.
///
/// Conservé pour l'interface et la compatibilité : la vérité persistée est
/// désormais `SyncStatus` ([SyncMeta.status]). Un `pending` recouvre les trois
/// états de file (`pending_create`, `pending_update`, `pending_delete`) ; un
/// `error` recouvre le conflit et l'échec définitif.
enum SyncState {
  pending(code: 'PENDING', label: 'En attente'),
  synced(code: 'SYNCED', label: 'Synchronisé'),
  error(code: 'ERROR', label: 'Erreur');

  const SyncState({required this.code, required this.label});

  final String code;
  final String label;

  static SyncState fromCode(String? code) {
    final parsed = SyncStatus.tryParse(code);
    if (parsed != null) {
      switch (parsed.legacyCode) {
        case SyncStateCode.synced:
          return SyncState.synced;
        case SyncStateCode.error:
          return SyncState.error;
        case SyncStateCode.pending:
          return SyncState.pending;
      }
    }
    switch (code?.toUpperCase()) {
      case 'SYNCED':
        return SyncState.synced;
      case 'ERROR':
        return SyncState.error;
      default:
        return SyncState.pending;
    }
  }

  /// Projection d'un statut persisté vers la pastille d'interface.
  static SyncState fromStatus(SyncStatus status) {
    switch (status.legacyCode) {
      case SyncStateCode.synced:
        return SyncState.synced;
      case SyncStateCode.error:
        return SyncState.error;
      case SyncStateCode.pending:
        return SyncState.pending;
    }
  }
}

/// Nature d'une opération de l'outbox.
///
/// `upsert` couvre création et mise à jour complète (idempotent côté serveur),
/// `patch` n'envoie que les champs modifiés (fusion au niveau champ) et
/// `delete` propage une suppression logique.
enum SyncOperation {
  upsert(code: 'upsert'),
  patch(code: 'patch'),
  delete(code: 'delete');

  const SyncOperation({required this.code});

  final String code;

  /// Opération réseau effective : un `patch` reste un `upsert` côté serveur
  /// (upsert partiel), ce qui garde le protocole compatible avec les
  /// déploiements existants (Apps Script, Edge Function).
  String get wireCode => this == SyncOperation.delete ? 'delete' : 'upsert';

  static SyncOperation fromCode(String? code) {
    switch (code?.toLowerCase()) {
      case 'delete':
        return SyncOperation.delete;
      case 'patch':
        return SyncOperation.patch;
      default:
        return SyncOperation.upsert;
    }
  }
}
