import 'dart:convert';
import 'dart:typed_data';
import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';
import 'finance_repository.dart';

enum SignatureState { none, valid, outdated }

class SignatureInfo {
  final SignatureState state;
  final Uint8List? image;
  final DateTime? signedAt;
  const SignatureInfo(this.state, [this.image, this.signedAt]);
}

/// امضا و تأیید مشتری برای فاکتور نهایی. امضا به معنای پرداخت نیست.
class InvoiceSignatureRepository {
  static const String consentText =
      'اینجانب تأیید می‌نمایم که فاکتور را مطالعه کرده‌ام و اقلام، شرح خدمات، '
      'تعداد و نرخ‌های درج‌شده در آن را بررسی نموده و مورد تأیید قرار می‌دهم.';

  final _db = DatabaseHelper.instance;

  /// اثر انگشت محتوای مؤثر: نوع فاکتور، اقلام (شرح، کد، تعداد، نرخ)،
  /// هزینه‌های جانبی و جمع کل. شماره، نوع پرداخت، دریافتی، توضیحات و
  /// اطلاعات مشتری در آن نیست. ترتیب ردیف‌ها هم اثری ندارد.
  static Future<String> _fingerprint(
      DatabaseExecutor db, Map<String, Object?> inv) async {
    String n(Object? v) => ((v as num?)?.toDouble() ?? 0).toStringAsFixed(2);
    final id = inv['id'];
    final items = await db
        .query('invoice_items', where: 'invoice_id = ?', whereArgs: [id]);
    final sides = await db
        .query('side_costs', where: 'invoice_id = ?', whereArgs: [id]);
    final itemKeys = [
      for (final i in items)
        jsonEncode([
          i['description'],
          i['item_code'] ?? '',
          n(i['quantity']),
          n(i['unit_price']),
        ])
    ]..sort();
    final sideKeys = [
      for (final s in sides) jsonEncode([s['title'], n(s['amount'])])
    ]..sort();
    return jsonEncode(
        [inv['type'], itemKeys, sideKeys, n(inv['final_amount'])]);
  }

  Future<void> save(int invoiceId, Uint8List png) async {
    final db = await _db.database;
    await db.transaction((txn) async {
      final rows = await txn.query('invoices',
          where: 'id = ?', whereArgs: [invoiceId], limit: 1);
      if (rows.isEmpty) throw StateError('فاکتور یافت نشد');
      final inv = rows.first;
      if ((inv['is_draft'] as int? ?? 0) == 1 ||
          (inv['is_deleted'] as int? ?? 0) == 1) {
        throw StateError('امضا فقط برای فاکتور اصلی و باطل‌نشده ثبت می‌شود');
      }
      final paid = await txn.rawQuery(
          "SELECT SUM(amount) t FROM invoice_payments WHERE invoice_id = ? AND status = 'paid'",
          [invoiceId]);
      final now = DateTime.now().toIso8601String();
      await txn.insert('invoice_signatures', {
        'invoice_id': invoiceId,
        'image': base64Encode(png),
        'signed_at': now,
        'consent_text': consentText,
        'total_amount': inv['final_amount'],
        'received_amount': paid.first['t'],
        'content_hash': await _fingerprint(txn, inv),
        'backup_uid':
            FinanceRepository.generateUid().replaceFirst('fin-', 'sig-'),
        'created_at': now,
      });
    });
  }

  /// آخرین امضای فاکتور و اینکه هنوز با محتوای فعلی می‌خواند یا نه.
  Future<SignatureInfo> info(int invoiceId) async {
    final db = await _db.database;
    final sig = await db.query('invoice_signatures',
        where: 'invoice_id = ?',
        whereArgs: [invoiceId],
        orderBy: 'id DESC',
        limit: 1);
    if (sig.isEmpty) return const SignatureInfo(SignatureState.none);
    final inv = await db.query('invoices',
        where: 'id = ?', whereArgs: [invoiceId], limit: 1);
    if (inv.isEmpty) return const SignatureInfo(SignatureState.none);
    final same =
        sig.first['content_hash'] == await _fingerprint(db, inv.first);
    return SignatureInfo(
      same ? SignatureState.valid : SignatureState.outdated,
      base64Decode(sig.first['image'] as String),
      DateTime.tryParse((sig.first['signed_at'] as String?) ?? ''),
    );
  }
}
