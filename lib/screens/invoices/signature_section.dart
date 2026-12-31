import 'dart:typed_data';
import 'package:flutter/material.dart';
import '../../models/invoice.dart';
import '../../repositories/invoice_signature_repository.dart';
import '../../utils/persian_date.dart';
import 'signature_screen.dart';

/// وضعیت امضای مشتری در صفحه‌ی جزئیات فاکتور.
class SignatureSection extends StatefulWidget {
  final Invoice invoice;
  final String customerName;
  const SignatureSection(
      {super.key, required this.invoice, required this.customerName});

  @override
  State<SignatureSection> createState() => _SignatureSectionState();
}

class _SignatureSectionState extends State<SignatureSection> {
  Future<void> _sign() async {
    final inv = widget.invoice;
    final png = await Navigator.of(context).push<Uint8List>(MaterialPageRoute(
      builder: (_) => SignatureScreen(
          summary:
              'فاکتور ${PersianDateUtil.toPersianDigits(inv.invoiceNumber)}  ${widget.customerName}'),
    ));
    if (png == null) return;
    try {
      await InvoiceSignatureRepository().save(inv.id!, png);
      if (mounted) setState(() {});
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('امضا ذخیره نشد: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.invoice.isDraft == 1) return const SizedBox.shrink();
    return FutureBuilder<SignatureInfo>(
      future: InvoiceSignatureRepository().info(widget.invoice.id!),
      builder: (context, snap) {
        final info = snap.data;
        if (info == null) return const SizedBox.shrink();
        var text = 'امضای مشتری ثبت نشده است';
        var color = Colors.grey;
        if (info.state == SignatureState.valid) {
          final at = info.signedAt;
          text = at == null
              ? 'امضای مشتری ثبت شده است'
              : 'امضای مشتری: ${PersianDateUtil.formatDateNumeric(at.toIso8601String())}'
                  ' ساعت ${PersianDateUtil.toPersianDigits('${at.hour}:${at.minute.toString().padLeft(2, '0')}')}';
          color = Colors.green;
        } else if (info.state == SignatureState.outdated) {
          text = 'فاکتور تغییر کرده؛ نیاز به تأیید مجدد مشتری';
          color = Colors.orange;
        }
        return Column(children: [
          const Divider(),
          Text(text, style: TextStyle(color: color, fontSize: 13)),
          if (info.wantsPaper != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                info.wantsPaper!
                    ? 'مشتری درخواست فاکتور فیزیکی دارد'
                    : 'مشتری فاکتور فیزیکی نمی‌خواهد',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: info.wantsPaper! ? Colors.red : Colors.grey),
              ),
            ),
          if (info.state != SignatureState.valid)
            TextButton.icon(
              icon: const Icon(Icons.draw_outlined, size: 18),
              label: const Text('دریافت امضا'),
              onPressed: _sign,
            ),
        ]);
      },
    );
  }
}
