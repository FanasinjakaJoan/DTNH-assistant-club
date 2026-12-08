import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// Serveur de synchronisation **en mémoire** pour les tests.
///
/// Il simule l'Edge Function `dtnh-sync` (actions `ping`, `push`, `pull`) avec
/// les propriétés du vrai serveur qui comptent pour la robustesse :
///
/// - **idempotence** par UUID client (rejouer un lot ne crée pas de doublon) ;
/// - **horloge serveur** unique pour toutes les écritures (le LWW compare des
///   dates issues d'une seule horloge, jamais de l'horloge d'un téléphone) ;
/// - **suppressions logiques** (`deleted_at`) propagées au pull ;
/// - **delta** paginé par `(updated_at, id)` ;
/// - **pannes injectables** : on peut couper le réseau en plein envoi
///   (`failEvery = 2` => une requête sur deux échoue) et vérifier qu'aucune
///   saisie n'est perdue.
///
/// Il tient lieu de `MockClient` : `FakeSyncServer.client` se branche
/// directement dans `AppsScriptClient(httpClient: ...)`.
class FakeSyncServer {
  FakeSyncServer({this.secret = 'test-secret', DateTime? now})
      : _now = now ?? DateTime.utc(2026, 12, 8, 6);

  final String secret;

  /// Base de temps contrôlée : chaque écriture avance l'horloge d'une seconde,
  /// ce qui rend les assertions déterministes.
  DateTime _now;

  /// Lignes stockées : `entity` -> `id` -> enregistrement.
  final Map<String, Map<String, _StoredRow>> _rows =
      <String, Map<String, _StoredRow>>{};

  /// Journal des lots reçus (pour les assertions d'idempotence).
  final List<Map<String, dynamic>> receivedBatches = <Map<String, dynamic>>[];

  /// Lots déjà traités (rejeu => `duplicate`).
  final Set<String> _processedBatches = <String>{};

  /// Nombre de requêtes reçues, toutes actions confondues.
  int requestCount = 0;

  /// Coupe le réseau une requête sur N (`0` = jamais). Sert aux tests de
  /// « micro-coupure pendant l'envoi ».
  int failEvery = 0;

  /// Simule un serveur totalement injoignable (avion + serveur down).
  bool offline = false;

  /// Pages maximales renvoyées par pull (teste la pagination).
  int pageLimit = 500;

  /// Construit le client HTTP à injecter dans `AppsScriptClient`.
  MockClient get client => MockClient(_handle);

  Map<String, Map<String, _StoredRow>> get tables => _rows;

  /// Raccourci : enregistrements actifs d'un type (hors tombstones).
  List<Map<String, dynamic>> active(String entity) => (_rows[entity] ?? {})
      .values
      .where((row) => row.deletedAt == null)
      .map((row) => row.payload)
      .toList();

  /// Tous les enregistrements d'un type, tombstones compris.
  List<Map<String, dynamic>> all(String entity) =>
      (_rows[entity] ?? {}).values.map((row) => row.payload).toList();

  /// Pré-remplit le serveur (état initial venu d'un autre appareil).
  void seed(String entity, Map<String, dynamic> payload, {DateTime? updatedAt}) {
    final id = payload['id']?.toString() ?? '';
    if (id.isEmpty) throw ArgumentError('payload sans id');
    final at = (updatedAt ?? _tick()).toUtc();
    _rows.putIfAbsent(entity, () => <String, _StoredRow>{})[id] = _StoredRow(
      payload: Map<String, dynamic>.from(payload)
        ..['updated_at'] = at.toIso8601String(),
      updatedAt: at,
      revision: 1,
      deletedAt: null,
    );
  }

  DateTime _tick() {
    _now = _now.add(const Duration(seconds: 1));
    return _now;
  }

  Future<http.Response> _handle(http.Request request) async {
    requestCount++;
    if (offline) {
      throw const SocketLikeException('Réseau injoignable (simulation).');
    }
    if (failEvery > 0 && requestCount % failEvery == 0) {
      throw const SocketLikeException('Coupure réseau (simulation).');
    }

    Map<String, dynamic> body;
    try {
      final decoded = jsonDecode(request.body);
      if (decoded is! Map<String, dynamic>) {
        return _json(<String, dynamic>{'ok': false, 'message': 'Corps invalide'}, 400);
      }
      body = decoded;
    } on FormatException {
      return _json(<String, dynamic>{'ok': false, 'message': 'JSON invalide'}, 400);
    }

    final action = (body['action'] ?? 'push').toString();
    final serverTime = DateTime.now().toUtc().toIso8601String();

    switch (action) {
      case 'ping':
        return _json(<String, dynamic>{
          'ok': true,
          'message': 'pong',
          'serverTime': serverTime,
          'identity': 'secret',
        });
      case 'push':
        if (body['secret'] != secret) {
          return _json(<String, dynamic>{'ok': false, 'message': 'Secret invalide'}, 401);
        }
        return _push(body, serverTime);
      case 'pull':
        if (body['secret'] != secret) {
          return _json(<String, dynamic>{'ok': false, 'message': 'Secret invalide'}, 401);
        }
        return _pull(body, serverTime);
      default:
        return _json(
          <String, dynamic>{'ok': false, 'message': 'Action inconnue : $action'},
          400,
        );
    }
  }

  http.Response _push(Map<String, dynamic> body, String serverTime) {
    receivedBatches.add(body);
    final batchId = body['batchId']?.toString();
    final items = (body['items'] as List?) ?? const <dynamic>[];

    // Rejeu d'un lot déjà traité : on répond `duplicate` sans réécrire, comme
    // l'Edge Function (`idempotentReplay`). C'est ce qui protège du scénario
    // « réponse perdue, le client renvoie le même lot ».
    if (batchId != null && _processedBatches.contains(batchId)) {
      return _json(<String, dynamic>{
        'ok': true,
        'message': 'Lot déjà traité (rejeu idempotent).',
        'serverTime': serverTime,
        'replayed': true,
        'results': <Map<String, dynamic>>[
          for (final raw in items)
            <String, dynamic>{
              'id': raw is Map ? (raw['id'] ?? '').toString() : '',
              'status': 'duplicate',
            },
        ],
      }, 200);
    }

    final results = <Map<String, dynamic>>[];

    for (final raw in items) {
      if (raw is! Map) {
        results.add(<String, dynamic>{'id': '', 'status': 'error'});
        continue;
      }
      final item = <String, dynamic>{
        for (final entry in raw.entries) entry.key.toString(): entry.value,
      };
      final entity = (item['entityType'] ?? item['entity'] ?? '').toString();
      final data = (item['payload'] as Map?)?.cast<String, dynamic>() ??
          (item['data'] as Map?)?.cast<String, dynamic>() ??
          <String, dynamic>{};
      // ⚠️ Le client fait correspondre `results[]` à l'**id d'item de file**
      // (`SheetBatchResponse.resultFor`), pas à l'id métier : c'est cet id qui
      // doit être renvoyé, sinon le moteur conclut à un échec et rejoue.
      final itemId = (item['id'] ?? '').toString();
      final businessId = (item['entityId'] ?? data['id'] ?? itemId).toString();
      if (businessId.isEmpty || !_known(entity)) {
        results.add(<String, dynamic>{'id': itemId, 'status': 'error'});
        continue;
      }
      final id = businessId;
      final table = _rows.putIfAbsent(entity, () => <String, _StoredRow>{});
      final existing = table[id];
      final at = _tick();

      if ((item['operation'] ?? 'upsert').toString() == 'delete') {
        table[id] = _StoredRow(
          payload: <String, dynamic>{
            ...(existing?.payload ?? data),
            'id': id,
            'is_deleted': true,
            'updated_at': at.toIso8601String(),
          },
          updatedAt: at,
          revision: (existing?.revision ?? 0) + 1,
          deletedAt: at,
        );
        results.add(<String, dynamic>{'id': id, 'status': 'ok'});
        continue;
      }

      table[id] = _StoredRow(
        payload: <String, dynamic>{
          ...data,
          'id': id,
          'is_deleted': false,
          'updated_at': at.toIso8601String(),
        },
        updatedAt: at,
        revision: (existing?.revision ?? 0) + 1,
        deletedAt: null,
      );
      results.add(<String, dynamic>{'id': id, 'status': 'ok'});
    }

    if (batchId != null) _processedBatches.add(batchId);

    return _json(<String, dynamic>{
      'ok': true,
      'message': 'Lot reçu',
      'serverTime': serverTime,
      'identity': 'secret',
      'results': results,
    });
  }

  http.Response _pull(Map<String, dynamic> body, String serverTime) {
    final since = DateTime.tryParse((body['since'] ?? '').toString())?.toUtc();
    final cursor = body['cursor']?.toString();
    var cursorAt = since;
    var cursorId = '';
    if (cursor != null && cursor.contains('|')) {
      final parts = cursor.split('|');
      cursorAt = DateTime.tryParse(parts[0])?.toUtc();
      cursorId = parts[1];
    }
    final requested = (body['entities'] as List?)
            ?.map((value) => value.toString())
            .toSet() ??
        <String>{'player', 'attendance', 'transaction'};
    final limit = ((body['limit'] as num?)?.toInt() ?? pageLimit).clamp(1, 1000);

    final candidates = <_Candidate>[];
    for (final entry in _rows.entries) {
      if (!requested.contains(entry.key)) continue;
      for (final row in entry.value.entries) {
        final stored = row.value;
        if (cursorAt != null) {
          if (!stored.updatedAt.isAfter(cursorAt)) continue;
        }
        candidates.add(_Candidate(entry.key, row.key, stored));
      }
    }
    candidates.sort((a, b) {
      final byTime = a.row.updatedAt.compareTo(b.row.updatedAt);
      return byTime != 0 ? byTime : a.id.compareTo(b.id);
    });

    final page = candidates.take(limit).toList();
    final hasMore = candidates.length > page.length;
    final records = <String, List<Map<String, dynamic>>>{
      'player': <Map<String, dynamic>>[],
      'attendance': <Map<String, dynamic>>[],
      'transaction': <Map<String, dynamic>>[],
    };
    for (final candidate in page) {
      records[candidate.entity]!.add(<String, dynamic>{
        ...candidate.row.payload,
        'revision': candidate.row.revision,
        'is_deleted': candidate.row.deletedAt != null,
      });
    }

    final last = page.isEmpty ? null : page.last;
    return _json(<String, dynamic>{
      'ok': true,
      'message': hasMore ? 'Page suivante disponible.' : 'Delta appliqué.',
      'serverTime': serverTime,
      'hasMore': hasMore,
      'cursor': last == null
          ? null
          : '${last.row.updatedAt.toIso8601String()}|${last.id}',
      'count': page.length,
      'records': records,
    });
  }

  static bool _known(String entity) =>
      entity == 'player' || entity == 'attendance' || entity == 'transaction';

  http.Response _json(Map<String, dynamic> payload, int status) =>
      http.Response(
        jsonEncode(payload),
        status,
        headers: const <String, String>{'content-type': 'application/json'},
      );
}

class _StoredRow {
  _StoredRow({
    required this.payload,
    required this.updatedAt,
    required this.revision,
    required this.deletedAt,
  });

  final Map<String, dynamic> payload;
  final DateTime updatedAt;
  final int revision;
  final DateTime? deletedAt;
}

class _Candidate {
  const _Candidate(this.entity, this.id, this.row);

  final String entity;
  final String id;
  final _StoredRow row;
}

/// Exception réseau : `http` remonte les coupures sous forme d'exception ;
/// les tests doivent voir le même comportement qu'avec un vrai socket.
class SocketLikeException implements Exception {
  const SocketLikeException(this.message);

  final String message;

  @override
  String toString() => message;
}
