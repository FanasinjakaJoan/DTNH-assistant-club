import 'package:dtnh_assistant_club/domain/entities/sync_metadata.dart';
import 'package:dtnh_assistant_club/domain/sync/conflict_policy.dart';
import 'package:flutter_test/flutter_test.dart';

/// Tests de la politique de résolution de conflits (LWW horodaté UTC).
///
/// Ces tests verrouillent les règles documentées dans `docs/06-OFFLINE-FIRST.md` :
/// une modification ne doit **jamais** être perdue silencieusement, et deux
/// appareils doivent converger vers la même version.
void main() {
  const policy = ConflictPolicy();

  // Les horodatages sont construits en UTC explicite : c'est la seule horloge
  // comparable entre deux téléphones (Antananarivo est à UTC+3).
  SyncMeta localMeta({
    required SyncStatus status,
    required DateTime at,
    DateTime? serverAt,
    int revision = 0,
    bool isDeleted = false,
    List<String> conflictFields = const <String>[],
  }) =>
      SyncMeta(
        status: status,
        localUpdatedAt: at.toUtc(),
        serverUpdatedAt: serverAt?.toUtc(),
        revision: revision,
        isDeleted: isDeleted,
        conflictFields: conflictFields,
      );

  DateTime zone(int hour, [int minute = 0]) =>
      DateTime.utc(2026, 12, 8, hour, minute);

  group('Règles de base', () {
    test('aucune écriture locale en attente : le serveur fait foi', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.synced, at: utc(8), serverAt: utc(8)),
        remoteUpdatedAt: utc(9),
        remoteRevision: 5,
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.meta.status, SyncStatus.synced);
      expect(decision.meta.serverUpdatedAt, utc(9).toUtc());
      expect(decision.meta.revision, 5);
    });

    test('le serveur n\'a pas bougé : le delta local est conservé', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(10), serverAt: utc(8)),
        remoteUpdatedAt: utc(8),
      );
      expect(decision.resolution, ConflictResolution.keepLocal);
      expect(decision.meta.status, SyncStatus.pendingUpdate);
    });

    test('écriture distante plus récente : elle gagne (LWW)', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(9), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        remoteRevision: 3,
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.meta.status, SyncStatus.synced);
      expect(decision.meta.serverUpdatedAt, utc(10).toUtc());
    });

    test('écriture locale plus récente : elle reste et repartira', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(11), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        remoteRevision: 9,
      );
      expect(decision.resolution, ConflictResolution.keepLocal);
      expect(decision.meta.hasPendingWork, isTrue);
    });

    test('les horodatages sont comparés en UTC, pas en heure locale', () {
      // 10:00 UTC = 13:00 à Antananarivo (UTC+3). Un téléphone qui stocke
      // l'heure locale ferait perdre l'écriture : le test verrouille l'UTC.
      final local = DateTime.utc(2026, 12, 8, 10);
      final remote = DateTime.utc(2026, 12, 8, 9, 30);
      final decision = policy.resolve(
        local: SyncMeta(
          status: SyncStatus.pendingUpdate,
          localUpdatedAt: local,
          serverUpdatedAt: DateTime.utc(2026, 12, 8, 9),
        ),
        remoteUpdatedAt: remote,
      );
      expect(decision.resolution, ConflictResolution.keepLocal);
    });
  });

  group('Égalité des horodatages', () {
    test('la révision supérieure départage', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(10), serverAt: utc(8), revision: 2),
        remoteUpdatedAt: utc(10),
        remoteRevision: 4,
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.meta.revision, 4);
    });

    test('révision locale supérieure : la version locale reste', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(10), serverAt: utc(8), revision: 7),
        remoteUpdatedAt: utc(10),
        remoteRevision: 4,
      );
      expect(decision.resolution, ConflictResolution.keepLocal);
    });

    test('champs modifiés disjoints : fusion sans perte', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(10), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        localDirtyFields: <String>{'telephone'},
        remoteDirtyFields: <String>{'numero'},
      );
      expect(decision.resolution, ConflictResolution.merged);
      expect(decision.remoteFields, <String>{'numero'});
      expect(decision.conflictFields, isEmpty);
    });

    test('même champ modifié des deux côtés : conflit signalé', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(10), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        localDirtyFields: <String>{'montant', 'details'},
        remoteDirtyFields: <String>{'montant'},
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.meta.status, SyncStatus.conflict);
      expect(decision.conflictFields, <String>['montant']);
    });

    test('fusion désactivée : le serveur gagne, rien n\'est inventé', () {
      const strict = ConflictPolicy(fieldLevelMerge: false);
      final decision = strict.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(10), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        localDirtyFields: <String>{'telephone'},
        remoteDirtyFields: <String>{'numero'},
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.conflictFields, isEmpty);
    });
  });

  group('Suppressions', () {
    test('suppression des deux côtés : suppression confirmée', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingDelete, at: utc(10), isDeleted: true),
        remoteUpdatedAt: utc(10),
        remoteDeleted: true,
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.meta.isDeleted, isFalse);
      expect(decision.meta.status, SyncStatus.synced);
    });

    test('suppression distante plus récente : on s\'aligne', () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(9), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        remoteDeleted: true,
      );
      expect(decision.resolution, ConflictResolution.keepRemote);
      expect(decision.meta.isDeleted, isTrue);
      expect(decision.meta.status, SyncStatus.synced);
    });

    test('une modification locale plus récente ressuscite la ligne (signalé)',
        () {
      final decision = policy.resolve(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(11), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
        remoteDeleted: true,
      );
      expect(decision.resolution, ConflictResolution.keepLocal);
      expect(decision.meta.status, SyncStatus.conflict);
      expect(decision.meta.conflictFields, <String>['__deleted__']);
    });
  });

  group('Pull : ne jamais écraser une saisie non envoyée', () {
    test('écriture locale plus récente que le serveur : ignorée', () {
      final apply = policy.shouldApplyRemote(
        local: localMeta(status: SyncStatus.pendingUpdate, at: utc(12), serverAt: utc(8)),
        remoteUpdatedAt: utc(10),
      );
      expect(apply, isFalse);
    });

    test('tombstone local : le serveur ne ressuscite pas la ligne', () {
      final apply = policy.shouldApplyRemote(
        local: localMeta(status: SyncStatus.pendingDelete, at: utc(12), isDeleted: true),
        remoteUpdatedAt: utc(13),
      );
      expect(apply, isFalse);
    });

    test('entité synchronisée : le delta s\'applique', () {
      final apply = policy.shouldApplyRemote(
        local: localMeta(status: SyncStatus.synced, at: utc(8), serverAt: utc(8)),
        remoteUpdatedAt: utc(9),
      );
      expect(apply, isTrue);
    });

    test('entité jamais vue : le delta s\'applique', () {
      final apply = policy.shouldApplyRemote(
        local: localMeta(status: SyncStatus.pendingCreate, at: utc(8)),
        remoteUpdatedAt: utc(9),
      );
      expect(apply, isTrue);
    });
  });

  group('changedFields', () {
    test('ne remonte que les champs réellement modifiés', () {
      final changed = changedFields(
        before: <String, dynamic>{'id': 'p1', 'nom': 'A', 'numero': 7},
        after: <String, dynamic>{'id': 'p1', 'nom': 'A', 'numero': 9},
      );
      expect(changed, <String>{'numero'});
    });

    test('ignore les horodatages techniques', () {
      final changed = changedFields(
        before: <String, dynamic>{
          'id': 't1',
          'montant': 1000,
          'updatedAt': '2026-12-08T08:00:00.000Z',
        },
        after: <String, dynamic>{
          'id': 't1',
          'montant': 1000,
          'updatedAt': '2026-12-08T09:00:00.000Z',
        },
      );
      expect(changed, isEmpty);
    });

    test('un champ retiré est signalé comme modifié', () {
      final changed = changedFields(
        before: <String, dynamic>{'id': 'p1', 'telephone': '0340000000'},
        after: <String, dynamic>{'id': 'p1'},
      );
      expect(changed, contains('telephone'));
    });
  });

  group('SyncMeta — sérialisation', () {
    test('aller-retour JSON sans perte', () {
      final meta = SyncMeta(
        status: SyncStatus.conflict,
        localUpdatedAt: utc(10),
        serverUpdatedAt: utc(9),
        isDeleted: false,
        revision: 4,
        conflictFields: const <String>['montant'],
      );
      final decoded = SyncMeta.fromJson(meta.toJson());
      expect(decoded.status, meta.status);
      expect(decoded.localUpdatedAt, meta.localUpdatedAt);
      expect(decoded.serverUpdatedAt, meta.serverUpdatedAt);
      expect(decoded.revision, meta.revision);
      expect(decoded.conflictFields, <String>['montant']);
    });

    test('les anciens codes PENDING/SYNCED/ERROR restent lisibles', () {
      expect(SyncStatus.fromCode('SYNCED'), SyncStatus.synced);
      expect(SyncStatus.fromCode('PENDING'), SyncStatus.pendingCreate);
      expect(SyncStatus.fromCode('ERROR'), SyncStatus.pendingCreate);
      expect(SyncStatus.fromCode('pending_delete'), SyncStatus.pendingDelete);
    });
  });
}
