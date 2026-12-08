import 'package:dtnh_assistant_club/core/widgets/sync_status_widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Tests des libellés du **badge d'état global** (exigence UX du cahier des
/// charges : En ligne/Synchronisé, Hors-ligne, Synchro en cours (X), Erreur).
///
/// Les libellés sont testés ici plutôt que par un `pumpWidget` : c'est le
/// texte affiché à l'utilisateur qui porte la garantie, et un test pur reste
/// lisible quand on ajoute un état.
void main() {
  String label({
    bool isOnline = true,
    bool isSyncing = false,
    int pending = 0,
    int errors = 0,
    int conflicts = 0,
  }) =>
      SyncStatusBadge.labelFor(
        isOnline: isOnline,
        isSyncing: isSyncing,
        pendingCount: pending,
        errorCount: errors,
        conflictCount: conflicts,
      );

  group('Libellés', () {
    test('tout est synchronisé et le serveur répond : « À jour »', () {
      expect(label(), 'À jour');
    });

    test('hors-ligne sans rien en attente : rassure sur la sauvegarde', () {
      expect(label(isOnline: false), 'Hors-ligne · sauvegardé');
    });

    test('hors-ligne avec des saisies en attente : compte visible', () {
      expect(label(isOnline: false, pending: 3), 'Hors-ligne · 3 en attente');
    });

    test('synchronisation en cours : compte entre parenthèses', () {
      expect(label(isSyncing: true, pending: 4), 'Synchronisation… (4)');
    });

    test('synchronisation en cours sans reste : pas de « (0) »', () {
      expect(label(isSyncing: true), 'Synchronisation…');
    });

    test('une erreur : singulier', () {
      expect(label(errors: 1), '1 erreur');
    });

    test('plusieurs erreurs : pluriel', () {
      expect(label(errors: 3), '3 erreurs');
    });

    test('en attente en ligne : compte + couleur d\'alerte', () {
      expect(label(pending: 2), '2 en attente');
    });

    test('un conflit : singulier', () {
      expect(label(conflicts: 1), '1 conflit');
    });

    test('plusieurs conflits : pluriel', () {
      expect(label(conflicts: 2), '2 conflits');
    });
  });

  group('Priorité des états', () {
    test('un conflit prime sur la synchronisation en cours', () {
      // Un conflit demande une décision humaine : il ne doit jamais être
      // masqué par une animation de synchro.
      expect(label(isSyncing: true, conflicts: 1), '1 conflit');
    });

    test('la synchronisation prime sur « hors-ligne »', () {
      // Le passage vient de démarrer sur la foi d\'un ping réussi : l\'état
      // réseau n\'a pas encore été réévalué, la synchro est plus informative.
      expect(label(isOnline: false, isSyncing: true, pending: 2),
          'Synchronisation… (2)');
    });

    test('hors-ligne prime sur l\'erreur (la cause est le réseau)', () {
      expect(label(isOnline: false, errors: 2), 'Hors-ligne · sauvegardé');
    });

    test('erreurs avant « en attente »', () {
      expect(label(pending: 5, errors: 1), '1 erreur');
    });

    test('tout en même temps : le conflit reste le message', () {
      expect(
        label(isOnline: false, isSyncing: true, pending: 9, errors: 4, conflicts: 2),
        '2 conflits',
      );
    });
  });
}
