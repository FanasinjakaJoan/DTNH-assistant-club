import '../../core/utils/date_x.dart';
import '../../domain/entities/attendance_entry.dart';
import '../../domain/entities/financial_transaction.dart';
import '../../domain/entities/sync_metadata.dart';
import '../../domain/entities/player.dart';
import '../../domain/enums/attendance_status.dart';
import '../../domain/enums/team_category.dart';
import '../../domain/enums/transaction_enums.dart';

/// Mapping **entité -> charge utile JSON nommée** envoyée au serveur.
///
/// Le même payload alimente les deux cibles :
/// - l'Edge Function Supabase `dtnh-sync` (qui mappe ces clés vers les colonnes
///   `dtnh_attendance`, `dtnh_transactions`, `dtnh_players`) ;
/// - le webhook Google Apps Script (section `SCHEMAS` de `apps-script/Code.gs`).
///
/// Les clés sont donc **stables** : les renommer casserait l'une des deux
/// cibles. On n'envoie jamais de tableau positionnel, pour que l'ordre des
/// colonnes puisse évoluer sans casser le client.
class SyncPayloads {
  const SyncPayloads._();

  static Map<String, dynamic> attendance(AttendanceEntry entry) => {
        'id': entry.id,
        'date': entry.sessionDate.ymd,
        'categorie': entry.category.code,
        'joueur': entry.playerName,
        'statut': entry.status.code,
        'auteur': entry.authorName,
        'heure': entry.recordedAt.hm,
        'joueurId': entry.playerId,
        'sessionId': entry.sessionId,
        'numero': entry.jerseyNumber,
        'note': entry.note,
        'updatedAt': entry.updatedAt.toIso8601String(),
        // Traçabilité (utilisée par Supabase, ignorée par le Sheet).
        'auteurId': entry.authorId,
      };

  static Map<String, dynamic> transaction(FinancialTransaction tx) => {
        'id': tx.id,
        'date': tx.date.ymd,
        'flux': tx.flow.code,
        'categorie': tx.category.code,
        'montant': tx.amount,
        'details': tx.details ?? tx.summary,
        'auteur': tx.authorName,
        'modePaiement': tx.paymentMethod.code,
        'joueur': tx.playerName,
        'staff': tx.staffName,
        'evenement': tx.eventName,
        'mois': tx.periodMonth,
        'updatedAt': tx.updatedAt.toIso8601String(),
        'auteurId': tx.authorId,
        'createdAt': tx.createdAt.toIso8601String(),
      };

  static Map<String, dynamic> player(Player player) => {
        'id': player.id,
        'nom': player.fullName,
        'categorie': player.category.code,
        // `yyyy-MM-dd` : format de date stable, aligné sur la colonne `date` des
        // présences (tri lexicographique = tri chronologique).
        'dateNaissance': player.birthDateYmd,
        'numero': player.jerseyNumber,
        'telephone': player.phone,
        'actif': player.isActive,
        'createdAt': player.createdAt.toIso8601String(),
        'updatedAt': player.updatedAt.toIso8601String(),
      };

  /// Sérialisation **inverse** d'un enregistrement reçu du serveur (pull).
  ///
  /// Accepte les deux formats : colonnes `snake_case` de Supabase et clés
  /// nommées françaises d'Apps Script. Une valeur illisible est ignorée plutôt
  /// que devinée : mieux vaut une entité incomplète qu'une donnée fausse.
  static AttendanceEntry? attendanceFromRemote(
    Map<String, dynamic> row,
    SyncMeta meta,
  ) {
    final id = _str(row, <String>['id']);
    final date = _date(row, <String>['date', 'session_date']);
    if (id == null || date == null) return null;
    final category = TeamCategory.tryParse(
          _str(row, <String>['categorie', 'category']),
        ) ??
        TeamCategory.u12;
    final recordedAt = _date(row, <String>['recorded_at', 'recordedAt']) ?? date;
    return AttendanceEntry(
      id: id,
      sessionId: _str(row, <String>['session_id', 'sessionId']) ??
          '${date.ymd}#${category.code}',
      sessionDate: date,
      recordedAt: recordedAt,
      category: category,
      playerId: _str(row, <String>['joueurId', 'player_id']) ?? 'unknown',
      playerName: _str(row, <String>['joueur', 'player_name']) ?? 'Inconnu',
      jerseyNumber: _int(row, <String>['numero', 'jersey_number']),
      status: AttendanceStatus.fromCode(
        _str(row, <String>['statut', 'status']),
      ),
      authorId: _str(row, <String>['auteurId', 'author_id']) ?? 'unknown',
      authorName: _str(row, <String>['auteur', 'author_name']) ?? 'Inconnu',
      note: _str(row, <String>['note']),
      updatedAt: _date(row, <String>['updated_at', 'updatedAt']) ??
          meta.localUpdatedAt,
      meta: meta,
    );
  }

  /// Sérialisation inverse d'une transaction distante (pull).
  static FinancialTransaction? transactionFromRemote(
    Map<String, dynamic> row,
    SyncMeta meta,
  ) {
    final id = _str(row, <String>['id']);
    final date = _date(row, <String>['date']);
    if (id == null || date == null) return null;
    return FinancialTransaction(
      id: id,
      date: date,
      flow: TransactionFlow.fromCode(_str(row, <String>['flux', 'flow'])),
      category: TransactionCategory.fromCode(
        _str(row, <String>['categorie', 'category']),
      ),
      amount: _int(row, <String>['montant', 'amount']) ?? 0,
      paymentMethod: PaymentMethod.fromCode(
        _str(row, <String>['modePaiement', 'payment_method']),
      ),
      details: _str(row, <String>['details']),
      playerName: _str(row, <String>['joueur', 'player_name']),
      staffName: _str(row, <String>['staff', 'staff_name']),
      eventName: _str(row, <String>['evenement', 'event_name']),
      periodMonth: _str(row, <String>['mois', 'period_month']),
      authorId: _str(row, <String>['auteurId', 'author_id']) ?? 'unknown',
      authorName: _str(row, <String>['auteur', 'author_name']) ?? 'Inconnu',
      createdAt: _date(row, <String>['created_at', 'createdAt']) ?? date,
      updatedAt: _date(row, <String>['updated_at', 'updatedAt']) ??
          meta.localUpdatedAt,
      meta: meta,
    );
  }

  /// Sérialisation inverse d'un joueur distant (pull).
  static Player? playerFromRemote(Map<String, dynamic> row, SyncMeta meta) {
    final id = _str(row, <String>['id']);
    final name = _str(row, <String>['nom', 'full_name']);
    if (id == null || name == null) return null;
    final category =
        TeamCategory.tryParse(_str(row, <String>['categorie', 'category'])) ??
            TeamCategory.u12;
    final birth = _str(row, <String>['dateNaissance', 'birth_date']);
    final activeRaw = row['actif'] ?? row['is_active'];
    return Player(
      id: id,
      fullName: name,
      category: category,
      birthDate: birth == null ? null : DateTime.tryParse(birth),
      jerseyNumber: _int(row, <String>['numero', 'jersey_number']),
      phone: _str(row, <String>['telephone', 'phone']),
      isActive: activeRaw is bool ? activeRaw : activeRaw?.toString() != 'false',
      createdAt: _date(row, <String>['created_at', 'createdAt']) ??
          meta.localUpdatedAt,
      updatedAt: _date(row, <String>['updated_at', 'updatedAt']) ??
          meta.localUpdatedAt,
      meta: meta,
    );
  }

  static String? _str(Map<String, dynamic> row, List<String> keys) {
    for (final key in keys) {
      final value = row[key];
      if (value == null) continue;
      final text = value.toString().trim();
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  static int? _int(Map<String, dynamic> row, List<String> keys) {
    for (final key in keys) {
      final value = row[key];
      if (value == null) continue;
      if (value is num) return value.toInt();
      final parsed = int.tryParse(value.toString().trim());
      if (parsed != null) return parsed;
      final asDouble = double.tryParse(value.toString().trim());
      if (asDouble != null) return asDouble.toInt();
    }
    return null;
  }

  static DateTime? _date(Map<String, dynamic> row, List<String> keys) {
    for (final key in keys) {
      final value = row[key];
      if (value == null) continue;
      final text = value.toString().trim();
      if (text.isEmpty) continue;
      final parsed = DateTime.tryParse(text);
      if (parsed != null) return parsed;
    }
    return null;
  }

  /// Payload minimal pour une suppression logique (opération `delete`).
  static Map<String, dynamic> tombstone(String id) => {
        'id': id,
        'deleted': true,
      };
}
