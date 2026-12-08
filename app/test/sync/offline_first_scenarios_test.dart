import 'dart:io';

import 'package:dtnh_assistant_club/data/local/dao/attendance_dao.dart';
import 'package:dtnh_assistant_club/data/local/dao/player_dao.dart';
import 'package:dtnh_assistant_club/data/local/dao/sync_queue_dao.dart';
import 'package:dtnh_assistant_club/data/local/dao/sync_state_dao.dart';
import 'package:dtnh_assistant_club/data/local/dao/transaction_dao.dart';
import 'package:dtnh_assistant_club/data/local/local_database.dart';
import 'package:dtnh_assistant_club/data/remote/apps_script_client.dart';
import 'package:dtnh_assistant_club/data/repositories/attendance_repository_impl.dart';
import 'package:dtnh_assistant_club/data/repositories/player_repository_impl.dart';
import 'package:dtnh_assistant_club/data/repositories/settings_repository_impl.dart';
import 'package:dtnh_assistant_club/data/repositories/sync_queue_repository_impl.dart';
import 'package:dtnh_assistant_club/data/repositories/transaction_repository_impl.dart';
import 'package:dtnh_assistant_club/domain/entities/financial_transaction.dart';
import 'package:dtnh_assistant_club/domain/entities/player.dart';
import 'package:dtnh_assistant_club/domain/entities/sync_metadata.dart';
import 'package:dtnh_assistant_club/domain/enums/attendance_status.dart';
import 'package:dtnh_assistant_club/domain/enums/sync_enums.dart';
import 'package:dtnh_assistant_club/domain/enums/sync_target.dart';
import 'package:dtnh_assistant_club/domain/enums/team_category.dart';
import 'package:dtnh_assistant_club/domain/enums/transaction_enums.dart';
import 'package:dtnh_assistant_club/sync/pull_service.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_sync_server.dart';

/// **Scénarios de bout en bout du socle hors-ligne.**
///
/// Chaque test correspond à une exigence du cahier des charges :
///
/// | Test | Exigence |
/// |------|----------|
/// | création / modification / suppression hors-ligne | tout fonctionne sans réseau |
/// | micro-coupure pendant l'envoi | aucune perte, rejeu idempotent |
/// | fusion création+modification | coalescence de la file |
/// | annulation création+suppression | l'entrée disparaît de la file |
/// | backoff exponentiel | 2 s, 4 s, 8 s… et blocage du réessai immédiat |
/// | pull | le delta descend, les tombstones aussi |
/// | pull vs saisie locale | le pull n'écrase jamais un travail non poussé |
void main() {
  late Directory tempDir;
  late LocalDatabase database;
  late SyncQueueDao queueDao;
  late SyncQueueRepositoryImpl queue;
  late PlayerRepositoryImpl players;
  late TransactionRepositoryImpl transactions;
  late AttendanceRepositoryImpl attendance;
  late SettingsRepositoryImpl settings;
  late SyncStateDao state;

  // L'URL n'est jamais appelée : `FakeSyncServer` intercepte le client HTTP.
  const endpoint = 'https://dtnh.test/functions/v1/dtnh-sync';
  final base = DateTime.utc(2026, 12, 1, 8);

  var counter = 0;

  Player newPlayer(String name, {int? jersey}) => Player(
        id: 'player-${counter++}',
        fullName: name,
        category: TeamCategory.u16,
        jerseyNumber: jersey,
        createdAt: base,
        updatedAt: base,
      );

  setUp(() async {
    counter = 0;
    tempDir = await Directory.systemTemp.createTemp('dtnh_offline_');
    database = await LocalDatabase.open(directory: tempDir.path);
    queueDao = SyncQueueDao(database);
    state = SyncStateDao(database);
    queue = SyncQueueRepositoryImpl(dao: queueDao);
    players = PlayerRepositoryImpl(dao: PlayerDao(database), queue: queue);
    transactions = TransactionRepositoryImpl(
      dao: TransactionDao(database),
      queue: queue,
    );
    attendance = AttendanceRepositoryImpl(
      dao: AttendanceDao(database),
      queue: queue,
    );
    settings = SettingsRepositoryImpl(database.settingsBox);
    await settings.updateSupabase(url: endpoint, secret: 'test-secret');
    await settings.updateSyncTarget(SyncTarget.supabase);
  });

  tearDown(() async {
    await database.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  PullService pullServiceFor(AppsScriptClient client) => PullService(
        queue: queue,
        entities: queueDao,
        state: state,
        client: client,
        settings: settings,
      );

  group('Hors-ligne : tout fonctionne sans réseau', () {
    test('création hors-ligne : écrite localement, en file, jamais perdue',
        () async {
      final player = newPlayer('Rakotobe Fandresena', jersey: 7);
      await players.upsert(player);

      // 1. Visible immédiatement (optimistic UI).
      final reloaded = (await players.all()).singleWhere((p) => p.id == player.id);
      expect(reloaded.fullName, 'Rakotobe Fandresena');
      expect(reloaded.meta.status, SyncStatus.pendingCreate);

      // 2. La file contient exactement une mutation, prête à partir.
      final pending = queueDao.pendingBatch();
      expect(pending, hasLength(1));
      expect(pending.single.entityType, SyncEntityType.player);
      expect(pending.single.operation, SyncOperation.create);
      expect(pending.single.entityId, player.id);
      expect(pending.single.idempotencyKey, isNotNull);

      // 3. Rien n'a encore été envoyé : la saisie attend le réseau.
      expect(queueDao.countOutstanding(), 1);
    });

    test('modification hors-ligne : fusionnée dans la même entrée de file',
        () async {
      final player = newPlayer('Andriamihaja Tsiory', jersey: 4);
      await players.upsert(player);
      await players.upsert(
        player.copyWith(jerseyNumber: 9, fullName: 'Andriamihaja Tsiory'),
      );

      final pending = queueDao.pendingBatch();
      // Coalescence : la création **et** la modification ne font qu'un envoi.
      expect(pending, hasLength(1));
      expect(pending.single.operation, SyncOperation.create);
      expect(pending.single.payload['numero'], 9);
      expect(queueDao.countOutstanding(), 1);
    });

    test('suppression hors-ligne : tombstone local, file annulée', () async {
      final player = newPlayer('Supprime Test', jersey: 2);
      await players.upsert(player);
      await players.delete(player.id);

      // La ligne reste en base (historique) mais marquée supprimée.
      final stored = database.playerBox.get(player.id)!;
      expect(stored.meta.isDeleted, isTrue);
      expect(stored.meta.status, SyncStatus.pendingDelete);

      // Création + suppression dans la même session : la file est vidée,
      // rien ne part au serveur (l'entité n'y a jamais existé).
      expect(queueDao.countOutstanding(), 0);
    });

    test('création puis suppression après envoi : une suppression part',
        () async {
      final player = newPlayer('Parti Puis Revenu', jersey: 11);
      await players.upsert(player);
      final created = queueDao.findPendingFor(
        entityType: SyncEntityType.player,
        entityId: player.id,
      )!;
      // Simule un envoi réussi : la création n'est plus en attente.
      await queueDao.markSynced(ids: <String>[created.id], batchId: 'seed');
      await players.delete(player.id);

      final pending = queueDao.pendingBatch();
      expect(pending, hasLength(1));
      expect(pending.single.operation, SyncOperation.delete);
    });

    test('modification d\'un joueur déjà synchronisé : pendingUpdate', () async {
      final player = newPlayer('Delta Local', jersey: 3);
      await players.upsert(player);
      final created = queueDao.findPendingFor(
        entityType: SyncEntityType.player,
        entityId: player.id,
      )!;
      await queueDao.markSynced(ids: <String>[created.id], batchId: 'seed');

      await players.upsert(player.copyWith(phone: '0341122334'));
      final pending = queueDao.pendingBatch();
      expect(pending, hasLength(1));
      expect(pending.single.operation, SyncOperation.update);
      expect(pending.single.syncStatus, SyncStatus.pendingUpdate);
    });
  });

  group('Micro-coupure pendant l\'envoi', () {
    test('une coupure laisse la file intacte, un rejeu ne duplique rien',
        () async {
      final server = FakeSyncServer();
      final client = AppsScriptClient(httpClient: server.client);

      final player = newPlayer('Coupure Reseau', jersey: 5);
      await players.upsert(player);
      final item = queueDao.findPendingFor(
        entityType: SyncEntityType.player,
        entityId: player.id,
      )!;

      // --- L'envoi échoue (réseau coupé au moment du POST).
      server.offline = true;
      await expectLater(
        client.sendBatch(
          webhookUrl: endpoint,
          secret: 'test-secret',
          deviceId: 'device-test',
          batchId: 'batch-a',
          entries: <SheetBatchEntry>[SheetBatchEntry(item: item)],
        ),
        throwsA(isA<Exception>()),
      );
      expect(queueDao.countOutstanding(), 1);

      // --- Le réseau revient : le même lot repart et réussit.
      server.offline = false;
      final response = await client.sendBatch(
        webhookUrl: endpoint,
        secret: 'test-secret',
        deviceId: 'device-test',
        batchId: 'batch-a',
        entries: <SheetBatchEntry>[SheetBatchEntry(item: item)],
      );
      expect(response.ok, isTrue);
      expect(server.active('player'), hasLength(1));
      expect(server.active('player').single['nom'], 'Coupure Reseau');

      // --- Le même lot est rejoué (réponse perdue côté client) : le serveur
      // répond `duplicate`, aucune ligne supplémentaire.
      final replay = await client.sendBatch(
        webhookUrl: endpoint,
        secret: 'test-secret',
        deviceId: 'device-test',
        batchId: 'batch-a',
        entries: <SheetBatchEntry>[SheetBatchEntry(item: item)],
      );
      expect(replay.ok, isTrue);
      expect(replay.resultFor(item.id)?.duplicate, isTrue);
      expect(server.active('player'), hasLength(1));
    });

    test('une coupure une requête sur deux ne perd aucune mutation', () async {
      final server = FakeSyncServer()..failEvery = 2;
      final client = AppsScriptClient(httpClient: server.client);

      // 3 joueurs créés hors-ligne, puis envoi par lots successifs.
      for (var i = 0; i < 3; i++) {
        await players.upsert(newPlayer('Joueur $i', jersey: i));
      }
      final items = queueDao.pendingBatch();
      expect(items, hasLength(3));

      var sent = 0;
      for (final item in items) {
        var attempts = 0;
        var done = false;
        while (!done && attempts < 6) {
          attempts++;
          try {
            final response = await client.sendBatch(
              webhookUrl: endpoint,
              secret: 'test-secret',
              deviceId: 'device-test',
              batchId: 'batch-${item.seq}-$attempts',
              entries: <SheetBatchEntry>[SheetBatchEntry(item: item)],
            );
            done = response.ok;
            if (done) sent++;
          } on Object {
            // Coupure : on réessaie. La file n'est jamais vidée avant succès.
          }
        }
        expect(done, isTrue, reason: 'réessai borné : $attempts essais');
      }

      expect(sent, 3);
      expect(server.active('player'), hasLength(3));
    });

    test('un item en échec est retenté, jamais supprimé de la file', () async {
      final server = FakeSyncServer()..offline = true;
      final client = AppsScriptClient(httpClient: server.client);
      await players.upsert(newPlayer('Echec Reseau', jersey: 6));
      final item = queueDao.pendingBatch().single;

      await expectLater(
        client.sendBatch(
          webhookUrl: endpoint,
          secret: 'test-secret',
          deviceId: 'device-test',
          batchId: 'b-fail',
          entries: <SheetBatchEntry>[SheetBatchEntry(item: item)],
        ),
        throwsA(isA<Exception>()),
      );
      await queueDao.markError(itemId: item.id, error: 'Réseau injoignable');

      // L'entrée reste (avec son compteur d'essais) : rien n'est perdu.
      final failed = queueDao.byId(item.id)!;
      expect(failed.attempts, 1);
      expect(failed.lastError, 'Réseau injoignable');
      expect(queueDao.countOutstanding(), 1);
    });
  });

  group('Pull : delta descendant', () {
    test('applique les créations distantes et avance le curseur', () async {
      final server = FakeSyncServer()
        ..seed('player', <String, dynamic>{
          'id': 'srv-p1',
          'nom': 'Serveur Joueur',
          'categorie': 'U16',
          'numero': 3,
          'actif': true,
        });
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);

      final report = await pull.pull();
      expect(report.error, isNull);
      expect(report.fetched, 1);
      expect(report.applied, 1);

      final applied = database.playerBox.get('srv-p1');
      expect(applied, isNotNull);
      expect(applied!.fullName, 'Serveur Joueur');
      expect(applied.meta.status, SyncStatus.synced);
      expect(state.read().lastPulledAt, isNotNull);
    });

    test('le second pull ne renvoie rien (delta, pas full)', () async {
      final server = FakeSyncServer()
        ..seed('player', <String, dynamic>{
          'id': 'srv-p1',
          'nom': 'Serveur Joueur',
          'categorie': 'U16',
          'numero': 3,
          'actif': true,
        });
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);

      await pull.pull();
      final second = await pull.pull();
      expect(second.fetched, 0);
      expect(second.applied, 0);
    });

    test('une suppression distante devient un tombstone local', () async {
      final server = FakeSyncServer()
        ..seed('player', <String, dynamic>{
          'id': 'srv-p2',
          'nom': 'A Supprimer',
          'categorie': 'U16',
          'numero': 8,
          'actif': true,
        });
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);
      await pull.pull();
      expect(database.playerBox.get('srv-p2')!.meta.isDeleted, isFalse);

      // Le serveur supprime la ligne (tombstone) : le pull doit la propager.
      server.seed('player', <String, dynamic>{
        'id': 'srv-p2',
        'nom': 'A Supprimer',
        'categorie': 'U16',
        'numero': 8,
        'actif': false,
        'is_deleted': true,
      });
      final report = await pull.pull();
      expect(report.deletions, 1);
      expect(database.playerBox.get('srv-p2')!.meta.isDeleted, isTrue);
    });

    test('le pull n\'écrase pas une saisie locale non poussée', () async {
      // Le serveur connaît une version ancienne du joueur.
      final server = FakeSyncServer()
        ..seed(
          'player',
          <String, dynamic>{
            'id': 'p-local',
            'nom': 'Nom Serveur',
            'categorie': 'U16',
            'numero': 3,
            'actif': true,
          },
          updatedAt: DateTime.utc(2026, 12, 1),
        );
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);

      // L'utilisateur modifie le joueur **hors-ligne** (plus récent que le
      // serveur, mais jamais envoyé).
      await players.upsert(
        Player(
          id: 'p-local',
          fullName: 'Nom Local Corrige',
          category: TeamCategory.u16,
          jerseyNumber: 3,
          createdAt: base,
          updatedAt: DateTime.utc(2026, 12, 8),
          meta: SyncMeta.localOnly(DateTime.utc(2026, 12, 8)),
        ),
      );

      final report = await pull.pull();
      expect(report.skipped, greaterThanOrEqualTo(1));
      // La correction locale survit : elle partira au push.
      final stored = database.playerBox.get('p-local')!;
      expect(stored.fullName, 'Nom Local Corrige');
      expect(stored.meta.hasPendingWork, isTrue);
    });

    test('une coupure réseau pendant le pull n\'avance pas le curseur',
        () async {
      final server = FakeSyncServer()
        ..seed('player', <String, dynamic>{
          'id': 'srv-p3',
          'nom': 'Delta Perdu',
          'categorie': 'U16',
          'numero': 1,
          'actif': true,
        });
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);

      server.offline = true;
      final failed = await pull.pull();
      expect(failed.error, isNotNull);
      expect(state.read().lastPulledAt, isNull);

      // Le réseau revient : le delta est bien récupéré (rien n'a été sauté).
      server.offline = false;
      final ok = await pull.pull();
      expect(ok.applied, 1);
      expect(database.playerBox.get('srv-p3'), isNotNull);
    });

    test('une ligne écrite pendant la synchro n\'est jamais sautée', () async {
      // Reproduit le bug classique du delta : le serveur répond avec son heure
      // *de traitement*, postérieure aux lignes renvoyées. Si le client
      // persistait cette heure comme borne, une ligne écrite entre-temps
      // disparaîtrait pour toujours.
      final server = FakeSyncServer()
        ..seed('player', <String, dynamic>{
          'id': 'early',
          'nom': 'Tot',
          'categorie': 'U16',
          'numero': 1,
          'actif': true,
        });
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);

      await pull.pull();
      final watermark = state.read().lastPulledAt!;
      // Le point d'eau ne dépasse jamais la date des lignes reçues.
      final received = DateTime.parse(
        server.all('player').single['updated_at'] as String,
      ).toUtc();
      expect(watermark.isAfter(received), isFalse);

      // Une écriture arrive « juste après » : le prochain delta la voit.
      server.seed('player', <String, dynamic>{
        'id': 'late',
        'nom': 'Tardif',
        'categorie': 'U16',
        'numero': 2,
        'actif': true,
      });
      final second = await pull.pull();
      expect(second.fetched, 1);
      expect(database.playerBox.get('late'), isNotNull);
      expect(database.playerBox.get('early'), isNotNull);
    });

    test('le pull complet ignore le curseur et rafraîchit tout', () async {
      final server = FakeSyncServer()
        ..seed('player', <String, dynamic>{
          'id': 'full-1',
          'nom': 'Rafraichi',
          'categorie': 'U16',
          'numero': 1,
          'actif': true,
        });
      final client = AppsScriptClient(httpClient: server.client);
      final pull = pullServiceFor(client);
      await pull.pull();

      final full = await pull.pull(full: true);
      expect(full.fetched, 1, reason: 'le pull complet relit depuis l\'origine');
    });

    test('cible Apps Script : pull signalé non supporté, sans erreur',
        () async {
      await settings.updateSyncTarget(SyncTarget.appsScript);
      final server = FakeSyncServer();
      final pull = pullServiceFor(AppsScriptClient(httpClient: server.client));

      final report = await pull.pull();
      expect(report.isSupported, isFalse);
      expect(report.error, isNull);
      expect(report.skippedReason, contains('pull'));
      // Aucune requête n'a été émise : on n'essaie même pas.
      expect(server.requestCount, 0);
    });
  });

  group('File d\'attente : ordre, backoff, conflits', () {
    test('ordre FIFO strict respecté', () async {
      final first = newPlayer('Premier', jersey: 1);
      final second = newPlayer('Second', jersey: 2);
      await players.upsert(first);
      await players.upsert(second);

      final firstItem = queueDao.findPendingFor(
        entityType: SyncEntityType.player,
        entityId: first.id,
      )!;
      final secondItem = queueDao.findPendingFor(
        entityType: SyncEntityType.player,
        entityId: second.id,
      )!;
      expect(secondItem.seq, greaterThan(firstItem.seq));
      expect(queueDao.pendingBatch().first.entityId, first.id);
    });

    test('échec : backoff exponentiel bloque le réessai immédiat', () async {
      await players.upsert(newPlayer('Backoff', jersey: 6));
      final item = queueDao.pendingBatch().single;

      await queueDao.markError(itemId: item.id, error: 'Réseau injoignable');
      final failed = queueDao.byId(item.id)!;
      expect(failed.attempts, 1);
      expect(failed.nextAttemptAt, isNotNull);
      expect(
        failed.nextAttemptAt!.isAfter(DateTime.now().toUtc()),
        isTrue,
        reason: 'le backoff doit retarder le prochain essai',
      );
      // Un lot automatique ne reprend pas cet item tout de suite…
      expect(queueDao.pendingBatch(), isEmpty);
      // …mais une synchronisation manuelle force le passage.
      expect(queueDao.pendingBatch(force: true), hasLength(1));
    });

    test('le backoff double à chaque échec, plafonné', () async {
      await players.upsert(newPlayer('Backoff Double', jersey: 6));
      var item = queueDao.pendingBatch().single;

      final delays = <Duration>[];
      for (var i = 0; i < 6; i++) {
        await queueDao.markError(itemId: item.id, error: 'Échec ${i + 1}');
        item = queueDao.byId(item.id)!;
        final next = item.nextAttemptAt!;
        delays.add(next.difference(DateTime.now().toUtc()));
      }

      // Progression exponentielle : chaque délai est au moins ~1,9× le
      // précédent, jusqu'au plafond (16 min).
      for (var i = 1; i < delays.length; i++) {
        expect(
          delays[i].inSeconds,
          greaterThanOrEqualTo(delays[i - 1].inSeconds * 1.5),
          reason: 'délais observés : ${delays.map((d) => d.inSeconds)}',
        );
      }
      expect(
        delays.last.inMinutes,
        lessThanOrEqualTo(16),
        reason: 'le plafond doit rester raisonnable (batterie)',
      );
    });

    test('un item en conflit est isolé et n\'est pas renvoyé', () async {
      await players.upsert(newPlayer('Conflit', jersey: 7));
      final item = queueDao.pendingBatch().single;
      await queueDao.markConflict(
        itemId: item.id,
        fields: const <String>['numero'],
        message: 'Champ numero modifié des deux côtés',
      );

      final conflicted = queueDao.byId(item.id)!;
      expect(conflicted.syncStatus, SyncStatus.conflict);
      expect(conflicted.conflictFields, <String>['numero']);
      // Un conflit n'est jamais poussé automatiquement : il faut un arbitrage.
      expect(queueDao.pendingBatch(), isEmpty);
      expect(queueDao.pendingBatch(force: true), isEmpty);
    });

    test('« garder ma version » remet l\'item dans le circuit', () async {
      await players.upsert(newPlayer('Arbitrage', jersey: 7));
      final item = queueDao.pendingBatch().single;
      await queueDao.markConflict(
        itemId: item.id,
        fields: const <String>['numero'],
        message: 'Conflit',
      );
      await queueDao.resetForRetry(item.id);

      final retried = queueDao.byId(item.id)!;
      expect(retried.syncStatus.isPending, isTrue);
      expect(retried.conflictFields, isEmpty);
      expect(queueDao.pendingBatch(), hasLength(1));
    });

    test('« garder la version serveur » retire l\'entrée de la file', () async {
      await players.upsert(newPlayer('Abandon', jersey: 7));
      final item = queueDao.pendingBatch().single;
      await queue.discard(item.id);
      expect(queueDao.byId(item.id), isNull);
      expect(queueDao.countOutstanding(), 0);
    });
  });

  group('Transactions et présences : mêmes garanties', () {
    test('transaction créée hors-ligne, visible et en file', () async {
      final tx = FinancialTransaction(
        id: 'tx-1',
        date: DateTime.utc(2026, 12, 8),
        flow: TransactionFlow.expense,
        category: TransactionCategory.autreSortie,
        amount: 150000,
        paymentMethod: PaymentMethod.cash,
        details: 'Ballons',
        authorId: 'coach-1',
        authorName: 'Coach Tojo',
        createdAt: base,
        updatedAt: base,
      );
      await transactions.save(tx);

      final stored = await transactions.findById('tx-1');
      expect(stored!.amount, 150000);
      expect(queueDao.countOutstanding(), 1);
      expect(
        queueDao.pendingBatch().single.entityType,
        SyncEntityType.transaction,
      );
    });

    test('pointage d\'une séance complète hors-ligne', () async {
      final player = newPlayer('Present Seance', jersey: 1);
      await players.upsert(player);
      final playerItem = queueDao.pendingBatch().single;
      await queueDao.markSynced(ids: <String>[playerItem.id], batchId: 'seed');

      await attendance.saveSession(
        category: TeamCategory.u16,
        date: DateTime(2026, 12, 8),
        players: <Player>[player],
        statuses: <String, AttendanceStatus>{
          player.id: AttendanceStatus.present,
        },
        authorId: 'coach-1',
        authorName: 'Coach Tojo',
      );

      final session = await attendance.entriesForSession(
        category: TeamCategory.u16,
        date: DateTime(2026, 12, 8),
      );
      expect(session, hasLength(1));
      expect(session.single.status, AttendanceStatus.present);
      expect(queueDao.countOutstanding(), 1);
      expect(
        queueDao.pendingBatch().single.entityType,
        SyncEntityType.attendance,
      );
    });
  });
}
