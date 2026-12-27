import 'package:flutter/material.dart';
import '../../models/app_settings.dart';
import '../../models/invoice.dart';
import '../../repositories/invoice_received.dart';
import '../../utils/currency_formatter.dart';

/// دریافتی و مانده در صفحه‌ی جزئیات فاکتور.
class ReceivedSummary extends StatelessWidget {
  final Invoice invoice;
  final Currency currency;
  const ReceivedSummary(
      {super.key, required this.invoice, required this.currency});

  Widget _row(String k, String v) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [Text(k), Text(v)]),
      );

  @override
  Widget build(BuildContext context) {
    // پرداخت ترکیبی خلاصه‌ی خودش را دارد.
    if (invoice.paymentType == PaymentType.combined) {
      return const SizedBox.shrink();
    }
    return FutureBuilder<double?>(
      future: InvoiceReceived.receivedFor(invoice),
      builder: (context, snap) {
        final paid = snap.data;
        if (paid == null) return const SizedBox.shrink();
        final rest = invoice.finalAmount - paid;
        final status = rest <= 0.5
            ? 'تسویه شده'
            : (paid <= 0 ? 'پرداخت نشده' : 'پرداخت جزئی');
        return Column(children: [
          _row('مبلغ دریافتی', CurrencyFormatter.format(paid, currency)),
          _row('مانده بدهی',
              CurrencyFormatter.format(rest < 0 ? 0 : rest, currency)),
          _row('وضعیت پرداخت', status),
        ]);
      },
    );
  }
}
