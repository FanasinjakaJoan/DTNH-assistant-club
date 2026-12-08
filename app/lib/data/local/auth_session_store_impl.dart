import 'dart:convert';

import 'package:hive/hive.dart';

import '../../domain/sync/auth_session_store.dart';

/// Persistance de la session dans la box `settings_v1` (une seule clé).
///
/// Le staff travaille souvent dans une salle sans réseau : redémarrer
/// l'application ne doit pas le déconnecter. La session est donc écrite à
/// **chaque** changement (connexion, rafraîchissement, déconnexion) et relue
/// au démarrage, avant toute tentative réseau.
///
/// ⚠️ Comme les secrets de synchronisation, le jeton est stocké dans Hive
/// (non chiffré). Le contrat [AuthSessionStore] est déjà abstrait : passer à
/// `flutter_secure_storage` ne touche aucun autre fichier.
class HiveAuthSessionStore implements AuthSessionStore {
  HiveAuthSessionStore(this._box);

  final Box<dynamic> _box;

  static const String _key = 'auth_session';

  @override
  AuthSessionSnapshot? read() {
    final raw = _box.get(_key);
    if (raw is Map) {
      return AuthSessionSnapshot.fromJson(Map<String, dynamic>.from(raw));
    }
    return AuthSessionSnapshot.decode(raw?.toString());
  }

  @override
  Future<void> write(AuthSessionSnapshot snapshot) async {
    await _box.put(_key, jsonEncode(snapshot.toJson()));
  }

  @override
  Future<void> clear() async {
    await _box.delete(_key);
  }
}
