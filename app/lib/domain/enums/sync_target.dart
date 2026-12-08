/// Destination des données synchronisées.
///
/// Les deux cibles partagent le **même contrat HTTP** (`push` / `ping` + lots
/// d'items nommés) : le moteur de synchronisation, la file d'attente et l'UI
/// sont identiques. Seul l'endpoint change, ce qui permet de basculer d'une
/// cible à l'autre sans migration de données locales.
enum SyncTarget {
  /// Edge Function Supabase (`dtnh-sync`) → PostgreSQL.
  supabase(
    code: 'SUPABASE',
    label: 'Supabase',
    description: 'Base PostgreSQL du club (recommandé)',
    supportsPull: true,
  ),

  /// Webhook Google Apps Script → Google Sheets.
  appsScript(
    code: 'APPS_SCRIPT',
    label: 'Google Sheets',
    description: 'Webhook Apps Script existant (/exec)',
  );

  const SyncTarget({
    required this.code,
    required this.label,
    required this.description,
    this.supportsPull = false,
  });

  /// Valeur stable persistée dans Hive.
  final String code;

  final String label;
  final String description;

  /// La cible sait-elle servir un delta descendant (`action: pull`) ?
  ///
  /// Supabase oui ; le webhook Apps Script est montant uniquement (le Sheet
  /// reste la sortie). L'absence de pull n'empêche **jamais** l'envoi : le
  /// moteur ignore simplement la phase descendante et le signale à l'UI.
  final bool supportsPull;

  static SyncTarget fromCode(String? code) {
    switch (code?.toUpperCase()) {
      case 'APPS_SCRIPT':
      case 'APPSSCRIPT':
      case 'SHEETS':
        return SyncTarget.appsScript;
      default:
        return SyncTarget.supabase;
    }
  }
}
