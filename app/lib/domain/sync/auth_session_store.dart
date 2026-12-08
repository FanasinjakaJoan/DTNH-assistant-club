import 'dart:convert';

/// Session d'authentification **conservée localement** pour rester utilisable
/// hors-ligne.
///
/// Le JWT d'accès est un jeton court (1 h) : il ne prouve rien hors-ligne, mais
/// il permet à l'interface d'afficher « **Connecté (hors-ligne)** », de garder
/// les rôles connus (RBAC) et d'éviter de déconnecter le staff à chaque
/// redémarrage en zone blanche. Le rafraîchissement est tenté **dès le retour
/// du réseau, avant la synchro** ; l'échec n'est jamais bloquant.
class AuthSessionSnapshot {
  const AuthSessionSnapshot({
    required this.userId,
    required this.cachedAt,
    this.email,
    this.displayName,
    this.roles = const <String>[],
    this.permissions = const <String>[],
    this.accessToken,
    this.accessTokenExpiresAt,
    this.refreshToken,
    this.avatarUrl,
    this.provider,
  });

  final String userId;
  final String? email;
  final String? displayName;
  final String? avatarUrl;
  final String? provider;

  /// Rôles RBAC (`admin`, `coach`, `tresorier`…), connus du dernier accès réseau.
  final List<String> roles;

  /// Permissions granulaires éventuelles (`attendance.write`, `finance.read`…).
  final List<String> permissions;

  /// JWT d'accès (chiffré par le Keychain/Keystore via `flutter_secure_storage`
  /// en production ; Hive local — déjà hors du répertoire partagé — ici).
  final String? accessToken;

  final DateTime? accessTokenExpiresAt;
  final String? refreshToken;

  /// Date de la dernière actualisation réussie auprès du serveur.
  final DateTime cachedAt;

  bool get isExpired =>
      accessTokenExpiresAt == null ||
      !accessTokenExpiresAt!.isAfter(DateTime.now().toUtc());

  /// L'utilisateur possède-t-il [role] ?
  bool hasRole(String role) =>
      roles.map((value) => value.toLowerCase()).contains(role.toLowerCase());

  /// L'utilisateur possède-t-il [permission] ?
  bool can(String permission) =>
      permissions.isEmpty ||
      permissions
          .map((value) => value.toLowerCase())
          .contains(permission.toLowerCase());

  AuthSessionSnapshot copyWith({
    String? accessToken,
    DateTime? accessTokenExpiresAt,
    String? refreshToken,
    List<String>? roles,
    List<String>? permissions,
    DateTime? cachedAt,
  }) =>
      AuthSessionSnapshot(
        userId: userId,
        email: email,
        displayName: displayName,
        avatarUrl: avatarUrl,
        provider: provider,
        roles: roles ?? this.roles,
        permissions: permissions ?? this.permissions,
        accessToken: accessToken ?? this.accessToken,
        accessTokenExpiresAt:
            accessTokenExpiresAt ?? this.accessTokenExpiresAt,
        refreshToken: refreshToken ?? this.refreshToken,
        cachedAt: cachedAt ?? this.cachedAt,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
        'user_id': userId,
        'email': email,
        'display_name': displayName,
        'avatar_url': avatarUrl,
        'provider': provider,
        'roles': roles,
        'permissions': permissions,
        'access_token': accessToken,
        'access_token_expires_at':
            accessTokenExpiresAt?.toUtc().toIso8601String(),
        'refresh_token': refreshToken,
        'cached_at': cachedAt.toUtc().toIso8601String(),
      };

  static AuthSessionSnapshot? fromJson(Map<String, dynamic> json) {
    final userId = json['user_id']?.toString();
    if (userId == null || userId.isEmpty) return null;
    return AuthSessionSnapshot(
      userId: userId,
      email: json['email']?.toString(),
      displayName: json['display_name']?.toString(),
      avatarUrl: json['avatar_url']?.toString(),
      provider: json['provider']?.toString(),
      roles: _stringList(json['roles']),
      permissions: _stringList(json['permissions']),
      accessToken: json['access_token']?.toString(),
      accessTokenExpiresAt:
          DateTime.tryParse(json['access_token_expires_at']?.toString() ?? '')
              ?.toUtc(),
      refreshToken: json['refresh_token']?.toString(),
      cachedAt: DateTime.tryParse(json['cached_at']?.toString() ?? '')?.toUtc() ??
          DateTime.now().toUtc(),
    );
  }

  static AuthSessionSnapshot? decode(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map
          ? fromJson(Map<String, dynamic>.from(decoded))
          : null;
    } on FormatException {
      return null;
    }
  }

  static List<String> _stringList(Object? raw) {
    if (raw is! List) return const <String>[];
    return List<String>.unmodifiable(
      raw.map((value) => value.toString()).where((value) => value.isNotEmpty),
    );
  }
}

/// Contrat de persistance de la session (Hive en production, mémoire en test).
abstract interface class AuthSessionStore {
  AuthSessionSnapshot? read();

  Future<void> write(AuthSessionSnapshot snapshot);

  Future<void> clear();
}
