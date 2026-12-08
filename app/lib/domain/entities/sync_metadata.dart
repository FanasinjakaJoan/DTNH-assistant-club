/// Métadonnées de synchronisation **persistées sur chaque entité métier**.
///
/// C'est le socle du fonctionnement 100 % hors-ligne : une entité sait toujours
/// d'où elle vient et où elle en est, sans jointure ni appel réseau.
///
/// | Champ | Rôle |
/// |---|---|
/// | `status` | cycle de vie local (`synced`, `pending_*`, `conflict`…) |
/// | `localUpdatedAt` | horodatage UTC de la dernière écriture **sur ce téléphone** |
/// | `serverUpdatedAt` | dernière version connue côté serveur (base du LWW) |
/// | `isDeleted` | **tombstone** : la suppression doit se propager, pas disparaître |
/// | `revision` | compteur monotone qui départage deux horodatages égaux |
///
/// L'ordre de comparaison (voir `domain/sync/conflict_policy.dart`) est
/// `(serverUpdatedAt, revision)` : un horodatage serveur plus récent gagne, et
/// en cas d'égalité la révision la plus haute départage de façon déterministe
/// (jamais de bascule « ping-pong » entre deux appareils).
library;

/// Statut de synchronisation d'une entité ou d'un élément de file.
///
/// Le **code** (`pending_create`, …) est la valeur stable : elle est persistée
/// dans Hive, envoyée dans le payload et documentée côté serveur. Les libellés
/// français ne servent qu'à l'interface.
enum SyncStatus {
  /// L'entité n'a jamais été envoyée (créée sur cet appareil, pas encore poussée).
  localOnly(code: 'local_only', label: 'Local'),

  /// Version locale identique à la dernière version serveur connue.
  synced(code: 'synced', label: 'Synchronisé'),

  /// Créée hors-ligne, jamais poussée : la file contient une création.
  pendingCreate(code: 'pending_create', label: 'À créer'),

  /// Modifiée localement après avoir été synchronisée : la file contient un patch.
  pendingUpdate(code: 'pending_update', label: 'À modifier'),

  /// Supprimée localement : **tombstone** conservé jusqu'à confirmation serveur.
  pendingDelete(code: 'pending_delete', label: 'À supprimer'),

  /// Écriture concurrente détectée : l'utilisateur (ou la politique LWW) tranche.
  conflict(code: 'conflict', label: 'Conflit');

  const SyncStatus({required this.code, required this.label});

  /// Valeur stable persistée / transmise.
  final String code;

  /// Libellé affiché.
  final String label;

  /// Une écriture locale attend encore son envoi.
  bool get isPending =>
      this == pendingCreate || this == pendingUpdate || this == pendingDelete;

  /// L'entité doit apparaître dans l'outbox (elle a une mutation non confirmée).
  bool get needsPush => isPending || this == conflict;

  /// Tombstone : la ligne n'est plus affichée mais reste en base.
  bool get isDeleted => this == pendingDelete;

  /// L'entité doit-elle être visible dans l'interface ?
  bool get isVisible => !isDeleted;

  static SyncStatus? tryParse(String? code) {
    if (code == null) return null;
    final normalized = code.trim().toLowerCase();
    for (final status in SyncStatus.values) {
      if (status.code == normalized || status.name.toLowerCase() == normalized) {
        return status;
      }
    }
    return null;
  }

  /// Lecture tolérante d'un statut persisté par une version antérieure.
  ///
  /// Les téléphones du staff contiennent des enregistrements écrits avec
  /// l'ancien trio `PENDING` / `SYNCED` / `ERROR`. `PENDING` et `ERROR`
  /// deviennent `pending_create` : rejouer une création est sûr (upsert
  /// idempotent), alors que deviner une suppression ne le serait pas.
  static SyncStatus fromCode(String? code) {
    final direct = tryParse(code);
    if (direct != null) return direct;
    switch (code?.trim().toUpperCase()) {
      case 'SYNCED':
        return SyncStatus.synced;
      case 'PENDING':
      case 'ERROR':
        return SyncStatus.pendingCreate;
      default:
        return SyncStatus.localOnly;
    }
  }

  /// Statut équivalent dans l'ancienne API `SyncState` (compatibilité UI).
  SyncStateCode get legacyCode {
    switch (this) {
      case SyncStatus.synced:
        return SyncStateCode.synced;
      case SyncStatus.localOnly:
        return SyncStateCode.pending;
      case SyncStatus.pendingCreate:
      case SyncStatus.pendingUpdate:
      case SyncStatus.pendingDelete:
        return SyncStateCode.pending;
      case SyncStatus.conflict:
        return SyncStateCode.error;
    }
  }
}

/// Vue minimale de l'ancien enum `SyncState`, conservée pour l'affichage.
///
/// Elle est définie ici (et non en important `sync_enums.dart`) pour que la
/// couche de métadonnées ne dépende d'aucun autre fichier : aucun cycle
/// d'import, et le domaine reste du Dart pur.
enum SyncStateCode { pending, synced, error }

/// Métadonnées de synchronisation, immuables et copiables.
class SyncMeta {
  const SyncMeta({
    required this.status,
    required this.localUpdatedAt,
    this.serverUpdatedAt,
    this.isDeleted = false,
    this.revision = 0,
    this.conflictFields = const <String>[],
  });

  /// Entité créée sur cet appareil et jamais poussée.
  factory SyncMeta.localOnly(DateTime at) => SyncMeta(
        status: SyncStatus.localOnly,
        localUpdatedAt: at.toUtc(),
      );

  /// Entité créée localement, en attente d'envoi.
  factory SyncMeta.pendingCreate(DateTime at) => SyncMeta(
        status: SyncStatus.pendingCreate,
        localUpdatedAt: at.toUtc(),
      );

  /// Lecture d'un enregistrement écrit avec l'ancien schéma (sans métadonnées).
  ///
  /// `updatedAt` sert alors de `localUpdatedAt` : c'est la seule information
  /// dont on dispose, et elle est plus utile qu'une date arbitraire.
  factory SyncMeta.legacy({
    String? statusCode,
    DateTime? syncedAt,
    required DateTime updatedAt,
  }) {
    final status = SyncStatus.fromCode(statusCode);
    return SyncMeta(
      status: status,
      localUpdatedAt: updatedAt.toUtc(),
      serverUpdatedAt: status == SyncStatus.synced ? syncedAt?.toUtc() : null,
      isDeleted: status == SyncStatus.pendingDelete,
    );
  }

  final SyncStatus status;

  /// Dernière écriture locale (UTC).
  final DateTime localUpdatedAt;

  /// Dernière version serveur connue (UTC). `null` = jamais reçue du serveur.
  final DateTime? serverUpdatedAt;

  /// Tombstone : la ligne est supprimée logiquement, la suppression doit partir.
  final bool isDeleted;

  /// Compteur monotone local, incrémenté à chaque écriture et à chaque écho
  /// serveur. Départage deux horodatages identiques (résolution déterministe).
  final int revision;

  /// Champs en conflit (fusion au niveau champ) : vide hors conflit.
  final List<String> conflictFields;

  bool get isSynced => status == SyncStatus.synced;

  bool get hasPendingWork => status.needsPush;

  bool get hasConflict => status == SyncStatus.conflict;

  /// Nouvelle écriture locale : le statut est recalculé une seule fois par
  /// l'appelant (insertion -> `pendingCreate`, mise à jour -> `pendingUpdate`).
  SyncMeta markDirty({required SyncStatus status, required DateTime at}) =>
      copyWith(
        status: status,
        localUpdatedAt: at.toUtc(),
        revision: revision + 1,
        conflictFields: const <String>[],
      );

  /// Confirmation serveur : les métadonnées reflètent la version distante.
  SyncMeta markSynced({
    required DateTime serverUpdatedAt,
    int? revision,
  }) =>
      copyWith(
        status: SyncStatus.synced,
        serverUpdatedAt: serverUpdatedAt.toUtc(),
        isDeleted: false,
        revision: revision ?? this.revision,
        conflictFields: const <String>[],
      );

  SyncMeta markDeleted({required DateTime at, required DateTime? serverUpdatedAt}) =>
      copyWith(
        status: SyncStatus.pendingDelete,
        localUpdatedAt: at.toUtc(),
        serverUpdatedAt: serverUpdatedAt ?? this.serverUpdatedAt,
        isDeleted: true,
        revision: revision + 1,
      );

  SyncMeta withConflict(List<String> fields) => copyWith(
        status: SyncStatus.conflict,
        conflictFields: List<String>.unmodifiable(fields),
      );

  SyncMeta copyWith({
    SyncStatus? status,
    DateTime? localUpdatedAt,
    DateTime? serverUpdatedAt,
    bool clearServerUpdatedAt = false,
    bool? isDeleted,
    int? revision,
    List<String>? conflictFields,
  }) =>
      SyncMeta(
        status: status ?? this.status,
        localUpdatedAt: localUpdatedAt?.toUtc() ?? this.localUpdatedAt,
        serverUpdatedAt: clearServerUpdatedAt
            ? null
            : (serverUpdatedAt?.toUtc() ?? this.serverUpdatedAt),
        isDeleted: isDeleted ?? this.isDeleted,
        revision: revision ?? this.revision,
        conflictFields: conflictFields ?? this.conflictFields,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'sync_status': status.code,
        'local_updated_at': localUpdatedAt.toUtc().toIso8601String(),
        'server_updated_at': serverUpdatedAt?.toUtc().toIso8601String(),
        'is_deleted': isDeleted,
        'revision': revision,
        if (conflictFields.isNotEmpty) 'conflict_fields': conflictFields,
      };

  static SyncMeta fromJson(Map<String, dynamic> json) {
    final rawFields = json['conflict_fields'];
    return SyncMeta(
      status: SyncStatus.fromCode(json['sync_status']?.toString()),
      localUpdatedAt: _parseUtc(json['local_updated_at']) ?? _epoch,
      serverUpdatedAt: _parseUtc(json['server_updated_at']),
      isDeleted: json['is_deleted'] == true,
      revision: _intOf(json['revision']),
      conflictFields: rawFields is List
          ? List<String>.unmodifiable(rawFields.map((f) => '$f'))
          : const <String>[],
    );
  }

  static final DateTime _epoch = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  static DateTime? _parseUtc(Object? value) {
    final text = value?.toString();
    if (text == null || text.isEmpty) return null;
    return DateTime.tryParse(text)?.toUtc();
  }

  static int _intOf(Object? value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '') ?? 0;
  }

  @override
  String toString() =>
      'SyncMeta(${status.code}, local: ${localUpdatedAt.toIso8601String()}, '
      'server: ${serverUpdatedAt?.toIso8601String() ?? '—'}, rev: $revision)';
}

/// Types d'entités synchronisables et onglet cible correspondant.
///
/// Le [code] est **stable** : il figure dans le payload, dans la clé
/// d'idempotence et dans le protocole de pull (delta).
enum SyncEntityType {
  attendance(code: 'attendance', sheetName: 'Présences', label: 'Présence'),
  transaction(code: 'transaction', sheetName: 'Transactions', label: 'Transaction'),
  player(code: 'player', sheetName: 'Joueurs', label: 'Joueur');

  const SyncEntityType({
    required this.code,
    required this.sheetName,
    required this.label,
  });

  final String code;

  /// Nom de l'onglet Google Sheets cible (doit correspondre au schéma déclaré
  /// dans `apps-script/Code.gs`).
  final String sheetName;

  /// Libellé lisible (écran Synchro, journaux).
  final String label;

  /// Clé de tri stable pour l'affichage des lots.
  int get order => index;

  static SyncEntityType? tryParse(String? code) {
    if (code == null) return null;
    for (final type in SyncEntityType.values) {
      if (type.code == code || type.name == code) return type;
    }
    return null;
  }
}

/// Contrat minimal d'une entité synchronisable.
///
/// Permet à la couche de synchronisation de lire/écrire les métadonnées sans
/// connaître le type concret (pas de `switch` dans le moteur).
abstract interface class SyncAware {
  /// Identifiant stable (UUID v4 généré côté client).
  String get id;

  /// Métadonnées de synchronisation.
  SyncMeta get meta;

  /// Copie de l'entité avec de nouvelles métadonnées.
  SyncAware withMeta(SyncMeta meta);
}
