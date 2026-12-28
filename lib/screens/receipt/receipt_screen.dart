import 'package:flutter/material.dart';
import 'package:persian_datetime_picker/persian_datetime_picker.dart';
import 'package:shamsi_date/shamsi_date.dart';
import '../../models/invoice.dart';
import '../../models/customer.dart';
import '../../models/product.dart';
import '../../models/service.dart';
import '../../models/vehicle.dart';
import '../../models/vehicle_reference.dart';
import '../../models/payment_account.dart';
import '../../models/app_settings.dart';
import '../../repositories/customer_repository.dart';
import '../../repositories/product_repository.dart';
import '../../repositories/service_repository.dart';
import '../../repositories/service_group_repository.dart';
import '../../repositories/vehicle_reference_repository.dart';
import '../../repositories/payment_account_repository.dart';
import '../../repositories/settings_repository.dart';
import '../../repositories/finance_repository.dart';
import '../../repositories/invoice_visit_repository.dart';
import '../reminders/cheque_reminders.dart';
import '../../repositories/invoice_payment_repository.dart';
import 'payment_lines_editor.dart';
import '../../services/invoice_service.dart';
import '../../utils/currency_formatter.dart';
import '../../utils/honorific.dart';
import '../../utils/persian_date.dart';
import '../../utils/thousands_input_formatter.dart';
import '../invoices/invoice_detail_screen.dart';
import '../invoices/invoice_preview_screen.dart';
import '../products/barcode_scanner_screen.dart';
import '../vehicles/vehicle_picker_sheet.dart';
import '../voice_search_sheet.dart';
import '../products/product_form_screen.dart';
import 'quick_add_customer_dialog.dart';
import 'dart:typed_data';
import '../../repositories/invoice_signature_repository.dart';

/// صفحه‌ی اصلی «رسید»: صدور فاکتور با انتخاب نوع، مشتری، اقلام، هزینه جانبی و نوع پرداخت.
class ReceiptScreen extends StatefulWidget {
  const ReceiptScreen({super.key});
  @override
  State<ReceiptScreen> createState() => _ReceiptScreenState();
}

class _ReceiptScreenState extends State<ReceiptScreen> {
  final _customerRepo = CustomerRepository();
  final _productRepo = ProductRepository();
  final _serviceRepo = ServiceRepository();
  final _paymentRepo = PaymentAccountRepository();
  final _settingsRepo = SettingsRepository();
  final _invoiceService = InvoiceService();

  final _nameCtrl = TextEditingController();
  final _mobileCtrl = TextEditingController();
  final _notesCtrl = TextEditingController();
  final _kmCtrl = TextEditingController();
  final _visitRepo = InvoiceVisitRepository();
  List<PaymentLine> _payLines = [];
  String? _autoKm; // آخرین کیلومتری که خودکار پر شده
  String _honorific = defaultHonorific; // پیشوند مشتری جدید

  /// true یعنی عددِ داخل کادر را خود کاربر نوشته (نه پیش‌فرض خودکار).
  bool get _kmUserEdited {
    final t = ThousandsInputFormatter.unformat(_kmCtrl.text.trim());
    return t.isNotEmpty && t != _autoKm;
  }

  InvoiceType _type = InvoiceType.electrical;
  PaymentType _paymentType = PaymentType.onlinePayment;
  PaymentAccount? _selectedAccount;
  DateTime? _checkDueDate;
  List<PaymentAccount> _accounts = [];
  AppSettings _settings = AppSettings();
  int? _selectedCustomerId;
  Vehicle? _selectedVehicle;
  String _selectedVehicleLabel = '';

  final List<InvoiceCartLine> _lines = [];
  final List<SideCostLine> _sideCosts = [];
  bool _issuing = false;
  bool _loadingInitial = true;
  String _nextInvoiceNumber = '';
  // شماره‌ی آزادشده‌ای که کاربر دستی انتخاب کرده؛ null یعنی شماره‌ی بعدیِ خودکار.
  String? _manualNumber;
  bool _hasFinanceAccount = false;
  bool _financePay = true;
  DateTime _issueDateTime = DateTime.now();

  // فهرست بازشونده‌ی انتخاب مشتری (null = در حال بارگذاری).
  bool _customerListOpen = false;
  List<Customer>? _customerResults;
  int _customerSearchSeq = 0;

  /// شماره‌ای که این فاکتور با آن صادر می‌شود (دستی یا خودکار).
  String get _activeNumber => _manualNumber ?? _nextInvoiceNumber;

  @override
  void initState() {
    super.initState();
    _init();
  }

  Future<void> _init() async {
    final settings = await _settingsRepo.getSettings();
    final accounts = await _paymentRepo.getAll();
    final hasFinance = await FinanceRepository().getGoodsSalesAccount() != null;
    final nextNum = await _invoiceService.nextInvoiceNumber(_type);
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _accounts = accounts;
      _hasFinanceAccount = hasFinance;
      _financePay = hasFinance;
      _nextInvoiceNumber = nextNum;
      _loadingInitial = false;
    });
  }

  Future<void> _refreshInvoiceNumber() async {
    final nextNum = await _invoiceService.nextInvoiceNumber(_type);
    if (mounted) setState(() => _nextInvoiceNumber = nextNum);
  }

  /// انتخاب دستی یکی از شماره‌های آزادشده‌ی (باطل‌شده) همین نوع فاکتور.
  Future<void> _pickInvoiceNumber() async {
    final freed = await _invoiceService.freedNumbers(_type);
    if (!mounted) return;
    final others = freed.where((n) => n != _nextInvoiceNumber).toList();
    if (others.isEmpty) {
      _showMsg('شماره‌ی آزادشده‌ی دیگری برای این نوع فاکتور وجود ندارد');
      return;
    }
    final choice = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _InvoiceNumberPickerSheet(
        nextNumber: _nextInvoiceNumber,
        freedNumbers: others,
        selected: _activeNumber,
      ),
    );
    if (choice == null) return;
    setState(() => _manualNumber = choice == _nextInvoiceNumber ? null : choice);
  }

  double get _itemsTotal => _lines.fold(0.0, (s, l) => s + l.total);
  double get _sideCostsTotal => _sideCosts.fold(0.0, (s, c) => s + c.amount);
  double get _finalAmount => _itemsTotal + _sideCostsTotal;

  Future<void> _pickIssueDateTime() async {
    final jalali = await showPersianDatePicker(
      context: context,
      initialDate: Jalali.fromDateTime(_issueDateTime),
      firstDate: Jalali(1394, 1, 1),
      lastDate: Jalali(1450, 12, 29),
    );
    if (jalali == null) return;
    if (!mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(_issueDateTime),
    );
    if (time == null) return;
    final g = jalali.toDateTime();
    setState(() {
      _issueDateTime = DateTime(g.year, g.month, g.day, time.hour, time.minute);
    });
  }

  void _showMsg(String msg) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));

  void _clearVehicle() {
    _selectedVehicle = null;
    _selectedVehicleLabel = '';
    // کیلومترِ خودکارِ خودروی قبلی نباید بماند؛ عددِ دستیِ کاربر دست‌نخورده می‌ماند.
    if (!_kmUserEdited) _kmCtrl.clear();
    _autoKm = null;
  }

  // ---------------- انتخاب مشتری (کادر بازشونده با جست‌وجوی لحظه‌ای) ----------------

  /// جست‌وجوی لحظه‌ای مشتریان بر اساس نام یا موبایل. شماره‌ی درخواست جلوی
  /// نشستن نتیجه‌ی قدیمی روی نتیجه‌ی جدید را می‌گیرد. چیزی در دیتابیس
  /// نوشته نمی‌شود.
  Future<void> _searchCustomers(String q) async {
    final seq = ++_customerSearchSeq;
    final query = q.trim();
    final list = query.isEmpty ? await _customerRepo.getAll() : await _customerRepo.search(query);
    if (!mounted || seq != _customerSearchSeq) return;
    setState(() => _customerResults = list);
  }

  void _openCustomerList() {
    if (_customerListOpen) return;
    setState(() {
      _customerListOpen = true;
      _customerResults = null;
    });
    // اگر مشتری انتخاب شده، برای تغییر مشتری کل فهرست نشان داده می‌شود.
    _searchCustomers(_selectedCustomerId != null ? '' : _nameCtrl.text);
  }

  void _toggleCustomerList() {
    if (_customerListOpen) {
      setState(() => _customerListOpen = false);
    } else {
      _openCustomerList();
    }
  }

  void _selectCustomer(Customer c) {
    FocusScope.of(context).unfocus();
    setState(() {
      // خودروی مشتری قبلی نباید به مشتری جدید بچسبد.
      if (_selectedCustomerId != c.id) _clearVehicle();
      _selectedCustomerId = c.id;
      _nameCtrl.text = c.name;
      _mobileCtrl.text = c.mobile;
      _customerListOpen = false;
    });
  }

  /// افزودن مشتری جدید از داخل همین صفحه (دیالوگ). بعد از ثبت، مشتری برای
  /// همین فاکتور انتخاب می‌شود. اگر موبایل تکراری باشد مشتری قبلی انتخاب می‌شود.
  Future<void> _addNewCustomer() async {
    final result = await showQuickAddCustomerDialog(
      context,
      initialName: _nameCtrl.text.trim(),
      initialMobile: _mobileCtrl.text.trim(),
      initialHonorific: _honorific,
    );
    if (result == null || !mounted) return;
    _selectCustomer(result.customer);
    if (result.alreadyExisted) {
      _showMsg('مشتری با این شماره از قبل ثبت شده بود؛ همان مشتری انتخاب شد');
    }
  }

  Widget _customerResultsPanel() {
    final results = _customerResults;
    if (results == null) {
      return const Padding(
        padding: EdgeInsets.all(16),
        child: Center(child: SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))),
      );
    }
    if (results.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Column(children: [
          const Text('مشتری یافت نشد', style: TextStyle(color: Colors.grey)),
          const SizedBox(height: 4),
          TextButton.icon(
            icon: const Icon(Icons.person_add_alt_1, size: 18),
            label: const Text('افزودن مشتری جدید'),
            onPressed: _addNewCustomer,
          ),
        ]),
      );
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 260),
      child: ListView.builder(
        shrinkWrap: true,
        itemCount: results.length,
        itemBuilder: (context, i) {
          final c = results[i];
          return ListTile(
            dense: true,
            leading: const CircleAvatar(radius: 16, child: Icon(Icons.person, size: 18)),
            title: Text(c.name),
            subtitle: Text(PersianDateUtil.toPersianDigits(c.mobile)),
            onTap: () => _selectCustomer(c),
          );
        },
      ),
    );
  }

  /// انتخاب خودرو فقط وقتی ممکن است که مشتری از قبل ذخیره‌شده (با شناسه‌ی
  /// واقعی) انتخاب شده باشد؛ چون خودرو همیشه به یک مشتری واقعی وصل است.
  Future<void> _pickVehicle() async {
    if (_selectedCustomerId == null) {
      _showMsg('برای انتخاب خودرو، ابتدا مشتری را از لیست انتخاب کنید');
      return;
    }
    final result = await showModalBottomSheet<VehiclePickerResult>(
      context: context,
      isScrollControlled: true,
      builder: (_) => VehiclePickerSheet(customerId: _selectedCustomerId!),
    );
    if (result == null) return;
    if (result.vehicle == null) {
      setState(_clearVehicle);
      return;
    }
    final v = result.vehicle!;
    final brands = await VehicleReferenceRepository().getAllBrands(includeDeleted: true);
    final brandNames = {for (final b in brands) b.id!: b.name};
    String modelName = '';
    if (v.brandId != null && v.modelId != null) {
      final ms = await VehicleReferenceRepository().getModelsByBrand(v.brandId!);
      final match = ms.where((m) => m.id == v.modelId);
      if (match.isNotEmpty) modelName = match.first.name;
    }
    final parts = <String>[
      if (v.brandId != null) brandNames[v.brandId] ?? '',
      modelName,
    ].where((p) => p.isNotEmpty).toList();
    if (!mounted) return;
    setState(() {
      _selectedVehicle = v;
      _selectedVehicleLabel = parts.isEmpty ? 'خودروی بدون مشخصات' : parts.join(' - ');
    });
    _applyDefaultKm(v);
  }

  /// کیلومتر پیش‌فرض = آخرین کیلومتر ثبت‌شده‌ی همین خودرو. قابل ویرایش است.
  /// اگر کاربر خودش عددی نوشته باشد، بی‌خبر جایگزین نمی‌شود؛ فقط پیشنهاد می‌شود.
  Future<void> _applyDefaultKm(Vehicle v) async {
    if (v.id == null) return;
    final km = await _visitRepo.getLastMileage(v.id!);
    if (!mounted || _selectedVehicle?.id != v.id) return;
    if (_kmUserEdited) {
      if (km != null && _parseKm() != km) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('آخرین کیلومتر ثبت‌شده‌ی این خودرو: ${CurrencyFormatter.formatPlain(km)}'),
          action: SnackBarAction(
            label: 'جایگزینی',
            onPressed: () => setState(() {
              _kmCtrl.text = '$km';
              _autoKm = '$km';
            }),
          ),
        ));
      }
      return;
    }
    setState(() {
      if (km == null) {
        _kmCtrl.clear();
        _autoKm = null;
      } else {
        _kmCtrl.text = '$km';
        _autoKm = '$km';
      }
    });
  }

  Future<void> _addItemManually() async {
    if (_type.isServiceType) {
      final result = await showModalBottomSheet<List<InvoiceCartLine>>(
        context: context,
        isScrollControlled: true,
        builder: (_) => _ServicePickerSheet(invoiceType: _type, vehicle: _selectedVehicle),
      );
      if (result != null && result.isNotEmpty) setState(() => _lines.addAll(result));
    } else {
      final result = await showModalBottomSheet<List<InvoiceCartLine>>(
        context: context,
        isScrollControlled: true,
        builder: (_) => const _ProductPickerSheet(),
      );
      if (result != null && result.isNotEmpty) setState(() => _lines.addAll(result));
    }
  }

  /// اسکن بارکد و افزودن مستقیم کالا به فاکتور. اگر بارکد ناشناخته بود،
  /// امکان ثبت کالای جدید (با بارکد از‌پیش‌پرشده) فراهم می‌شود.
  Future<void> _scanBarcodeForItem() async {
    if (_type.isServiceType) {
      _showMsg('اسکن بارکد فقط برای کالا در دسترس است');
      return;
    }
    final barcode = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const BarcodeScannerScreen()),
    );
    if (barcode == null || !mounted) return;

    final product = await _productRepo.getByBarcode(barcode);
    if (product != null) {
      setState(() => _lines.add(InvoiceCartLine(
            itemType: InvoiceItemType.product,
            productId: product.id,
            description: product.name,
            itemCode: product.code,
            quantity: 1,
            unitPrice: product.sellPrice,
          )));
      _showMsg('${product.name} به فاکتور اضافه شد');
      return;
    }

    if (!mounted) return;
    final createNew = await showDialog<bool>(
      context: context,
      builder: (_) => AlertDialog(
        title: const Text('کالای ناشناخته'),
        content: const Text('این کالا در بانک اطلاعاتی وجود ندارد. آیا می‌خواهید کالای جدید ثبت کنید؟'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('انصراف')),
          TextButton(onPressed: () => Navigator.pop(context, true), child: const Text('بله')),
        ],
      ),
    );
    if (createNew == true && mounted) {
      final newProduct = await Navigator.of(context).push<Product>(
        MaterialPageRoute(builder: (_) => ProductFormScreen(initialBarcode: barcode)),
      );
      if (newProduct != null) {
        setState(() => _lines.add(InvoiceCartLine(
              itemType: InvoiceItemType.product,
              productId: newProduct.id,
              description: newProduct.name,
              itemCode: newProduct.code,
              quantity: 1,
              unitPrice: newProduct.sellPrice,
            )));
      }
    }
  }

  /// جستجوی صوتی کالا/خدمت و افزودن مستقیم به فاکتور.
  Future<void> _voiceSearchForItem() async {
    final scope = _type.isServiceType ? VoiceSearchScope.services : VoiceSearchScope.products;
    final result = await showModalBottomSheet<VoiceSearchResult>(
      context: context,
      isScrollControlled: true,
      builder: (_) => VoiceSearchSheet(scope: scope),
    );
    if (result == null) return;
    if (result.service != null) {
      final s = result.service!;
      setState(() => _lines.add(InvoiceCartLine(
            itemType: InvoiceItemType.service,
            serviceId: s.id,
            description: s.name,
            itemCode: s.code,
            quantity: 1,
            unitPrice: s.price,
          )));
    } else if (result.product != null) {
      final p = result.product!;
      setState(() => _lines.add(InvoiceCartLine(
            itemType: InvoiceItemType.product,
            productId: p.id,
            description: p.name,
            itemCode: p.code,
            quantity: 1,
            unitPrice: p.sellPrice,
          )));
    }
  }

  Future<void> _editLinePrice(int index) async {
    final line = _lines[index];
    final priceCtrl = TextEditingController(text: line.unitPrice.toStringAsFixed(0));
    final qtyCtrl = TextEditingController(text: line.quantity.toString());
    final codeCtrl = TextEditingController(text: line.itemCode ?? '');
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(line.description),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: qtyCtrl, decoration: const InputDecoration(labelText: 'تعداد'), keyboardType: TextInputType.number),
          const SizedBox(height: 12),
          TextField(controller: priceCtrl, decoration: const InputDecoration(labelText: 'قیمت واحد'), keyboardType: TextInputType.number, inputFormatters: [ThousandsInputFormatter()]),
          const SizedBox(height: 12),
          TextField(controller: codeCtrl, decoration: const InputDecoration(labelText: 'کد کالا/خدمت')),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('انصراف')),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('ذخیره')),
        ],
      ),
    );
    if (saved == true) {
      final newQty = int.tryParse(qtyCtrl.text) ?? line.quantity;
      final newPrice = double.tryParse(ThousandsInputFormatter.unformat(priceCtrl.text)) ?? line.unitPrice;
      final newCode = codeCtrl.text.trim();
      setState(() {
        _lines[index].quantity = newQty;
        _lines[index].unitPrice = newPrice;
        _lines[index].itemCode = newCode.isEmpty ? null : newCode;
      });
    }
  }

  Future<void> _addSideCost() async {
    final titleCtrl = TextEditingController();
    final amountCtrl = TextEditingController();
    final result = await showModalBottomSheet<SideCostLine>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => Padding(
        padding: EdgeInsets.only(left: 16, right: 16, top: 16, bottom: MediaQuery.of(ctx).viewInsets.bottom + 16),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('افزودن هزینه جانبی', style: TextStyle(fontWeight: FontWeight.bold)),
          const SizedBox(height: 12),
          TextField(controller: titleCtrl, decoration: const InputDecoration(labelText: 'عنوان هزینه')),
          const SizedBox(height: 12),
          TextField(controller: amountCtrl, decoration: const InputDecoration(labelText: 'مبلغ'), keyboardType: TextInputType.number, inputFormatters: [ThousandsInputFormatter()]),
          const SizedBox(height: 16),
          ElevatedButton(
            onPressed: () {
              final amount = double.tryParse(ThousandsInputFormatter.unformat(amountCtrl.text)) ?? 0;
              if (titleCtrl.text.trim().isEmpty || amount <= 0) return;
              Navigator.pop(ctx, SideCostLine(title: titleCtrl.text.trim(), amount: amount));
            },
            child: const Text('افزودن'),
          ),
        ]),
      ),
    );
    if (result != null) setState(() => _sideCosts.add(result));
  }

  /// اعتبارسنجی مشترک قبل از صدور فاکتور اصلی یا ذخیره‌ی پیش‌فاکتور.
  bool _validateBeforeIssue() {
    if (_lines.isEmpty) {
      _showMsg('حداقل یک قلم اضافه کنید');
      return false;
    }
    if ((_paymentType == PaymentType.cardToCard || _paymentType == PaymentType.bankTransfer) &&
        _selectedAccount == null &&
        _accounts.isNotEmpty) {
      _showMsg('لطفاً حساب مقصد را انتخاب کنید');
      return false;
    }
    if (_paymentType == PaymentType.combined) {
      final err = PaymentLine.validate(_payLines, _finalAmount);
      if (err != null) {
        _showMsg(err);
        return false;
      }
    }
    if (_paymentType == PaymentType.nonCash && _checkDueDate == null) {
      _showMsg('لطفاً تاریخ سررسید چک را مشخص کنید');
      return false;
    }
    return true;
  }

  /// Dialog انتخاب نوع ذخیره: صدور فاکتور اصلی، ذخیره به‌عنوان پیش‌فاکتور، یا انصراف.
  /// «صدور فاکتور اصلی» اول پیش‌نمایش نشان می‌دهد و فقط با تأیید نهایی صادر می‌کند.
    Future<void> _issueAsFinal(double? received, Uint8List? signature) async {
    if (!_validateBeforeIssue()) return;
    if (!mounted) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('نوع ذخیره فاکتور را انتخاب کنید'),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.green, foregroundColor: Colors.white),
            icon: const Icon(Icons.check_circle_outline),
            label: const Text('صدور فاکتور اصلی'),
            onPressed: () => Navigator.pop(ctx, 'final'),
          ),
          const SizedBox(height: 10),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(backgroundColor: Colors.orange, foregroundColor: Colors.white),
            icon: const Icon(Icons.edit_note_outlined),
            label: const Text('ذخیره به‌عنوان پیش‌فاکتور'),
            onPressed: () => Navigator.pop(ctx, 'draft'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, null), child: const Text('انصراف')),
        ],
      ),
    );
    if (choice == 'final') {
     final result = await _showPreview();
      if (result != null) await _issueAsFinal(result.received, result.signature)
    } else if (choice == 'draft') {
      await _issueAsDraft();
    }
  }

  /// پیش‌نمایش فاکتور قبل از صدور نهایی. هیچ چیزی در دیتابیس ثبت نمی‌شود؛
  /// آبجکت‌های موقت ساخته و فقط PDF نمایش داده می‌شود. true = تأیید نهایی.
    Future<InvoicePreviewResult?> _showPreview() async {
    final typedName = _nameCtrl.text.trim();
    final customerName = _selectedCustomerId == null ? withHonorific(_honorific, typedName) : typedName;
    final customer =
        customerName.isEmpty ? null : Customer(name: customerName, mobile: _mobileCtrl.text.trim());
    // مثل صدور واقعی: خودرو فقط وقتی نمایش داده می‌شود که متعلق به مشتریِ انتخاب‌شده باشد.
    final vehicleLabel = (_selectedVehicle != null &&
            _selectedCustomerId != null &&
            _selectedVehicle!.customerId == _selectedCustomerId)
        ? _selectedVehicleLabel
        : '';

    final invoice = Invoice(
      invoiceNumber: _activeNumber,
      type: _type,
      issueDate: _issueDateTime.toIso8601String(),
      itemsTotal: _itemsTotal,
      sideCosts: _sideCostsTotal,
      finalAmount: _finalAmount,
      paymentType: _paymentType,
      paymentAccountInfo:
          _selectedAccount != null ? '${_selectedAccount!.title}: ${_selectedAccount!.number}' : null,
      checkDueDate: _checkDueDate?.toIso8601String(),
      notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
      isDraft: 0,
      vehicleId: (_selectedVehicle != null &&
              _selectedCustomerId != null &&
              _selectedVehicle!.customerId == _selectedCustomerId)
          ? _selectedVehicle!.id
          : null,
      mileageKm: _parseKm(),
    );
    final items = _lines
        .map((l) => InvoiceItem(
              invoiceId: 0,
              itemType: l.itemType,
              serviceId: l.serviceId,
              productId: l.productId,
              description: l.description,
              itemCode: l.itemCode,
              quantity: l.quantity,
              unitPrice: l.unitPrice,
              total: l.total,
            ))
        .toList();
    final sideCosts =
        _sideCosts.map((c) => SideCost(invoiceId: 0, title: c.title, amount: c.amount)).toList();

        return Navigator.of(context).push<InvoicePreviewResult>(
      MaterialPageRoute(
        builder: (_) => InvoicePreviewScreen(
          invoice: invoice,
          items: items,
          sideCosts: sideCosts,
          customer: customer,
          settings: _settings,
          vehicleLabel: vehicleLabel,
          paymentLines: _payLines,
        ),
      ),
    );
  }

  /// پیدا کردن یا ساختن مشتری واقعی. اگر مشتری با شناسه انتخاب نشده ولی نام
  /// وارد شده باشد، بر اساس موبایل جستجو یا مشتری تازه ساخته می‌شود.
  Future<int?> _resolveCustomerId() async {
    int? customerId = _selectedCustomerId;
    if (customerId == null && _nameCtrl.text.trim().isNotEmpty) {
      if (_mobileCtrl.text.trim().isNotEmpty) {
        final existing = await _customerRepo.search(_mobileCtrl.text.trim());
        final match = existing.where((c) => c.mobile == _mobileCtrl.text.trim());
        if (match.isNotEmpty) {
          customerId = match.first.id;
        }
      }
      customerId ??= await _customerRepo.insert(Customer(
          name: withHonorific(_honorific, _nameCtrl.text), mobile: _mobileCtrl.text.trim()));
    }
    return customerId;
  }

  void _resetFormAfterSave() {
    _payLines = [];
    _kmCtrl.clear();
    _lines.clear();
    _sideCosts.clear();
    _nameCtrl.clear();
    _mobileCtrl.clear();
    _notesCtrl.clear();
    _honorific = defaultHonorific;
    _selectedCustomerId = null;
    _clearVehicle();
    _issueDateTime = DateTime.now();
    _checkDueDate = null;
    _manualNumber = null;
    _customerListOpen = false;
  }

  /// صدور فاکتور اصلی. منطق دقیقاً مثل قبل است؛ فقط vehicleId هم منتقل می‌شود.
    Future<void> _issueAsFinal(double? received) async {
    setState(() => _issuing = true);
    try {
      final customerId = await _resolveCustomerId();

      // اگر خودرو انتخاب شده ولی متعلق به مشتریِ نهایی نیست (مثلاً مشتری
      // بعد از انتخاب خودرو عوض شد)، برای امنیت رها می‌شود.
      final vehicleId = (_selectedVehicle != null && _selectedVehicle!.customerId == customerId)
          ? _selectedVehicle!.id
          : null;

      final invoiceId = await _invoiceService.issueInvoice(
        paymentLines: _paymentType == PaymentType.combined ? _payLines : const [],
        mileageKm: _parseKm(),
        financePay: _type.isProductPurchase && _hasFinanceAccount && _financePay,
        type: _type,
        customerId: customerId,
        vehicleId: vehicleId,
        lines: _lines,
        sideCosts: _sideCosts,
        paymentType: _paymentType,
        paymentAccountInfo:
            _selectedAccount != null ? '${_selectedAccount!.title}: ${_selectedAccount!.number}' : null,
        notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
        issueDateTime: _issueDateTime,
        checkDueDate: _checkDueDate?.toIso8601String(),
        manualInvoiceNumber: _manualNumber,
        receivedAmount: received,
      );
            if (signature != null) {
        try {
          await InvoiceSignatureRepository().save(invoiceId, signature);
        } catch (_) {
          if (mounted) _showMsg('فاکتور صادر شد ولی امضا ذخیره نشد؛ از صفحه‌ی فاکتور دوباره امضا بگیرید');
        }
            }

      if (mounted) {
        setState(_resetFormAfterSave);
        await Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => InvoiceDetailScreen(invoiceId: invoiceId)));
        _init();
      }
    } catch (e) {
      _showMsg('خطا در صدور فاکتور: ${e is StateError ? e.message : e}');
    } finally {
      if (mounted) setState(() => _issuing = false);
    }
  }

  /// ذخیره به‌عنوان پیش‌فاکتور. شماره از سری جداگانه گرفته می‌شود و هیچ اثری
  /// روی موجودی کالا ندارد. پیش‌فاکتور را می‌توان بعداً از تب «پیش‌فاکتورها»
  /// باز و ویرایش، یا به فاکتور اصلی تبدیل کرد.
  Future<void> _issueAsDraft() async {
    setState(() => _issuing = true);
    try {
      final customerId = await _resolveCustomerId();
      final vehicleId = (_selectedVehicle != null && _selectedVehicle!.customerId == customerId)
          ? _selectedVehicle!.id
          : null;

      await _invoiceService.saveDraftInvoice(
        paymentLines: _paymentType == PaymentType.combined ? _payLines : const [],
        mileageKm: _parseKm(),
        financePay: _type.isProductPurchase && _hasFinanceAccount && _financePay,
        type: _type,
        customerId: customerId,
        vehicleId: vehicleId,
        lines: _lines,
        sideCosts: _sideCosts,
        paymentType: _paymentType,
        paymentAccountInfo:
            _selectedAccount != null ? '${_selectedAccount!.title}: ${_selectedAccount!.number}' : null,
        notes: _notesCtrl.text.trim().isEmpty ? null : _notesCtrl.text.trim(),
        issueDateTime: _issueDateTime,
        checkDueDate: _checkDueDate?.toIso8601String(),
      );

      if (mounted) {
        setState(_resetFormAfterSave);
        _showMsg('پیش‌فاکتور ذخیره شد. از بخش «پیش‌فاکتورها» قابل مشاهده و ویرایش است.');
        _init();
      }
    } catch (e) {
      _showMsg('خطا در ذخیره‌ی پیش‌فاکتور: $e');
    } finally {
      if (mounted) setState(() => _issuing = false);
    }
  }

  int? _parseKm() {
    final t = ThousandsInputFormatter.unformat(_kmCtrl.text.trim());
    return int.tryParse(t);
  }

  void _clearDraft() {
    _payLines = [];
    _kmCtrl.clear();
    setState(() {
      _lines.clear();
      _sideCosts.clear();
      _nameCtrl.clear();
      _mobileCtrl.clear();
      _notesCtrl.clear();
      _honorific = defaultHonorific;
      _selectedAccount = null;
      _selectedCustomerId = null;
      _clearVehicle();
      _paymentType = PaymentType.cash;
      _issueDateTime = DateTime.now();
      _checkDueDate = null;
      _manualNumber = null;
      _customerListOpen = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_loadingInitial) return const Scaffold(body: Center(child: CircularProgressIndicator()));
    final primary = Theme.of(context).colorScheme.primary;

    return Scaffold(
      appBar: AppBar(
        title: const Text('رسید'),
        actions: [
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: TextButton(
              style: TextButton.styleFrom(backgroundColor: primary, foregroundColor: Colors.white, shape: const StadiumBorder()),
              onPressed: _issuing ? null : _showIssueDialog,
              child: const Text('انتشار'),
            ),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        const ChequeRemindersCard(),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(color: primary.withOpacity(0.12), borderRadius: BorderRadius.circular(16)),
          child: Column(children: [
            Text(_settings.shopName, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
            const SizedBox(height: 10),
            const Divider(height: 1),
            const SizedBox(height: 10),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
              GestureDetector(
                onTap: _pickIssueDateTime,
                child: Chip(
                  avatar: const Icon(Icons.edit_calendar_outlined, size: 16),
                  label: Text(PersianDateUtil.formatFullWithIcon(_issueDateTime)),
                ),
              ),
              GestureDetector(
                onTap: _pickInvoiceNumber,
                child: Chip(
                  avatar: const Icon(Icons.swap_vert, size: 16),
                  backgroundColor: _manualNumber != null ? Colors.orange.shade100 : null,
                  label: Text('فاکتور ${PersianDateUtil.toPersianDigits(_activeNumber)}'),
                ),
              ),
            ]),
          ]),
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<InvoiceType>(
          value: _type,
          decoration: const InputDecoration(labelText: 'نوع فاکتور'),
          items: InvoiceType.values.map((t) => DropdownMenuItem(value: t, child: Text(t.label))).toList(),
          onChanged: (t) {
            if (t != null) {
              setState(() {
                _type = t;
                _manualNumber = null; // شماره‌ی دستی مخصوص همان نوع قبلی بود
              });
              _refreshInvoiceNumber();
            }
          },
        ),
        const SizedBox(height: 16),
        const Padding(
          padding: EdgeInsets.only(bottom: 8),
          child: Text('مشتری', style: TextStyle(fontWeight: FontWeight.w600)),
        ),
        Container(
          decoration: BoxDecoration(color: const Color(0xFFEFEFF1), borderRadius: BorderRadius.circular(16)),
          child: Column(children: [
            Row(children: [
              // فقط برای مشتری جدید (انتخاب‌نشده از فهرست) نشان داده می‌شود.
              if (_selectedCustomerId == null)
                Padding(
                  padding: const EdgeInsetsDirectional.only(start: 8),
                  child: HonorificPicker(
                    value: _honorific,
                    onChanged: (v) => setState(() => _honorific = v),
                  ),
                ),
              Expanded(
                child: TextField(
                  controller: _nameCtrl,
                  decoration: InputDecoration(
                    labelText: 'نام مشتری',
                    border: InputBorder.none,
                    filled: false,
                    suffixIcon: IconButton(
                      tooltip: 'فهرست مشتریان',
                      icon: Icon(_customerListOpen ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down),
                      onPressed: _toggleCustomerList,
                    ),
                  ),
                  onTap: _openCustomerList,
                  onChanged: (v) {
                    setState(() {
                      _selectedCustomerId = null;
                      _clearVehicle();
                      _customerListOpen = true;
                    });
                    _searchCustomers(v);
                  },
                ),
              ),
            ]),
            if (_customerListOpen) ...[
              const Divider(height: 1),
              _customerResultsPanel(),
            ],
            const Divider(height: 1),
            TextField(
              controller: _mobileCtrl,
              decoration: const InputDecoration(labelText: 'شماره تماس', border: InputBorder.none, filled: false),
              keyboardType: TextInputType.phone,
              onTap: () {
                if (_customerListOpen) setState(() => _customerListOpen = false);
              },
              onChanged: (_) => setState(() {
                _selectedCustomerId = null;
                _clearVehicle();
              }),
            ),
          ]),
        ),
        const SizedBox(height: 10),
        ListTile(
          tileColor: const Color(0xFFEFEFF1),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          leading: const Icon(Icons.directions_car_outlined),
          title: const Text('خودرو'),
          subtitle: Text(_selectedVehicle == null ? 'انتخاب نشده (اختیاری)' : _selectedVehicleLabel),
          trailing: const Icon(Icons.chevron_left),
          onTap: _pickVehicle,
        ),
        const SizedBox(height: 20),
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          const Text('اقلام فاکتور', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
          Row(children: [
            TextButton.icon(
              icon: const Icon(Icons.mic_none, size: 18),
              label: const Text('دستور صوتی'),
              onPressed: _voiceSearchForItem,
            ),
            TextButton.icon(
              icon: const Icon(Icons.qr_code_scanner, size: 18),
              label: const Text('اسکن'),
              onPressed: _scanBarcodeForItem,
            ),
          ]),
        ]),
        TextButton.icon(icon: const Icon(Icons.add), label: const Text('افزودن'), onPressed: _addItemManually),
        const SizedBox(height: 8),
        if (_lines.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 40),
            decoration: BoxDecoration(color: const Color(0xFFEFEFF1), borderRadius: BorderRadius.circular(16)),
            child: const Center(child: Text('لیست فاکتور خالی است')),
          ),
        ..._lines.asMap().entries.map((entry) {
          final i = entry.key;
          final line = entry.value;
          return Card(
            child: ListTile(
              title: Text(line.description),
              subtitle: Text(
                  '${(line.itemCode != null && line.itemCode!.isNotEmpty) ? 'کد: ${line.itemCode}  ' : ''}${PersianDateUtil.toPersianDigits('${line.quantity}')} × ${CurrencyFormatter.format(line.unitPrice, _settings.currency)} = ${CurrencyFormatter.format(line.total, _settings.currency)}'),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  icon: const Icon(Icons.edit_outlined, color: Colors.blue),
                  onPressed: () => _editLinePrice(i),
                ),
                IconButton(
                  icon: const Icon(Icons.delete_outline, color: Colors.red),
                  onPressed: () => setState(() => _lines.removeAt(i)),
                ),
              ]),
            ),
          );
        }),
        const SizedBox(height: 20),
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          const Text('هزینه‌های جانبی', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15)),
          TextButton.icon(icon: const Icon(Icons.add), label: const Text('افزودن هزینه'), onPressed: _addSideCost),
        ]),
        if (_sideCosts.isEmpty)
          Container(
            padding: const EdgeInsets.symmetric(vertical: 24),
            decoration: BoxDecoration(color: const Color(0xFFEFEFF1), borderRadius: BorderRadius.circular(16)),
            child: const Center(child: Text('بدون هزینه')),
          )
        else
          ..._sideCosts.asMap().entries.map((entry) {
            final i = entry.key;
            final c = entry.value;
            return ListTile(
              dense: true,
              title: Text(c.title),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                Text(CurrencyFormatter.format(c.amount, _settings.currency)),
                IconButton(
                    icon: const Icon(Icons.close, size: 18), onPressed: () => setState(() => _sideCosts.removeAt(i))),
              ]),
            );
          }),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(border: Border.all(color: primary), borderRadius: BorderRadius.circular(16)),
          child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
            Text('جمع فاکتور:', style: TextStyle(color: primary, fontWeight: FontWeight.bold)),
            Text(CurrencyFormatter.format(_finalAmount, _settings.currency),
                style: TextStyle(color: primary, fontWeight: FontWeight.bold, fontSize: 16)),
          ]),
        ),
        const SizedBox(height: 20),
        DropdownButtonFormField<PaymentType>(
          value: _paymentType,
          decoration: const InputDecoration(labelText: 'نوع پرداخت'),
          items: PaymentType.values.map((p) => DropdownMenuItem(value: p, child: Text(p.label))).toList(),
          onChanged: (p) => setState(() => _paymentType = p!),
        ),
        const SizedBox(height: 12),
        if (_paymentType == PaymentType.cardToCard || _paymentType == PaymentType.bankTransfer)
          DropdownButtonFormField<PaymentAccount>(
            value: _selectedAccount,
            decoration: const InputDecoration(labelText: 'شماره کارت و شبا'),
            items: _accounts.map((a) => DropdownMenuItem(value: a, child: Text('${a.title} - ${a.number}'))).toList(),
            onChanged: (a) => setState(() => _selectedAccount = a),
          ),
        if (_paymentType == PaymentType.combined)
          PaymentLinesEditor(
            lines: _payLines,
            total: _finalAmount,
            currency: _settings.currency,
            onChanged: (v) => setState(() => _payLines = v),
          ),
        if (_paymentType == PaymentType.nonCash) ...[
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: Colors.red.shade50, borderRadius: BorderRadius.circular(12)),
            child: const Row(children: [
              Icon(Icons.warning_amber, color: Colors.red, size: 18),
              SizedBox(width: 6),
              Expanded(child: Text('با انتخاب چک، این فاکتور در فهرست «مشتریان بدهکار» ثبت می‌شود.', style: TextStyle(fontSize: 12))),
            ]),
          ),
          const SizedBox(height: 10),
          InkWell(
            onTap: () async {
              final jalali = await showPersianDatePicker(
                context: context,
                initialDate: Jalali.fromDateTime(_checkDueDate ?? DateTime.now()),
                firstDate: Jalali(1394, 1, 1),
                lastDate: Jalali(1450, 12, 29),
              );
              if (jalali != null) setState(() => _checkDueDate = jalali.toDateTime());
            },
            child: InputDecorator(
              decoration: const InputDecoration(labelText: 'تاریخ سررسید چک'),
              child: Text(_checkDueDate == null
                  ? 'انتخاب تاریخ'
                  : PersianDateUtil.formatDateNumeric(_checkDueDate!.toIso8601String())),
            ),
          ),
        ],
        const SizedBox(height: 12),
        if (_type.isProductPurchase && _hasFinanceAccount)
          CheckboxListTile(
            contentPadding: EdgeInsets.zero,
            value: _financePay,
            onChanged: (v) => setState(() => _financePay = v ?? false),
            title: const Text('پرداخت از حساب فروش کالا'),
          ),
        TextField(
          controller: _kmCtrl,
          decoration: const InputDecoration(labelText: 'کیلومتر مراجعه خودرو', suffixText: 'کیلومتر'),
          keyboardType: TextInputType.number,
          inputFormatters: [ThousandsInputFormatter()],
        ),
        const SizedBox(height: 12),
        TextField(controller: _notesCtrl, decoration: const InputDecoration(labelText: 'توضیحات'), maxLines: 2),
        const SizedBox(height: 24),
        ElevatedButton(
          onPressed: _issuing ? null : _showIssueDialog,
          child: _issuing
              ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
              : const Text('انتشار'),
        ),
        const SizedBox(height: 10),
        TextButton(onPressed: _clearDraft, child: const Text('پاک کردن پیش‌نویس', style: TextStyle(color: Colors.red))),
      ]),
    );
  }
}

// ---------------- Invoice number picker ----------------

/// انتخاب شماره‌ی فاکتور: شماره‌ی بعدیِ خودکار یا یکی از شماره‌های آزادشده.
/// خروجی: شماره‌ی انتخاب‌شده (String)؛ با بستن بدون انتخاب، null.
class _InvoiceNumberPickerSheet extends StatelessWidget {
  final String nextNumber;
  final List<String> freedNumbers;
  final String selected;
  const _InvoiceNumberPickerSheet({
    required this.nextNumber,
    required this.freedNumbers,
    required this.selected,
  });

  @override
  Widget build(BuildContext context) {
    Widget tile(String number, String subtitle) => ListTile(
          title: Text(PersianDateUtil.toPersianDigits(number)),
          subtitle: Text(subtitle),
          trailing: number == selected ? const Icon(Icons.check_circle, color: Colors.green) : null,
          onTap: () => Navigator.of(context).pop(number),
        );

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.7),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Padding(
            padding: EdgeInsets.all(16),
            child: Text('انتخاب شماره‌ی فاکتور', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
          ),
          Flexible(
            child: ListView(shrinkWrap: true, children: [
              tile(nextNumber, 'شماره‌ی بعدی (خودکار)'),
              const Divider(),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                child: Text('شماره‌های آزادشده (فاکتور باطل‌شده)',
                    style: TextStyle(fontSize: 12, color: Colors.grey)),
              ),
              ...freedNumbers.map((n) => tile(n, 'آزادشده')),
            ]),
          ),
        ]),
      ),
    );
  }
}

// ---------------- Service picker with separate brand/model filters ----------------
//
// ساختار قبلی (تکی: جستجو/فیلتر → انتخاب یک آیتم → فرم تعداد/قیمت →
// افزودن) کاملاً دست‌نخورده است. فقط یک حالت «انتخاب گروهی» اضافه شده:
// با زدن دکمه‌ی چک‌باکس بالای لیست، حالت به چندانتخابی تغییر می‌کند؛ در
// این حالت لمس هر ردیف فقط تیک آن را عوض می‌کند (بدون باز شدن فرم)، و
// دکمه‌ی پایین «تأیید و افزودن به فاکتور» همه‌ی موارد تیک‌خورده را با
// quantity=1 و قیمت پیش‌فرض برمی‌گرداند. خروجی Sheet همیشه یک
// List<InvoiceCartLine> است (در حالت تکی، یک لیست تک‌عضوی).
//
// فیلترهای اولیه از وضعیت فعلی رسید تنظیم می‌شوند (نوع فاکتور ← دسته‌بندی،
// خودرو ← برند و مدل) و کاربر می‌تواند آن‌ها را دستی عوض کند.
class _ServicePickerSheet extends StatefulWidget {
  final InvoiceType invoiceType;
  final Vehicle? vehicle;
  const _ServicePickerSheet({required this.invoiceType, this.vehicle});
  @override
  State<_ServicePickerSheet> createState() => _ServicePickerSheetState();
}

class _ServicePickerSheetState extends State<_ServicePickerSheet> {
  final _serviceRepo = ServiceRepository();
  final _vehicleRepo = VehicleReferenceRepository();
  final _categoryRepo = ServiceCategoryRepository();
  final _groupRepo = ServiceGroupRepository();
  final _searchCtrl = TextEditingController();
  List<ServiceItem> _allResults = [];
  List<ServiceItem> _results = [];
  List<ServiceCategory> _categories = [];
  List<ServiceGroup> _groups = [];
  List<VehicleBrand> _brands = [];
  List<VehicleModel> _models = [];
  Map<int, String> _brandNames = {};
  Map<int, String> _modelNames = {};
  int? _filterCategoryId;
  int? _filterGroupId;
  int? _filterBrandId;
  int? _filterModelId;
  ServiceItem? _selected;
  final _qtyCtrl = TextEditingController(text: '1');
  final _priceCtrl = TextEditingController();

  // ---- حالت انتخاب گروهی ----
  // انتخاب‌ها با تغییر فیلتر/جستجو حفظ می‌شوند.
  bool _multiSelectMode = false;
  final Map<int, ServiceItem> _multiSelected = {};

  @override
  void initState() {
    super.initState();
    _loadCategories();
    _loadBrands();
    _search('');
  }

  /// پیشوند کد دسته‌ی متناظر با نوع فاکتور.
  String? get _typePrefix {
    switch (widget.invoiceType) {
      case InvoiceType.electrical:
        return 'BR';
      case InvoiceType.mechanic:
        return 'M';
      case InvoiceType.suspension:
        return 'J';
      default:
        return null;
    }
  }

  Future<void> _loadCategories() async {
    final cats = await _categoryRepo.getAll();
    if (!mounted) return;
    setState(() => _categories = cats);
    if (_filterCategoryId != null) return;
    for (final c in cats) {
      if (c.codePrefix?.toUpperCase() == _typePrefix) {
        await _onCategoryFilterChanged(c.id);
        break;
      }
    }
  }

  Future<void> _loadBrands() async {
    final brands = await _vehicleRepo.getAllBrands();
    final Map<int, String> brandNames = {for (final b in brands) b.id!: b.name};
    final Map<int, String> modelNames = {};
    final Map<int, List<VehicleModel>> modelsByBrand = {};
    for (final b in brands) {
      final ms = await _vehicleRepo.getModelsByBrand(b.id!);
      modelsByBrand[b.id!] = ms;
      for (final m in ms) {
        modelNames[m.id!] = m.name;
      }
    }
    if (!mounted) return;
    setState(() {
      _brands = brands;
      _brandNames = brandNames;
      _modelNames = modelNames;
      // برند/مدل خودروی رسید؛ اگر حذف شده باشد، فیلتر روی «همه» می‌ماند.
      final v = widget.vehicle;
      if (v != null && _filterBrandId == null && brands.any((b) => b.id == v.brandId)) {
        _filterBrandId = v.brandId;
        _models = modelsByBrand[v.brandId] ?? [];
        _filterModelId = _models.any((m) => m.id == v.modelId) ? v.modelId : null;
      }
    });
    _applyFilter();
  }

  Future<void> _onCategoryFilterChanged(int? categoryId) async {
    setState(() {
      _filterCategoryId = categoryId;
      _filterGroupId = null;
      _groups = [];
    });
    _applyFilter();
    if (categoryId == null) return;
    final groups = await _groupRepo.getByCategory(categoryId);
    if (!mounted || _filterCategoryId != categoryId) return;
    setState(() => _groups = groups);
  }

  Future<void> _onBrandFilterChanged(int? brandId) async {
    setState(() {
      _filterBrandId = brandId;
      _filterModelId = null;
      _models = [];
    });
    if (brandId != null) {
      final models = await _vehicleRepo.getModelsByBrand(brandId);
      if (mounted) setState(() => _models = models);
    }
    _applyFilter();
  }

  void _applyFilter() {
    var list = _allResults;
    if (_filterCategoryId != null) {
      list = list.where((s) => s.categoryId == _filterCategoryId).toList();
    }
    if (_filterGroupId != null) {
      list = list.where((s) => s.serviceGroupId == _filterGroupId).toList();
    }
    if (_filterBrandId != null) {
      list = list.where((s) => s.brandId == null || s.brandId == _filterBrandId).toList();
    }
    if (_filterModelId != null) {
      list = list.where((s) => s.modelId == null || s.modelId == _filterModelId).toList();
    }
    setState(() => _results = list);
  }

  Future<void> _search(String q) async {
    final list = q.isEmpty ? await _serviceRepo.getAll(onlyActive: true) : await _serviceRepo.search(q);
    if (!mounted) return;
    setState(() => _allResults = list);
    _applyFilter();
  }

  String _brandModelLabel(ServiceItem s) {
    if (s.brandId == null) return 'همه برندها';
    final brand = _brandNames[s.brandId] ?? '؟';
    if (s.modelId != null) {
      final model = _modelNames[s.modelId] ?? '';
      return model.isEmpty ? brand : '$brand / $model';
    }
    return brand;
  }

  void _select(ServiceItem s) {
    setState(() {
      _selected = s;
      _priceCtrl.text = s.price.toStringAsFixed(0);
    });
  }

  void _toggleMultiSelectMode() {
    setState(() {
      _multiSelectMode = !_multiSelectMode;
      _multiSelected.clear();
    });
  }

  void _toggleChecked(ServiceItem s, bool? checked) {
    final id = s.id;
    if (id == null) return;
    setState(() {
      if (checked == true) {
        _multiSelected[id] = s;
      } else {
        _multiSelected.remove(id);
      }
    });
  }

  void _confirmMultiSelect() {
    if (_multiSelected.isEmpty) return;
    final lines = _multiSelected.values
        .map((s) => InvoiceCartLine(
              itemType: InvoiceItemType.service,
              serviceId: s.id,
              description: s.name,
              itemCode: s.code,
              quantity: 1,
              unitPrice: s.price,
            ))
        .toList();
    Navigator.pop(context, lines);
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      expand: false,
      builder: (context, scrollController) => Padding(
        padding: EdgeInsets.only(left: 16, right: 16, top: 16, bottom: MediaQuery.of(context).viewInsets.bottom + 16),
        child: _selected == null
            ? Column(children: [
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                  const Text('افزودن خدمت', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  TextButton.icon(
                    icon: Icon(_multiSelectMode ? Icons.checklist : Icons.checklist_outlined, size: 18),
                    label: Text(_multiSelectMode ? 'لغو انتخاب گروهی' : 'انتخاب گروهی'),
                    onPressed: _toggleMultiSelectMode,
                  ),
                ]),
                const SizedBox(height: 4),
                TextField(
                    controller: _searchCtrl,
                    decoration: const InputDecoration(hintText: 'جستجوی خدمت...', prefixIcon: Icon(Icons.search)),
                    onChanged: _search),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: DropdownButtonFormField<int?>(
                      key: ValueKey('pc-$_filterCategoryId-${_categories.length}'),
                      value: _categories.any((c) => c.id == _filterCategoryId) ? _filterCategoryId : null,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'دسته‌بندی', isDense: true),
                      items: [
                        const DropdownMenuItem<int?>(value: null, child: Text('همه دسته‌ها')),
                        ..._categories.map((c) => DropdownMenuItem<int?>(value: c.id, child: Text(c.name))),
                      ],
                      onChanged: _onCategoryFilterChanged,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<int?>(
                      key: ValueKey('pg-$_filterCategoryId-$_filterGroupId-${_groups.length}'),
                      value: _groups.any((g) => g.id == _filterGroupId) ? _filterGroupId : null,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'مجموعه', isDense: true),
                      items: [
                        const DropdownMenuItem<int?>(value: null, child: Text('همه مجموعه‌ها')),
                        ..._groups.map((g) => DropdownMenuItem<int?>(
                            value: g.id, child: Text(g.active ? g.name : '${g.name} (غیرفعال)'))),
                      ],
                      onChanged: _filterCategoryId == null
                          ? null
                          : (v) {
                              setState(() => _filterGroupId = v);
                              _applyFilter();
                            },
                    ),
                  ),
                ]),
                const SizedBox(height: 8),
                Row(children: [
                  Expanded(
                    child: DropdownButtonFormField<int?>(
                      key: ValueKey('pb-$_filterBrandId-${_brands.length}'),
                      value: _filterBrandId,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'برند', isDense: true),
                      items: [
                        const DropdownMenuItem(value: null, child: Text('همه برندها')),
                        ..._brands.map((b) => DropdownMenuItem(value: b.id, child: Text(b.name))),
                      ],
                      onChanged: _onBrandFilterChanged,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: DropdownButtonFormField<int?>(
                      key: ValueKey('pm-$_filterBrandId-$_filterModelId-${_models.length}'),
                      value: _models.any((m) => m.id == _filterModelId) ? _filterModelId : null,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'مدل', isDense: true),
                      items: [
                        const DropdownMenuItem(value: null, child: Text('همه مدل‌ها')),
                        ..._models.map((m) => DropdownMenuItem(value: m.id, child: Text(m.name))),
                      ],
                      onChanged: _filterBrandId == null
                          ? null
                          : (v) {
                              setState(() => _filterModelId = v);
                              _applyFilter();
                            },
                    ),
                  ),
                ]),
                if (_multiSelectMode) ...[
                  const SizedBox(height: 4),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text('${_multiSelected.length} مورد انتخاب شده',
                        style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                ],
                const SizedBox(height: 8),
                Expanded(
                  child: _results.isEmpty
                      ? const Center(child: Text('خدمتی یافت نشد'))
                      : ListView.builder(
                          controller: scrollController,
                          itemCount: _results.length,
                          itemBuilder: (context, i) {
                            final s = _results[i];
                            if (_multiSelectMode) {
                              return CheckboxListTile(
                                value: _multiSelected.containsKey(s.id),
                                onChanged: (v) => _toggleChecked(s, v),
                                title: Text(s.name),
                                subtitle: Text(_brandModelLabel(s)),
                                secondary: Text(CurrencyFormatter.formatPlain(s.price)),
                              );
                            }
                            return ListTile(
                              title: Text(s.name),
                              subtitle: Text(_brandModelLabel(s)),
                              trailing: Text(CurrencyFormatter.formatPlain(s.price)),
                              onTap: () => _select(s),
                            );
                          },
                        ),
                ),
                if (_multiSelectMode) ...[
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: _multiSelected.isEmpty ? null : _confirmMultiSelect,
                    child: const Text('تأیید و افزودن به فاکتور'),
                  ),
                ],
              ])
            : Column(mainAxisSize: MainAxisSize.min, children: [
                ListTile(
                  title: Text(_selected!.name),
                  subtitle: Text(_brandModelLabel(_selected!)),
                  trailing: TextButton(onPressed: () => setState(() => _selected = null), child: const Text('تغییر')),
                ),
                Row(children: [
                  Expanded(
                    child: TextField(controller: _qtyCtrl, decoration: const InputDecoration(labelText: 'تعداد'), keyboardType: TextInputType.number),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: TextField(controller: _priceCtrl, decoration: const InputDecoration(labelText: 'قیمت واحد (قابل ویرایش)'), keyboardType: TextInputType.number, inputFormatters: [ThousandsInputFormatter()]),
                  ),
                ]),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () {
                    final qty = int.tryParse(_qtyCtrl.text) ?? 1;
                    final price = double.tryParse(ThousandsInputFormatter.unformat(_priceCtrl.text)) ?? _selected!.price;
                    Navigator.pop(
                        context,
                        [
                          InvoiceCartLine(
                              itemType: InvoiceItemType.service,
                              serviceId: _selected!.id,
                              description: _selected!.name,
                              itemCode: _selected!.code,
                              quantity: qty,
                              unitPrice: price)
                        ]);
                  },
                  child: const Text('افزودن به فاکتور'),
                ),
              ]),
      ),
    );
  }
}

// ساختار قبلی کاملاً دست‌نخورده؛ فقط حالت انتخاب گروهی اضافه شد (همان
// الگوی _ServicePickerSheet بالا).
class _ProductPickerSheet extends StatefulWidget {
  const _ProductPickerSheet();
  @override
  State<_ProductPickerSheet> createState() => _ProductPickerSheetState();
}

class _ProductPickerSheetState extends State<_ProductPickerSheet> {
  final _repo = ProductRepository();
  final _searchCtrl = TextEditingController();
  List<Product> _results = [];
  Product? _selected;
  final _qtyCtrl = TextEditingController(text: '1');
  final _priceCtrl = TextEditingController();

  bool _multiSelectMode = false;
  final Set<int> _multiSelectedIds = {};

  @override
  void initState() {
    super.initState();
    _search('');
  }

  Future<void> _search(String q) async {
    final list = q.isEmpty ? await _repo.getAll() : await _repo.search(q);
    if (mounted) setState(() => _results = list);
  }

  void _select(Product p) {
    setState(() {
      _selected = p;
      _priceCtrl.text = p.sellPrice.toStringAsFixed(0);
    });
  }

  void _toggleMultiSelectMode() {
    setState(() {
      _multiSelectMode = !_multiSelectMode;
      _multiSelectedIds.clear();
    });
  }

  void _toggleChecked(int id, bool? checked) {
    setState(() {
      if (checked == true) {
        _multiSelectedIds.add(id);
      } else {
        _multiSelectedIds.remove(id);
      }
    });
  }

  void _confirmMultiSelect() {
    if (_multiSelectedIds.isEmpty) return;
    final chosen = _results.where((p) => _multiSelectedIds.contains(p.id)).toList();
    final lines = chosen
        .map((p) => InvoiceCartLine(
              itemType: InvoiceItemType.product,
              productId: p.id,
              description: p.name,
              itemCode: p.code,
              quantity: 1,
              unitPrice: p.sellPrice,
            ))
        .toList();
    Navigator.pop(context, lines);
  }

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      initialChildSize: 0.85,
      expand: false,
      builder: (context, scrollController) => Padding(
        padding: EdgeInsets.only(left: 16, right: 16, top: 16, bottom: MediaQuery.of(context).viewInsets.bottom + 16),
        child: _selected == null
            ? Column(children: [
                Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                  const Text('افزودن کالا', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  TextButton.icon(
                    icon: Icon(_multiSelectMode ? Icons.checklist : Icons.checklist_outlined, size: 18),
                    label: Text(_multiSelectMode ? 'لغو انتخاب گروهی' : 'انتخاب گروهی'),
                    onPressed: _toggleMultiSelectMode,
                  ),
                ]),
                const SizedBox(height: 4),
                TextField(
                    controller: _searchCtrl,
                    decoration: const InputDecoration(hintText: 'جستجوی کالا...', prefixIcon: Icon(Icons.search)),
                    onChanged: _search),
                if (_multiSelectMode) ...[
                  const SizedBox(height: 4),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: Text('${_multiSelectedIds.length} مورد انتخاب شده',
                        style: const TextStyle(fontSize: 12, color: Colors.grey)),
                  ),
                ],
                const SizedBox(height: 8),
                Expanded(
                  child: ListView.builder(
                    controller: scrollController,
                    itemCount: _results.length,
                    itemBuilder: (context, i) {
                      final p = _results[i];
                      if (_multiSelectMode) {
                        return CheckboxListTile(
                          value: _multiSelectedIds.contains(p.id),
                          onChanged: (v) => _toggleChecked(p.id!, v),
                          title: Text(p.name),
                          subtitle: Text('موجودی: ${p.stock}'),
                          secondary: Text(CurrencyFormatter.formatPlain(p.sellPrice)),
                        );
                      }
                      return ListTile(
                        title: Text(p.name),
                        subtitle: Text('موجودی: ${p.stock}'),
                        trailing: Text(CurrencyFormatter.formatPlain(p.sellPrice)),
                        onTap: () => _select(p),
                      );
                    },
                  ),
                ),
                if (_multiSelectMode) ...[
                  const SizedBox(height: 12),
                  ElevatedButton(
                    onPressed: _multiSelectedIds.isEmpty ? null : _confirmMultiSelect,
                    child: const Text('تأیید و افزودن به فاکتور'),
                  ),
                ],
              ])
            : Column(mainAxisSize: MainAxisSize.min, children: [
                ListTile(
                  title: Text(_selected!.name),
                  subtitle: Text('موجودی: ${_selected!.stock}'),
                  trailing: TextButton(onPressed: () => setState(() => _selected = null), child: const Text('تغییر')),
                ),
                Row(children: [
                  Expanded(
                    child: TextField(controller: _qtyCtrl, decoration: const InputDecoration(labelText: 'تعداد'), keyboardType: TextInputType.number),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: TextField(controller: _priceCtrl, decoration: const InputDecoration(labelText: 'قیمت واحد (قابل ویرایش)'), keyboardType: TextInputType.number, inputFormatters: [ThousandsInputFormatter()]),
                  ),
                ]),
                const SizedBox(height: 16),
                ElevatedButton(
                  onPressed: () {
                    final qty = int.tryParse(_qtyCtrl.text) ?? 1;
                    final price = double.tryParse(ThousandsInputFormatter.unformat(_priceCtrl.text)) ?? _selected!.sellPrice;
                    if (qty > _selected!.stock) {
                      ScaffoldMessenger.of(context)
                          .showSnackBar(SnackBar(content: Text('موجودی کافی نیست (موجودی: ${_selected!.stock})')));
                      return;
                    }
                    Navigator.pop(
                        context,
                        [
                          InvoiceCartLine(
                              itemType: InvoiceItemType.product,
                              productId: _selected!.id,
                              description: _selected!.name,
                              itemCode: _selected!.code,
                              quantity: qty,
                              unitPrice: price)
                        ]);
                  },
                  child: const Text('افزودن به فاکتور'),
                ),
              ]),
      ),
    );
  }
}
