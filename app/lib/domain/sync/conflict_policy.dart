import '../entities/sync_metadata.dart';

/// Décision de résolution d'un conflit d'écriture.
enum ConflictResolution {
  /// La version distante remplace la version locale (elle est plus récente).
  keepRemote,

  /// La version locale reste et sera poussée (elle est plus récente).
  keepLocal,

  /// Fusion **au niveau des champs** : les champs distants sont appliqués aux
  /// champs non modifiés localement, les champs locaux sales sont conservés.
  merged,
}

/// Résultat de la résolution d'un conflit pour une entité.
class ConflictDecision {
  const ConflictDecision({
    required this.resolution,
    required this.meta,
    this.remoteFields = const <String, Object?>{},
    this.conflictFields = const <String>[],
  });

  final ConflictResolution resolution;

  /// Métadonnées à persister après la résolution.
  final SyncMeta meta;

  /// Champs que la version **distante** doit appliquer (fusion par champ).
  final Set<String> remoteFields;

  /// Champs où local et distant ont divergé : affichés à l'utilisateur.
  final List<String> conflictFields;

  bool get hasConflict => conflictFields.isNotEmpty;
}

/// Politique de résolution des conflits : **Last-Write-Wins horodaté (UTC)**,
/// avec fusion au niveau des champs quand les deux côtés ont modifié des
/// champs différents.
///
/// ### Règles (documentées dans `docs/06-OFFLINE-FIRST.md`)
///
/// 1. **Aucune mutation locale en attente** : la version distante s'applique,
///    aucun conflit.
/// 2. **Suppression distante** :
///    - suppression locale aussi -> suppression confirmée ;
///    - suppression distante plus récente que l'écriture locale -> on s'aligne
///      (pas de résurrection d'une ligne volontairement supprimée) ;
///    - écriture locale plus récente -> elle « ressuscite » la ligne, et cet
///      arbitrage est **signalé** à l'utilisateur (`__deleted__`).
/// 3. **Le serveur n'a pas bougé** depuis notre dernière synchro : la version
///    locale est un simple delta, elle part sans arbitrage.
/// 4. **Horodatages différents** : le plus récent gagne (`keepRemote` ou
///    `keepLocal`). Les horodatages sont **toujours UTC** : comparer des heures
///    locales de deux téléphones de fuseaux différents fausserait le verdict.
/// 5. **Égalité** : la `revision` monotone départage ; à révision égale, les
///    ensembles de champs modifiés décident :
///    - disjoints -> fusion (aucune donnée perdue) ;
///    - superposés -> le serveur gagne et les champs sont marqués en conflit
///      pour l'utilisateur (jamais d'écrasement silencieux d'une saisie).
class ConflictPolicy {
  const ConflictPolicy({this.fieldLevelMerge = true});

  /// Active la fusion par champ (désactivable pour un LWW strict).
  final bool fieldLevelMerge;

  ConflictDecision resolve({
    required SyncMeta local,
    required DateTime remoteUpdatedAt,
    int remoteRevision = 0,
    Set<String> localDirtyFields = const <String>{},
    Set<String> remoteDirtyFields = const <String>{},
    bool remoteDeleted = false,
  }) {
    final remote = remoteUpdatedAt.toUtc();

    // 1. Rien de local en attente : le serveur fait foi.
    if (!local.hasPendingWork) {
      return _keepRemote(local, remote, remoteRevision);
    }

    // 2. Suppressions.
    if (remoteDeleted) {
      if (local.status == SyncStatus.pendingDelete) {
        return _keepRemote(local, remote, remoteRevision);
      }
      if (local.localUpdatedAt.isAfter(remote)) {
        final meta = local.withConflict(const <String>['__deleted__']);
        return ConflictDecision(
          resolution: ConflictResolution.keepLocal,
          meta: meta,
          conflictFields: const <String>['__deleted__'],
        );
      }
      return _keepRemote(
        local.copyWith(isDeleted: true),
        remote,
        remoteRevision,
      );
    }

    final localTime = local.localUpdatedAt;
    final known = local.serverUpdatedAt;

    // 3. Delta local simple depuis la dernière synchro.
    if (known != null && !remote.isAfter(known)) {
      return ConflictDecision(
        resolution: ConflictResolution.keepLocal,
        meta: local,
      );
    }

    // 4. Horodatages décisifs.
    if (remote.isAfter(localTime)) {
      return _keepRemote(local, remote, remoteRevision);
    }
    if (localTime.isAfter(remote)) {
      return ConflictDecision(
        resolution: ConflictResolution.keepLocal,
        meta: local,
      );
    }

    // 5. Égalité stricte : la révision (décernée par le serveur) départage,
    //    sinon le serveur l'emporte (règle stable et testable).
    if (remoteRevision > local.revision) {
      return _keepRemote(local, remote, remoteRevision);
    }
    if (local.revision > remoteRevision) {
      return ConflictDecision(
        resolution: ConflictResolution.keepLocal,
        meta: local,
      );
    }

    // 6. Écritures réellement concurrentes : fusion si les champs sont
    //    disjoints, arbitrage serveur + conflit signalé sinon.
    if (fieldLevelMerge && localDirtyFields.isNotEmpty) {
      final overlapping =
          localDirtyFields.intersection(remoteDirtyFields).toList()..sort();
      if (overlapping.isEmpty) {
        return ConflictDecision(
          resolution: ConflictResolution.merged,
          meta: local.markSynced(
            serverUpdatedAt: remote,
            revision: remoteRevision,
          ),
          remoteFields: remoteDirtyFields,
        );
      }
      return ConflictDecision(
        resolution: ConflictResolution.keepRemote,
        meta: local
            .markSynced(serverUpdatedAt: remote, revision: remoteRevision)
            .withConflict(overlapping),
        conflictFields: overlapping,
      );
    }

    return _keepRemote(local, remote, remoteRevision);
  }

  /// Politique des lots de **pull** : la version distante doit-elle écraser la
  /// version locale ?
  ///
  /// Règle « le pull n'efface jamais une saisie non envoyée » : une entité dont
  /// la mutation locale est encore en file est conservée si son horodatage
  /// local est plus récent que l'écho serveur.
  bool shouldApplyRemote({
    required SyncMeta local,
    required DateTime remoteUpdatedAt,
    int remoteRevision = 0,
  }) {
    if (local.status == SyncStatus.pendingDelete) return false;
    if (!local.hasPendingWork) return true;
    final remote = remoteUpdatedAt.toUtc();
    final known = local.serverUpdatedAt;
    if (known == null) return !local.localUpdatedAt.isAfter(remote);
    return remote.isAfter(known) || remote.isAfter(local.localUpdatedAt);
  }

  ConflictDecision _keepRemote(
    SyncMeta local,
    DateTime remote,
    int remoteRevision,
  ) =>
      ConflictDecision(
        resolution: ConflictResolution.keepRemote,
        meta: local.markSynced(
          serverUpdatedAt: remote,
          revision: remoteRevision,
        ),
      );
}

/// Calcule les champs modifiés entre deux versions d'un enregistrement.
///
/// Utilisé pour la fusion au niveau des champs : seuls les champs réellement
/// modifiés sont transmis (`SyncOperation.patch`), ce qui réduit la charge
/// utile et permet la fusion sans écraser le travail d'un autre appareil.
Set<String> changedFields({
  required Map<String, dynamic> before,
  required Map<String, dynamic> after,
  Set<String> ignored = const <String>{'updatedAt', 'syncTimestamp', 'syncedAt'},
}) {
  final changed = <String>{};
  for (final entry in after.entries) {
    if (ignored.contains(entry.key)) continue;
    if (!_sameValue(before[entry.key], entry.value)) changed.add(entry.key);
  }
  for (final key in before.keys) {
    if (ignored.contains(key) || after.containsKey(key)) continue;
    changed.add(key);
  }
  return changed;
}

bool _sameValue(Object? a, Object? b) {
  if (a == b) return true;
  if (a is num && b is num) return a == b;
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameValue(a[i], b[i])) return false;
    }
    return true;
  }
  return false;
}
