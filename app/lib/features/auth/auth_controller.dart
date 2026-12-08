import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/app_exception.dart';
import '../../data/auth/auth_service.dart';
import '../../di/providers.dart';
import '../../domain/entities/app_settings.dart';
import '../../domain/sync/auth_session_store.dart';
import '../settings/settings_controller.dart';

/// État d'authentification exposé à l'interface.
class AuthState {
  const AuthState({
    this.user,
    this.isLoading = false,
    this.error,
    this.isConfigured = true,
  });

  /// Utilisateur connecté (`null` = session locale uniquement).
  final AuthUser? user;

  /// Une tentative de connexion / déconnexion est en cours.
  final bool isLoading;

  /// Dernier message d'erreur, effacé à la tentative suivante.
  final String? error;

  /// `false` si le build ne contient pas de configuration Supabase/Google.
  final bool isConfigured;

  bool get isSignedIn => user != null;

  bool get hasError => error != null;

  AuthState copyWith({
    AuthUser? user,
    bool? isLoading,
    String? error,
    bool clearError = false,
    bool clearUser = false,
    bool? isConfigured,
  }) {
    return AuthState(
      user: clearUser ? null : (user ?? this.user),
      isLoading: isLoading ?? this.isLoading,
      error: clearError ? null : (error ?? this.error),
      isConfigured: isConfigured ?? this.isConfigured,
    );
  }
}

final authServiceProvider = Provider<AuthService>((ref) => AuthService.instance);

final authControllerProvider =
    NotifierProvider<AuthController, AuthState>(AuthController.new);

/// Aucune session persistée quand le stockage n'est pas encore branché
/// (`bootstrap` surcharge ce provider avec la box Hive de l'application).
final sessionStoreProvider = Provider<AuthSessionStore?>((ref) => null);

/// Session d'authentification **persistée** (offline-first).
///
/// Le JWT d'accès vit une heure : au-delà, l'application ne peut plus prouver
/// l'identité au serveur. Le staff travaille souvent plusieurs jours sans
/// réseau (salle, gymnase, déplacement) : on conserve donc l'identité, les
/// **rôles** et les permissions localement, et on affiche « connecté
/// (hors-ligne) » plutôt que de déconnecter brutalement.
///
/// Le rafraîchissement du jeton est tenté **dès que le serveur redevient
/// joignable**, avant la synchro (voir `SyncScheduler`).
///
/// Session persistée, relue au démarrage. `null` tant qu'aucune session n'a
/// été enregistrée sur cet appareil.
final authSessionProvider = Provider<AuthSessionSnapshot?>((ref) {
  final store = ref.watch(sessionStoreProvider);
  final user = ref.watch(authControllerProvider).user;
  final cached = store?.read();
  if (user == null) return cached;
  if (cached != null && cached.userId == user.id) return cached;
  return AuthSessionSnapshot(
    userId: user.id,
    email: user.email,
    displayName: user.displayName,
    avatarUrl: user.avatarUrl,
    provider: user.provider,
    roles: const <String>[],
    cachedAt: DateTime.now().toUtc(),
  );
});

/// Orchestre la session Google et **alimente le mode local** de l'application.
///
/// Le reste de l'application ne dépend pas de Supabase : à la connexion, le
/// nom de l'utilisateur devient simplement l'auteur du pointage (traçabilité
/// déjà présente dans les colonnes `Auteur`). Si le serveur ne répond pas ou
/// si l'utilisateur préfère le mode local, tout continue de fonctionner
/// hors-ligne.
class AuthController extends Notifier<AuthState> {
  StreamSubscription<AuthUser?>? _subscription;

  AuthService get _service => ref.read(authServiceProvider);

  @override
  AuthState build() {
    ref.onDispose(() {
      unawaited(_subscription?.cancel());
      _subscription = null;
    });

    if (!_service.isReady) {
      return const AuthState(isConfigured: false);
    }

    final current = _service.currentUser;
    // Une session restaurée (rechargement de page web, réouverture de l'APK)
    // doit immédiatement réalimenter l'auteur du pointage.
    if (current != null) {
      Future<void>.microtask(() => _applyAuthor(current));
    }

    _subscription = _service.authStateChanges.listen(
      (user) {
        state = state.copyWith(
          user: user,
          clearUser: user == null,
          isLoading: false,
          clearError: true,
        );
        if (user != null) {
          unawaited(_applyAuthor(user));
          unawaited(_persistSession(user));
        } else {
          unawaited(_clearPersistedSession());
        }
      },
      onError: (Object error) {
        debugPrint('Auth stream indisponible : $error');
      },
    );

    return AuthState(
      user: current,
      isConfigured: AppSettings.supportsGoogleAuth,
    );
  }

  /// Déclenche le consentement Google.
  Future<void> signInWithGoogle() async {
    if (!state.isConfigured) {
      state = state.copyWith(
        error: 'La connexion Google n\'est pas configurée dans cette version '
            'de l\'application.',
      );
      return;
    }
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      await _service.signInWithGoogle();
      // Sur le web, la page est redirigée : l'état final arrive au rechargement
      // via le flux `onAuthStateChange`.
      state = state.copyWith(isLoading: false);
    } on AppException catch (error) {
      // `AuthFailureException` (échec du flux) comme
      // `AuthConfigurationException` (fournisseur Google désactivé côté
      // serveur) portent déjà un message affichable en français.
      state = state.copyWith(isLoading: false, error: error.message);
    } catch (error) {
      state = state.copyWith(
        isLoading: false,
        error: 'Connexion Google impossible : $error',
      );
    }
  }

  /// Déconnexion : l'application repasse en mode local (aucune donnée perdue).
  ///
  /// La configuration du club reçue du serveur est oubliée : elle a été
  /// distribuée à un compte autorisé, elle ne doit pas rester lisible sur
  /// l'appareil après déconnexion. Les réglages saisis à la main sont conservés.
  Future<void> signOut() async {
    state = state.copyWith(isLoading: true, clearError: true);
    try {
      await _service.signOut();
      await ref.read(settingsProvider.notifier).forgetClubConfig();
      state = state.copyWith(isLoading: false, clearUser: true);
    } on AuthFailureException catch (error) {
      state = state.copyWith(isLoading: false, error: error.message);
    } catch (error) {
      state = state.copyWith(
        isLoading: false,
        error: 'Déconnexion impossible : $error',
      );
    }
  }

  void clearError() {
    if (state.hasError) state = state.copyWith(clearError: true);
  }

  /// Enregistre la session pour un redémarrage **hors-ligne**.
  ///
  /// Les rôles restent ceux du dernier accès authentifié : sans réseau, on ne
  /// peut pas les revérifier, et les inventer serait pire que de réutiliser un
  /// cache signé par le serveur à la dernière connexion.
  Future<void> _persistSession(AuthUser user) async {
    final store = ref.read(sessionStoreProvider);
    if (store == null) return;
    final previous = store.read();
    final now = DateTime.now().toUtc();
    final token = await _service.sessionAccessToken();
    final expiry = _service.sessionExpiresAt();
    await store.write(
      AuthSessionSnapshot(
        userId: user.id,
        email: user.email,
        displayName: user.displayName,
        avatarUrl: user.avatarUrl,
        provider: user.provider,
        roles: previous?.userId == user.id ? previous!.roles : const <String>[],
        permissions: previous?.userId == user.id
            ? previous!.permissions
            : const <String>[],
        accessToken: token ?? previous?.accessToken,
        accessTokenExpiresAt: expiry ?? previous?.accessTokenExpiresAt,
        refreshToken: previous?.refreshToken,
        cachedAt: now,
      ),
    );
  }

  Future<void> _clearPersistedSession() async {
    final store = ref.read(sessionStoreProvider);
    await store?.clear();
  }

  /// Reporte le nom Google comme auteur du pointage (sans écraser un nom déjà
  /// saisi manuellement pour un autre utilisateur du même téléphone).
  Future<void> _applyAuthor(AuthUser user) async {
    final settings = ref.read(settingsProvider);
    if (settings.authorId == user.id) return;
    await ref.read(settingsProvider.notifier).setAuthenticatedAuthor(user);
  }
}
