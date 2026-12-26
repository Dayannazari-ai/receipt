import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';
import '../models/invoice.dart';
import 'finance_invoice_posting.dart';
import 'finance_repository.dart';
import 'invoice_payment_repository.dart';

/// مبلغ دریافتی از مشتری. در همان جدول invoice_payments ذخیره می‌شود.
/// فاکتورهای قدیمیِ بدون ردیف، بدون تغییر می‌مانند.
class InvoiceReceived {
  InvoiceReceived._();

  /// معادل روش پرداخت برای نوع‌های آنی؛ چک و ترکیبی = null.
  static String? _methodFor(Object? paymentType) {
    switch (paymentType) {
      case 'cash':
        return PaymentMethods.cash;
      case 'onlinePayment':
        return PaymentMethods.card;
      case 'cardToCard':
        return PaymentMethods.cardToCard;
      case 'bankTransfer':
        return PaymentMethods.bankTransfer;
      default:
        return null;
    }
  }

  /// داخل تراکنش صدور فاکتور صدا زده می‌شود و اثر مالی را هم ثبت می‌کند.
  static Future<void> apply(Transaction txn,
      {required int invoiceId, double? received}) async {
    final rows = await txn.query('invoices',
        where: 'id = ?', whereArgs: [invoiceId], limit: 1);
    if (rows.isEmpty) return;
    final inv = rows.first;
    final method = _methodFor(inv['payment_type']);

    if (received == null ||
        method == null ||
        inv['type'] == 'productPurchase') {
      await FinanceInvoicePosting.onInvoiceIssued(txn, invoiceId: invoiceId);
      return;
    }

    final total = (inv['final_amount'] as num?)?.toDouble() ?? 0.0;
    if (received.isNaN || received < 0 || received > total + 0.5) {
      throw StateError('مبلغ دریافتی معتبر نیست یا از جمع فاکتور بیشتر است');
    }

    final at = DateTime.tryParse((inv['issue_date'] as String?) ?? '') ??
        DateTime.now();
    await txn.insert('invoice_payments', {
      'invoice_id': invoiceId,
      'method': method,
      'amount': received,
      'due_date': DateTime(at.year, at.month, at.day).toIso8601String(),
      'status': 'paid',
      'paid_date': at.toIso8601String(),
      'notes': null,
      'backup_uid':
          FinanceRepository.generateUid().replaceFirst('fin-', 'ipay-'),
      'created_at': DateTime.now().toIso8601String(),
    });

    if (received >= total - 0.5) {
      await FinanceInvoicePosting.onInvoiceIssued(txn, invoiceId: invoiceId);
    } else {
      // دریافت ناقص: سهم کالا به نسبت مبلغ دریافتی
      await FinanceInvoicePosting.postPaymentShare(txn,
          invoiceId: invoiceId,
          paidTotalAfter: received,
          at: at,
          label: PaymentMethods.label(method));
    }
  }

  /// مبلغ دریافتیِ قطعی. null = برای این فاکتور ثبت نشده است.
  /// چک وصول‌نشده دریافتی حساب نمی‌شود.
  static Future<double?> receivedFor(Invoice invoice) async {
    if (invoice.id == null ||
        invoice.isDraft == 1 ||
        invoice.type == InvoiceType.productPurchase) {
      return null;
    }
    final db = await DatabaseHelper.instance.database;
    final rows = await db.query('invoice_payments',
        where: 'invoice_id = ?', whereArgs: [invoice.id]);
    if (rows.isEmpty) return null;
    var sum = 0.0;
    for (final r in rows) {
      if (r['status'] == 'paid') sum += (r['amount'] as num?)?.toDouble() ?? 0.0;
    }
    return sum;
  }
}
