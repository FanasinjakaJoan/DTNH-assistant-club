import 'dart:convert';
import 'dart:io';

import 'package:dtnh_assistant_club/data/local/auth_session_store_impl.dart';
import 'package:dtnh_assistant_club/data/local/hive_type_ids.dart';
import 'package:dtnh_assistant_club/data/local/local_database.dart';
import 'package:dtnh_assistant_club/domain/sync/auth_session_store.dart';
import 'package:flutter_test/flutter_test.dart';

/// Tests de la **session persistante hors-ligne**.
///
/// Le staff travaille souvent dans une salle sans réseau : couper l'application
/// ou redémarrer le téléphone ne doit pas le déconnecter. Ces tests verrouillent
/// le contrat `AuthSessionStore` : aller-retour sans perte, robustesse aux
/// données corrompues, survie à la remise à zéro des données métier.
void main() {
  late Directory tempDir;
  late LocalDatabase database;
  late HiveAuthSessionStore store;

  final expiresAt = DateTime.utc(2026, 12, 8, 18);
  final cachedAt = DateTime.utc(2026, 12, 8, 9);

  AuthSessionSnapshot fullSnapshot() => AuthSessionSnapshot(
        userId: 'user-1',
        email: 'coach@dtnh.mg',
        displayName: 'Coach Tojo',
        avatarUrl: 'https://example.test/avatar.png',
        provider: 'google',
        roles: const <String>['coach', 'tresorier'],
        permissions: const <String>['attendance.write', 'finance.read'],
        accessToken: 'eyJhbGciOiJIUzI1NiJ9.fake',
        accessTokenExpiresAt: expiresAt,
        refreshToken: 'refresh-token-1',
        cachedAt: cachedAt,
      );

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('dtnh_session_');
    database = await LocalDatabase.open(directory: tempDir.path);
    store = HiveAuthSessionStore(database.settingsBox);
  });

  tearDown(() async {
    await database.close();
    if (tempDir.existsSync()) await tempDir.delete(recursive: true);
  });

  group('Aller-retour', () {
    test('une session complète survit à l\'écriture puis à la lecture', () async {
      await store.write(fullSnapshot());

      final restored = store.read()!;
      expect(restored.userId, 'user-1');
      expect(restored.email, 'coach@dtnh.mg');
      expect(restored.displayName, 'Coach Tojo');
      expect(restored.provider, 'google');
      expect(restored.roles, <String>['coach', 'tresorier']);
      expect(restored.permissions, <String>['attendance.write', 'finance.read']);
      expect(restored.accessToken, 'eyJhbGciOiJIUzI1NiJ9.fake');
      expect(restored.accessTokenExpiresAt, expiresAt);
      expect(restored.refreshToken, 'refresh-token-1');
      expect(restored.cachedAt, cachedAt);
    });

    test('la session survit à la réouverture de la base', () async {
      await store.write(fullSnapshot());
      await database.close();

      // Redémarrage à froid : nouvelle ouverture des boxes.
      database = await LocalDatabase.open(directory: tempDir.path);
      final reopened = HiveAuthSessionStore(database.settingsBox);

      final restored = reopened.read();
      expect(restored, isNotNull);
      expect(restored!.hasRole('COACH'), isTrue, reason: 'rôle insensible à la casse');
      expect(restored.can('attendance.write'), isTrue);
    });

    test('aucune session : lecture nulle, pas de crash', () {
      expect(store.read(), isNull);
    });

    test('la déconnexion efface la session', () async {
      await store.write(fullSnapshot());
      await store.clear();
      expect(store.read(), isNull);
    });

    test('une session minimale (sans jeton) reste lisible', () async {
      await store.write(
        AuthSessionSnapshot(userId: 'user-2', cachedAt: cachedAt),
      );
      final restored = store.read()!;
      expect(restored.userId, 'user-2');
      expect(restored.accessToken, isNull);
      expect(restored.isExpired, isTrue);
    });
  });

  group('Robustesse', () {
    test('une valeur corrompue est ignorée au lieu de planter', () async {
      await database.settingsBox.put('auth_session', 'pas du json {{{');
      // On préfère une déconnexion silencieuse à un écran blanc.
      expect(store.read(), isNull);
    });

    test('un document sans user_id est rejeté', () async {
      await database.settingsBox.put(
        'auth_session',
        jsonEncode(<String, dynamic>{'email': 'orphelin@dtnh.mg'}),
      );
      expect(store.read(), isNull);
    });

    test('un jeton expiré est signalé par `isExpired`', () async {
      await store.write(
        AuthSessionSnapshot(
          userId: 'user-3',
          cachedAt: cachedAt,
          accessToken: 'jeton-ancien',
          accessTokenExpiresAt: DateTime.utc(2026, 12, 8, 7),
        ),
      );
      expect(store.read()!.isExpired, isTrue);

      await store.write(fullSnapshot()); // expire à 18:00 UTC
      expect(store.read()!.isExpired, isFalse);
    });

    test('les dates ressortent en UTC', () async {
      await store.write(fullSnapshot());
      final restored = store.read()!;
      expect(restored.accessTokenExpiresAt!.isUtc, isTrue);
      expect(restored.cachedAt.isUtc, isTrue);
    });
  });

  group('Session et remise à zéro des données', () {
    test('la remise à zéro des données métier ne déconnecte pas', () async {
      await store.write(fullSnapshot());
      await database.clearData();
      // Les préférences d'appareil et la session sont conservées : le staff
      // reste connecté après un nettoyage des données de démonstration.
      expect(store.read()?.userId, 'user-1');
    });

    test('l\'effacement total déconnecte', () async {
      await store.write(fullSnapshot());
      await database.clearAll();
      expect(store.read(), isNull);
    });
  });

  group('Identifiants de type Hive', () {
    test('les identifiants existants ne changent jamais de valeur', () {
      // Garde-fou : réattribuer un id rendrait les données locales existantes
      // illisibles au redémarrage suivant.
      expect(HiveTypeIds.attendanceEntry, 1);
      expect(HiveTypeIds.financialTransaction, 2);
      expect(HiveTypeIds.syncQueueItem, 3);
      expect(HiveTypeIds.player, 4);
      expect(HiveTypeIds.syncState, 5);
    });

    test('les noms de boxes sont uniques et versionnés', () {
      final boxes = <String>{
        HiveBoxes.attendance,
        HiveBoxes.transactions,
        HiveBoxes.players,
        HiveBoxes.syncQueue,
        HiveBoxes.settings,
        HiveBoxes.syncState,
      };
      expect(boxes, hasLength(6));
      for (final name in boxes) {
        expect(name, endsWith('_v1'));
      }
    });
  });
}
