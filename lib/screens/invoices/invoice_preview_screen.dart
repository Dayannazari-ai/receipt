import 'package:flutter/material.dart';
import 'package:printing/printing.dart';
import '../../models/app_settings.dart';
import '../../models/customer.dart';
import '../../models/invoice.dart';
import '../../repositories/invoice_payment_repository.dart';
import '../../services/pdf_service.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/persian_date.dart';
import '../../utils/thousands_input_formatter.dart';
import 'dart:typed_data';
import 'signature_screen.dart';

/// خروجی تأیید نهایی. received = null یعنی مبلغ دریافتی ثبت نمی‌شود (خرید کالا).
class InvoicePreviewResult {
  final double? received;
  final Uint8List? signature;
  const InvoicePreviewResult({this.received, this.signature});
}

/// پیش‌نمایش فاکتور قبل از صدور نهایی. چیزی در دیتابیس نوشته نمی‌شود.
/// خروجی: InvoicePreviewResult = تأیید، null = بازگشت و اصلاح.
class InvoicePreviewScreen extends StatefulWidget {
  final Invoice invoice;
  final List<InvoiceItem> items;
  final List<SideCost> sideCosts;
  final Customer? customer;
  final AppSettings settings;
  final String vehicleLabel;
  final List<PaymentLine> paymentLines;

  const InvoicePreviewScreen({
    super.key,
    required this.invoice,
    required this.items,
    required this.sideCosts,
    required this.customer,
    required this.settings,
    this.vehicleLabel = '',
    this.paymentLines = const [],
  });

  @override
  State<InvoicePreviewScreen> createState() => _InvoicePreviewScreenState();
}

class _InvoicePreviewScreenState extends State<InvoicePreviewScreen> {
  final _receivedCtrl = TextEditingController();
  double? _shown; // مبلغی که الان در PDF چاپ شده
  Widget? _pdf;
    bool _askSignature = false;

  Future<void> _confirm() async {
    Uint8List? png;
    if (_askSignature) {
      png = await Navigator.of(context).push<Uint8List>(MaterialPageRoute(
        builder: (_) => SignatureScreen(
            summary:
                '${widget.customer?.name ?? ''}  •  جمع فاکتور: ${_money(_inv.finalAmount)}'),
      ));
      if (png == null || !mounted) return; // انصراف: فاکتور صادر نمی‌شود
    }
    Navigator.of(context).pop(InvoicePreviewResult(
        received: !_hasReceived ? null : (_editable ? _typed : _shown),
        signature: png));
  }

  Invoice get _inv => widget.invoice;
  bool get _hasReceived => _inv.type != InvoiceType.productPurchase;
  bool get _editable =>
      _hasReceived &&
      _inv.paymentType != PaymentType.nonCash &&
      _inv.paymentType != PaymentType.combined;

  @override
  void initState() {
    super.initState();
    if (!_hasReceived) return;
    var initial = _inv.finalAmount;
    if (_inv.paymentType == PaymentType.nonCash) {
      initial = 0; // چک تا وصول دریافتی نیست
    } else if (_inv.paymentType == PaymentType.combined) {
      initial = widget.paymentLines
          .where((l) => PaymentMethods.immediate.contains(l.method))
          .fold(0.0, (s, l) => s + l.amount);
    }
    _shown = initial;
        final raw = initial.toStringAsFixed(0);
    _receivedCtrl.text = ThousandsInputFormatter()
        .formatEditUpdate(
            TextEditingValue.empty,
            TextEditingValue(
                text: raw,
                selection: TextSelection.collapsed(offset: raw.length)))
        .text;
  }

  @override
  void dispose() {
    _receivedCtrl.dispose();
    super.dispose();
  }

  double? get _typed => double.tryParse(
      ThousandsInputFormatter.unformat(_receivedCtrl.text.trim()));

  bool get _valid {
    if (!_editable) return true;
    final v = _typed;
    return v != null && v >= 0 && v <= _inv.finalAmount + 0.5;
  }

  void _commit() {
    FocusScope.of(context).unfocus();
    if (!_editable || !_valid || _typed == _shown) return;
    setState(() {
      _shown = _typed;
      _pdf = null;
    });
  }

  String _money(double v) =>
      CurrencyFormatter.format(v, widget.settings.currency);

  Widget _buildPdf() => PdfPreview(
        key: ValueKey(_shown),
        build: (format) async {
          final file = await PdfService.generateInvoicePdf(
            invoice: _inv,
            items: widget.items,
            sideCosts: widget.sideCosts,
            customer: widget.customer,
            settings: widget.settings,
            vehicleLabel: widget.vehicleLabel,
            receivedPreview: _shown,
          );
          return file.readAsBytes();
        },
        allowPrinting: false,
        allowSharing: false,
        canChangePageFormat: false,
        canChangeOrientation: false,
      );

  Widget _receivedPanel() {
    final v = _editable ? _typed : _shown;
    String info;
    if (!_valid || v == null) {
      info = 'مبلغ باید بین صفر و جمع فاکتور باشد';
    } else {
      final rest = _inv.finalAmount - v;
      final status = rest <= 0.5
          ? 'تسویه شده'
          : (v <= 0 ? 'پرداخت نشده' : 'پرداخت جزئی');
      info = 'مانده بدهی: ${_money(rest < 0 ? 0 : rest)}  •  $status';
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('مبلغ کل فاکتور: ${_money(_inv.finalAmount)}',
            style: const TextStyle(fontWeight: FontWeight.bold)),
        const SizedBox(height: 6),
        TextField(
          controller: _receivedCtrl,
          enabled: _editable,
          decoration: InputDecoration(
              labelText: 'مبلغ دریافتی از مشتری',
              suffixText: widget.settings.currency.label,
              isDense: true),
          keyboardType: TextInputType.number,
          inputFormatters: [ThousandsInputFormatter()],
          onChanged: (_) => setState(() {}),
          onEditingComplete: _commit,
          onTapOutside: (_) => _commit(),
        ),
        const SizedBox(height: 4),
        Text(info,
            style: TextStyle(
                fontSize: 12, color: _valid ? Colors.black87 : Colors.red)),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    final payText = _inv.paymentType == PaymentType.nonCash &&
            _inv.checkDueDate != null
        ? '${_inv.paymentType.label} (سررسید ${PersianDateUtil.formatDateNumeric(_inv.checkDueDate!)})'
        : _inv.paymentType.label;
    _pdf ??= _buildPdf();

    return Scaffold(
      appBar: AppBar(title: const Text('پیش‌نمایش قبل از صدور')),
      body: Column(children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          color: primary.withOpacity(0.10),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(
              'شماره فاکتور: ${PersianDateUtil.toPersianDigits(_inv.invoiceNumber)}   |   نوع پرداخت: $payText',
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
            ),
            if ((_inv.paymentAccountInfo ?? '').isNotEmpty)
              Text('حساب مقصد: ${_inv.paymentAccountInfo}',
                  style: const TextStyle(fontSize: 12)),
            const Text('این فقط پیش‌نمایش است؛ تا تأیید نهایی چیزی ثبت نمی‌شود.',
                style: TextStyle(fontSize: 12, color: Colors.grey)),
          ]),
        ),
        if (_hasReceived) _receivedPanel(),
        Expanded(child: _pdf!),
                if (MediaQuery.of(context).viewInsets.bottom == 0)
          CheckboxListTile(
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            value: _askSignature,
            onChanged: (v) => setState(() => _askSignature = v ?? false),
            title: const Text(
                'مشتری فاکتور را بررسی کرده و درخواست ثبت تأیید و امضای ایشان را دارم.'),
          ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  icon: const Icon(Icons.arrow_back),
                  label: const Text('بازگشت و اصلاح'),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green,
                      foregroundColor: Colors.white),
                  icon: const Icon(Icons.check_circle_outline),
                  label: const Text('تأیید و صدور نهایی'),
                                    onPressed: _valid ? _confirm : null,
                ),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}
