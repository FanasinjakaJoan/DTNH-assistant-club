import 'package:flutter/material.dart';

import '../../domain/entities/sync_metadata.dart';
import '../theme/app_colors.dart';
import 'common_widgets.dart';

/// Badge d'état global de synchronisation.
///
/// Il répond à une seule question, en un coup d'œil : « mes données sont-elles
/// en sécurité ? ». Quatre états, alignés sur la spécification :
///
/// | État | Affichage |
/// |---|---|
/// | en ligne, tout envoyé | « En ligne · à jour » (vert) |
/// | hors-ligne | « Hors-ligne · sauvegardé » (ambre) |
/// | synchronisation en cours | « Synchronisation… (N) » (bleu) |
/// | erreur / conflit | « N à vérifier » (rouge) |
///
/// Volontairement **discret** : une pastille, pas une bannière. Le staff est au
/// bord du terrain, il ne doit pas être interrompu par du bruit réseau.
class SyncStatusBadge extends StatelessWidget {
  const SyncStatusBadge({
    super.key,
    required this.isOnline,
    required this.isSyncing,
    required this.pendingCount,
    required this.errorCount,
    this.conflictCount = 0,
    this.onTap,
    this.compact = true,
  });

  final bool isOnline;
  final bool isSyncing;
  final int pendingCount;
  final int errorCount;
  final int conflictCount;
  final VoidCallback? onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final status = _SyncBadgeState.resolve(
      isOnline: isOnline,
      isSyncing: isSyncing,
      pendingCount: pendingCount,
      errorCount: errorCount,
      conflictCount: conflictCount,
    );

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 10 : 12,
            vertical: compact ? 7 : 9,
          ),
          decoration: BoxDecoration(
            color: status.color.withOpacity(0.10),
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: status.color.withOpacity(0.25)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (isSyncing)
                SizedBox(
                  width: 13,
                  height: 13,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: status.color,
                  ),
                )
              else
                Icon(status.icon, size: 15, color: status.color),
              const SizedBox(width: 6),
              Text(
                status.label,
                style: TextStyle(
                  fontSize: compact ? 11.5 : 12.5,
                  fontWeight: FontWeight.w700,
                  color: status.color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Parties du libellé (testables sans widget : la logique est ici).
  static String labelFor({
    required bool isOnline,
    required bool isSyncing,
    required int pendingCount,
    required int errorCount,
    required int conflictCount,
  }) =>
      _SyncBadgeState.resolve(
        isOnline: isOnline,
        isSyncing: isSyncing,
        pendingCount: pendingCount,
        errorCount: errorCount,
        conflictCount: conflictCount,
      ).label;
}

class _SyncBadgeState {
  const _SyncBadgeState({
    required this.label,
    required this.color,
    required this.icon,
  });

  final String label;
  final Color color;
  final IconData icon;

  static _SyncBadgeState resolve({
    required bool isOnline,
    required bool isSyncing,
    required int pendingCount,
    required int errorCount,
    required int conflictCount,
  }) {
    if (conflictCount > 0) {
      return _SyncBadgeState(
        label: '$conflictCount conflit${conflictCount > 1 ? 's' : ''}',
        color: AppColors.red,
        icon: Icons.merge_type_rounded,
      );
    }
    if (isSyncing) {
      return _SyncBadgeState(
        label: pendingCount > 0
            ? 'Synchronisation… ($pendingCount)'
            : 'Synchronisation…',
        color: AppColors.blue,
        icon: Icons.sync_rounded,
      );
    }
    if (!isOnline) {
      return _SyncBadgeState(
        label: pendingCount > 0
            ? 'Hors-ligne · $pendingCount en attente'
            : 'Hors-ligne · sauvegardé',
        color: AppColors.amber,
        icon: Icons.cloud_off_rounded,
      );
    }
    if (errorCount > 0) {
      return _SyncBadgeState(
        label: errorCount > 1 ? '$errorCount erreurs' : '1 erreur',
        color: AppColors.red,
        icon: Icons.error_outline_rounded,
      );
    }
    if (pendingCount > 0) {
      return _SyncBadgeState(
        label: '$pendingCount en attente',
        color: AppColors.orangeDark,
        icon: Icons.cloud_upload_outlined,
      );
    }
    return const _SyncBadgeState(
      label: 'À jour',
      color: AppColors.green,
      icon: Icons.cloud_done_rounded,
    );
  }
}

/// Indicateur **discret** posé à côté d'un élément pas encore confirmé.
///
/// Rien n'est affiché quand l'élément est synchronisé : l'absence d'icône est
/// le signal « tout va bien ». Un point coloré + une infobulle suffisent, sans
/// alourdir une liste dense de 15 joueurs.
class SyncItemIndicator extends StatelessWidget {
  const SyncItemIndicator({
    super.key,
    required this.meta,
    this.showWhenSynced = false,
    this.size = 14,
  });

  final SyncMeta meta;
  final bool showWhenSynced;
  final double size;

  static const Map<SyncStatus, IconData> _icons = <SyncStatus, IconData>{
    SyncStatus.pendingCreate: Icons.cloud_upload_outlined,
    SyncStatus.pendingUpdate: Icons.cloud_sync_outlined,
    SyncStatus.pendingDelete: Icons.delete_outline_rounded,
    SyncStatus.conflict: Icons.merge_type_rounded,
    SyncStatus.localOnly: Icons.phone_iphone_rounded,
    SyncStatus.synced: Icons.cloud_done_rounded,
  };

  static const Map<SyncStatus, String> _tooltips = <SyncStatus, String>{
    SyncStatus.pendingCreate: 'Créé ici, en attente d\'envoi',
    SyncStatus.pendingUpdate: 'Modifié ici, en attente d\'envoi',
    SyncStatus.pendingDelete: 'Suppression en attente d\'envoi',
    SyncStatus.conflict: 'Conflit : une autre version existe sur le serveur',
    SyncStatus.localOnly: 'Enregistré uniquement sur ce téléphone',
    SyncStatus.synced: 'Synchronisé avec le serveur',
  };

  static Color colorFor(SyncStatus status) {
    switch (status) {
      case SyncStatus.synced:
        return AppColors.green;
      case SyncStatus.conflict:
        return AppColors.red;
      case SyncStatus.pendingDelete:
        return AppColors.red;
      case SyncStatus.localOnly:
        return AppColors.textMuted;
      case SyncStatus.pendingCreate:
      case SyncStatus.pendingUpdate:
        return AppColors.amber;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (meta.isSynced && !showWhenSynced) return const SizedBox.shrink();
    final color = colorFor(meta.status);
    return Tooltip(
      message: _tooltips[meta.status] ?? meta.status.label,
      child: Icon(
        _icons[meta.status] ?? Icons.cloud_outlined,
        size: size,
        color: color,
      ),
    );
  }
}

/// Bandeau d'état affiché en haut des listes : hors-ligne, conflit, erreurs.
///
/// Réutilise [InfoBanner] pour garder un seul langage visuel.
class SyncHealthBanner extends StatelessWidget {
  const SyncHealthBanner({
    super.key,
    required this.isOnline,
    required this.linkUnreachable,
    required this.pendingCount,
    required this.conflictCount,
    this.onSync,
  });

  final bool isOnline;
  final bool linkUnreachable;
  final int pendingCount;
  final int conflictCount;
  final VoidCallback? onSync;

  @override
  Widget build(BuildContext context) {
    if (conflictCount > 0) {
      return InfoBanner(
        message:
            '$conflictCount écriture(s) concurrente(s) détectée(s). Ouvrez '
            'l\'écran Synchro pour choisir la version à conserver.',
        icon: Icons.merge_type_rounded,
        color: AppColors.red,
        background: AppColors.redSoft,
        actionLabel: 'Voir',
        onAction: onSync,
      );
    }
    if (!isOnline) {
      return InfoBanner(
        message: linkUnreachable
            ? 'Réseau présent mais serveur injoignable : vos saisies restent '
                'sur le téléphone et partiront automatiquement.'
            : 'Hors-ligne : vos saisies restent sur le téléphone et seront '
                'envoyées au retour du réseau.',
        icon: Icons.cloud_off_rounded,
        actionLabel: onSync == null ? null : '$pendingCount',
      );
    }
    return const SizedBox.shrink();
  }
}
