import 'dart:math';
import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';
import '../models/invoice.dart';
import 'finance_invoice_posting.dart';
import 'invoice_payment_repository.dart';
import 'invoice_received.dart';
import 'settings_repository.dart';

class InvoiceRepository {
  final _db = DatabaseHelper.instance;
  final _settingsRepo = SettingsRepository();

  /// پیشوند سری پیش‌فاکتور. کاملاً جدا از پیشوندهای فاکتور اصلی، تا هیچ
  /// شماره‌ای از سری اصلی توسط پیش‌فاکتور مصرف نشود.
  static const String _draftPrefix = 'DRAFT';

  static final Random _random = Random();

  /// تولید شناسه‌ی پایدار یکتا برای Backup/Restore. ترکیب زمان با میکروثانیه و
  /// یک عدد تصادفی؛ برای هدف تشخیص یکتایی فاکتور روی یک دستگاه کاملاً کافی
  /// است و نیازی به پکیج خارجی ندارد.
  static String generateBackupUid() {
    final micros = DateTime.now().microsecondsSinceEpoch;
    final rnd = _random.nextInt(0x7FFFFFFF);
    return 'inv-${micros.toRadixString(36)}-${rnd.toRadixString(36)}';
  }

  /// شماره فاکتور با پیشوند انگلیسی نوع فاکتور، با ممیز جدا می‌شود.
  /// B = برق خودرو، M = مکانیک, J = جلوبندی، SL = فروش کالا, PR = خرید کالا
  String _prefixFor(InvoiceType type) {
    switch (type) {
      case InvoiceType.electrical:
       return 'B';
      case InvoiceType.mechanic:
       return 'M';
      case InvoiceType.suspension:
        return 'J';
      case InvoiceType.productSale:
        return 'SL';
      case InvoiceType.productPurchase:
        return 'PR';
    }
  }

  Future<String> getNextInvoiceNumber(InvoiceType type) async {
    final db = await _db.database;
    final settings = await _settingsRepo.getSettings();
    final prefix = _prefixFor(type);
    final rows = await db.query('invoices', where: 'invoice_number LIKE ?', whereArgs: ['$prefix/%']);
    int maxNum = settings.invoiceStartNumber - 1;
    for (final row in rows) {
      final numStr = (row['invoice_number'] as String).split('/').last;
      final n = int.tryParse(numStr);
      if (n != null && n > maxNum) maxNum = n;
    }
    return '$prefix/${maxNum + 1}';
  }

  /// شماره‌های آزادشده‌ی یک نوع فاکتور: شماره‌ی اصلیِ فاکتورهای باطل‌شده
  /// (مثلاً SL/125 از ردیفی که به SL/125~باطل-17 تغییر نام داده) که الان
  /// هیچ فاکتور فعال یا پیش‌فاکتوری از همان سری از آن استفاده نمی‌کند.
  /// نتیجه بدون تکرار و به ترتیب عددی صعودی است. فقط خواندن؛ چیزی تغییر
  /// نمی‌کند.
  Future<List<String>> getFreedNumbers(InvoiceType type) async {
    final db = await _db.database;
    final prefix = _prefixFor(type);
    final rows = await db.query('invoices',
        columns: ['invoice_number'], where: 'invoice_number LIKE ?', whereArgs: ['$prefix/%']);
    final used = <String>{};
    final freed = <String>{};
    for (final row in rows) {
      final number = row['invoice_number'] as String;
      final tilde = number.indexOf('~');
      if (tilde == -1) {
        used.add(number);
      } else {
        final original = number.substring(0, tilde);
        if (int.tryParse(original.split('/').last) != null) freed.add(original);
      }
    }
    final result = freed.where((n) => !used.contains(n)).toList();
    result.sort((a, b) => int.parse(a.split('/').last).compareTo(int.parse(b.split('/').last)));
    return result;
  }

  /// شماره‌ی سری پیش‌فاکتور (مثلاً DRAFT/1، DRAFT/2). کاملاً مستقل از سری
  /// فاکتورهای اصلی؛ هیچ عددی از سری اصلی را مصرف نمی‌کند.
  Future<String> getNextDraftNumber() async {
    final db = await _db.database;
    final rows = await db.query('invoices', where: 'invoice_number LIKE ?', whereArgs: ['$_draftPrefix/%']);
    int maxNum = 0;
    for (final row in rows) {
      final numStr = (row['invoice_number'] as String).split('/').last;
      final n = int.tryParse(numStr);
      if (n != null && n > maxNum) maxNum = n;
    }
    return '$_draftPrefix/${maxNum + 1}';
  }

  /// خواندن invoice_start_number مستقیماً از داخل یک تراکنش باز، بدون باز
  /// کردن اتصال جدید به دیتابیس. استفاده‌ی از SettingsRepository.getSettings()
  /// در این نقطه ممنوع است چون آن متد از db (نه از txn) کوئری می‌زند و در
  /// نتیجه، وقتی از داخل یک تراکنش صدا زده شود، باعث بن‌بست (deadlock) دائمی
  /// می‌شود.
  Future<int> _readInvoiceStartNumber(Transaction txn) async {
    final rows =
        await txn.query('settings', where: 'key = ?', whereArgs: ['invoice_start_number']);
    if (rows.isEmpty) return 1001; // همان مقدار پیش‌فرض AppSettings
    final value = rows.first['value'] as String?;
    return int.tryParse(value ?? '') ?? 1001;
  }

  /// اعمال اثر یک آیتم کالا روی موجودی (کاهش برای فروش/خدمات، افزایش برای
  /// خرید کالا) و ثبت آن در stock_movements. این دقیقاً همان منطقی است که
  /// قبلاً فقط داخل createInvoice بود؛ اکنون قابل استفاده‌ی مجدد در
  /// convertDraftToInvoice هم هست تا هیچ منطق موازی/متفاوتی اختراع نشود.
  Future<void> _applyStockEffect(
    Transaction txn, {
    required InvoiceItem item,
    required InvoiceType invoiceType,
    required int invoiceId,
  }) async {
    if (item.itemType != InvoiceItemType.product || item.productId == null) return;

    final rows = await txn.query('products', where: 'id = ?', whereArgs: [item.productId]);
    if (rows.isEmpty) throw StateError('کالا یافت نشد');
    final currentStock = rows.first['stock'] as int;
    // فروش کالا => کاهش موجودی / خرید کالا => افزایش موجودی
    final delta = invoiceType.isProductPurchase ? item.quantity : -item.quantity;
    final nextStock = currentStock + delta;
    if (nextStock < 0) {
      throw StateError('موجودی کافی برای «${item.description}» وجود ندارد (موجودی: $currentStock)');
    }
    await txn.update('products', {'stock': nextStock}, where: 'id = ?', whereArgs: [item.productId]);
    await txn.insert('stock_movements', {
      'product_id': item.productId,
      'type': delta >= 0 ? 'increase' : 'decrease',
      'quantity': item.quantity,
      'reason': 'invoice',
      'invoice_id': invoiceId,
      'created_at': DateTime.now().toIso8601String(),
    });
  }

  /// صدور فاکتور یا ثبت پیش‌فاکتور.
  ///
  /// هر فاکتور جدید یک backup_uid یکتا می‌گیرد (اگر ورودی خالی باشد). این
  /// شناسه هرگز تغییر نمی‌کند و در Backup/Restore برای تشخیص دقیق «همان
  /// فاکتور» استفاده می‌شود.
  ///
  /// وقتی [isDraft] برابر true باشد:
  /// - رکورد با is_draft = 1 ذخیره می‌شود.
  /// - هیچ اثری روی موجودی کالا یا stock_movements گذاشته نمی‌شود؛ این اثر
  ///   فقط هنگام تبدیل به فاکتور اصلی (convertDraftToInvoice) اعمال می‌شود.
  /// - هیچ اثر مالی هم ندارد؛ اثر روی حساب مالی هم فقط هنگام تبدیل ثبت می‌شود.
  ///
  /// وقتی [isDraft] برابر false باشد (پیش‌فرض)، رفتار دقیقاً مثل قبل است:
  /// قیمت هر ردیف فریز می‌شود و موجودی بلافاصله به‌روزرسانی می‌شود؛ سپس
  /// اثر مالی (حساب فروش کالا) در همین تراکنش ثبت می‌شود.
  ///
  /// [financePay]: تیک «پرداخت از حساب فروش کالا» (فقط برای فاکتور خرید
  /// معنا دارد). در ستون finance_pay ذخیره می‌شود تا هنگام تبدیل پیش‌فاکتور
  /// هم در دسترس باشد.
  Future<int> createInvoice({
    required Invoice invoice,
    required List<InvoiceItem> items,
    required List<SideCost> sideCosts,
    bool isDraft = false,
    bool financePay = false,
    double? receivedAmount,
    List<PaymentLine> paymentLines = const [],
  }) async {
    final db = await _db.database;
    return db.transaction((txn) async {
      final existing =
          await txn.query('invoices', where: 'invoice_number = ?', whereArgs: [invoice.invoiceNumber]);
      if (existing.isNotEmpty) throw StateError('شماره فاکتور تکراری است');

      final map = invoice.toMap()..remove('id');
      if (map['backup_uid'] == null || (map['backup_uid'] as String).isEmpty) {
        map['backup_uid'] = generateBackupUid();
      }
      map['finance_pay'] = financePay ? 1 : 0;
      final invoiceId = await txn.insert('invoices', map);

      for (final item in items) {
        await txn.insert('invoice_items', item.toMap()..remove('id')..['invoice_id'] = invoiceId);

        if (!isDraft) {
          await _applyStockEffect(txn, item: item, invoiceType: invoice.type, invoiceId: invoiceId);
        }
      }

      for (final cost in sideCosts) {
        await txn.insert('side_costs', cost.toMap()..remove('id')..['invoice_id'] = invoiceId);
      }

      if (paymentLines.isNotEmpty) {
        await InvoicePaymentRepository.saveLines(txn, invoiceId, paymentLines);
      }
      if (!isDraft) {
        await InvoiceReceived.apply(txn, invoiceId: invoiceId, received: receivedAmount);
        await InvoicePaymentRepository.createForIssuedInvoice(txn, invoiceId: invoiceId);
      }

      return invoiceId;
    });
  }

  /// تبدیل اتمیک یک پیش‌فاکتور به فاکتور اصلی.
  ///
  /// فقط رکوردی که is_draft = 1 است قابل تبدیل است (شرط داخل خود کوئری
  /// UPDATE اعمال می‌شود)، پس تبدیل دوباره‌ی یک فاکتور که قبلاً تبدیل شده
  /// امکان‌پذیر نیست. شماره‌ی جدید از سری اصلی (بر اساس [type]) گرفته
  /// می‌شود؛ سپس همان منطق موجودی که در createInvoice استفاده می‌شود
  /// (_applyStockEffect) برای اولین و تنها بار روی آیتم‌های این فاکتور
  /// اجرا می‌شود و بعد اثر مالی (حساب فروش کالا) ثبت می‌شود. تمام این
  /// مراحل در یک تراکنش هستند: یا همه انجام می‌شوند یا هیچ‌کدام.
  ///
  /// backup_uid رکورد تغییر نمی‌کند؛ همان شناسه‌ی پایدار از پیش‌فاکتور به
  /// فاکتور اصلی منتقل می‌شود.
  ///
  /// نکته‌ی فنی مهم: تمام خواندن‌ها/نوشتن‌ها اینجا باید از طریق همان txn
  /// انجام شوند، نه از طریق متدهایی مثل SettingsRepository.getSettings()
  /// که مستقل یک اتصال دیتابیس جدید باز می‌کنند — چون این کار وسط یک
  /// تراکنش باز، باعث بن‌بست (deadlock) دائمی می‌شود.
  ///
  /// در صورت موفقیت، شماره‌ی نهایی فاکتور را برمی‌گرداند.
  /// در صورتی که رکورد پیش‌فاکتور نباشد یا قبلاً تبدیل شده باشد، استثنا
  /// پرتاب می‌شود.
    Future<String> convertDraftToInvoice(int invoiceId, {double? receivedAmount}) async {
    final db = await _db.database;
    return db.transaction((txn) async {
      final rows = await txn.query('invoices', where: 'id = ?', whereArgs: [invoiceId]);
      if (rows.isEmpty) throw StateError('فاکتور یافت نشد');
      final invoice = Invoice.fromMap(rows.first);

      if (invoice.isDraft != 1) {
        throw StateError('این رکورد پیش‌فاکتور نیست یا قبلاً به فاکتور اصلی تبدیل شده است');
      }

      final startNumber = await _readInvoiceStartNumber(txn);
      final prefix = _prefixFor(invoice.type);
      final numberRows =
          await txn.query('invoices', where: 'invoice_number LIKE ?', whereArgs: ['$prefix/%']);
      int maxNum = startNumber - 1;
      for (final row in numberRows) {
        final numStr = (row['invoice_number'] as String).split('/').last;
        final n = int.tryParse(numStr);
        if (n != null && n > maxNum) maxNum = n;
      }
      final newNumber = '$prefix/${maxNum + 1}';

      final updated = await txn.update(
        'invoices',
        {'invoice_number': newNumber, 'is_draft': 0},
        where: 'id = ? AND is_draft = 1',
        whereArgs: [invoiceId],
      );
      if (updated == 0) {
        throw StateError('این پیش‌فاکتور توسط عملیات دیگری قبلاً تبدیل شده است');
      }

      final itemRows = await txn.query('invoice_items', where: 'invoice_id = ?', whereArgs: [invoiceId]);
      final items = itemRows.map((r) => InvoiceItem.fromMap(r)).toList();
      for (final item in items) {
        await _applyStockEffect(txn, item: item, invoiceType: invoice.type, invoiceId: invoiceId);
      }

      await InvoiceReceived.apply(txn, invoiceId: invoiceId, received: receivedAmount);
      await InvoicePaymentRepository.createForIssuedInvoice(txn, invoiceId: invoiceId);

      return newNumber;
    });
  }

  /// ویرایش کامل یک پیش‌فاکتور: فیلدهای اصلی فاکتور (شامل مشتری و خودرو)
  /// به‌روزرسانی می‌شوند و اقلام/هزینه‌های جانبی قبلی حذف و با لیست جدید
  /// جایگزین می‌شوند.
  ///
  /// فقط روی رکوردی با is_draft = 1 عمل می‌کند. اگر رکورد پیش‌فاکتور نباشد
  /// (یعنی قبلاً به فاکتور اصلی تبدیل شده)، استثنا پرتاب می‌شود و هیچ
  /// تغییری اعمال نمی‌شود. هیچ اثری روی موجودی کالا یا stock_movements
  /// ندارد. شماره‌ی پیش‌فاکتور و backup_uid آن با ویرایش تغییر نمی‌کنند.
  /// اگر [financePay] داده شود، ستون finance_pay هم به‌روز می‌شود.
  Future<void> updateDraftInvoice({
    required int invoiceId,
    required Invoice invoice,
    required List<InvoiceItem> items,
    required List<SideCost> sideCosts,
        bool? financePay,
    List<PaymentLine>? paymentLines,
  }) async {
    final db = await _db.database;
    await db.transaction((txn) async {
      final rows = await txn.query('invoices', where: 'id = ?', whereArgs: [invoiceId]);
      if (rows.isEmpty) throw StateError('فاکتور یافت نشد');
      final current = Invoice.fromMap(rows.first);
      if (current.isDraft != 1) {
        throw StateError('فقط پیش‌فاکتور قابل ویرایش است؛ این فاکتور قبلاً به فاکتور اصلی تبدیل شده است');
      }

      final map = invoice.toMap()
        ..remove('id')
        ..['is_draft'] = 1
        ..['invoice_number'] = current.invoiceNumber // شماره‌ی پیش‌فاکتور با ویرایش تغییر نمی‌کند
        ..['backup_uid'] = current.backupUid; // شناسه‌ی پایدار هرگز تغییر نمی‌کند
      if (financePay != null) map['finance_pay'] = financePay ? 1 : 0;
      await txn.update('invoices', map, where: 'id = ?', whereArgs: [invoiceId]);

      await txn.delete('invoice_items', where: 'invoice_id = ?', whereArgs: [invoiceId]);
      for (final item in items) {
      if (paymentLines != null) {
        await InvoicePaymentRepository.saveLines(txn, invoiceId, paymentLines);
              }
        await txn.insert('invoice_items', item.toMap()..remove('id')..['invoice_id'] = invoiceId);
      }

      await txn.delete('side_costs', where: 'invoice_id = ?', whereArgs: [invoiceId]);
      for (final cost in sideCosts) {
        await txn.insert('side_costs', cost.toMap()..remove('id')..['invoice_id'] = invoiceId);
      }
    });
  }

  /// مقدار ستون finance_pay (تیک پرداخت از حساب فروش کالا) یک فاکتور.
  /// برای پر کردن اولیه‌ی صفحه‌ی ویرایش پیش‌فاکتور استفاده می‌شود.
  Future<bool> getFinancePay(int invoiceId) async {
    final db = await _db.database;
    final rows = await db.query('invoices',
        columns: ['finance_pay'], where: 'id = ?', whereArgs: [invoiceId], limit: 1);
    if (rows.isEmpty) return false;
    return (rows.first['finance_pay'] as int? ?? 0) == 1;
  }

  Future<Invoice?> getById(int id) async {
    final db = await _db.database;
    final rows = await db.query('invoices', where: 'id = ?', whereArgs: [id]);
    return rows.isEmpty ? null : Invoice.fromMap(rows.first);
  }

  /// همه‌ی فاکتورهای یک مشتری خاص، بر اساس شناسه‌ی واقعی مشتری (نه نام).
  /// جدیدترین فاکتور اول نمایش داده می‌شود.
  Future<List<Invoice>> getByCustomerId(int customerId) async {
    final db = await _db.database;
    final rows = await db.query('invoices',
        where: 'customer_id = ? AND is_deleted = 0',
        whereArgs: [customerId],
        orderBy: 'issue_date DESC');
    return rows.map((r) => Invoice.fromMap(r)).toList();
  }

  /// همه‌ی فاکتورهای یک خودرو خاص (فقط فاکتورهای اصلی، نه پیش‌فاکتور)،
  /// جدیدترین اول.
  Future<List<Invoice>> getByVehicleId(int vehicleId) async {
    final db = await _db.database;
    final rows = await db.query('invoices',
        where: 'vehicle_id = ? AND is_deleted = 0 AND is_draft = 0',
        whereArgs: [vehicleId],
        orderBy: 'issue_date DESC');
    return rows.map((r) => Invoice.fromMap(r)).toList();
  }

  Future<List<InvoiceItem>> getItems(int invoiceId) async {
    final db = await _db.database;
    final rows = await db.query('invoice_items', where: 'invoice_id = ?', whereArgs: [invoiceId]);
    return rows.map((r) => InvoiceItem.fromMap(r)).toList();
  }

  Future<List<SideCost>> getSideCosts(int invoiceId) async {
    final db = await _db.database;
    final rows = await db.query('side_costs', where: 'invoice_id = ?', whereArgs: [invoiceId]);
    return rows.map((r) => SideCost.fromMap(r)).toList();
  }

  /// [onlyDrafts]: وقتی true باشد فقط پیش‌فاکتورها (is_draft = 1) برگردانده
  /// می‌شوند. وقتی مشخص نشود یا false باشد، رفتار دقیقاً مثل قبل است: فقط
  /// فاکتورهای اصلی (is_draft = 0) برگردانده می‌شوند و هیچ فراخوانی موجود
  /// (بدون این پارامتر) تغییر رفتار نمی‌دهد.
  Future<List<Invoice>> getAll({
    InvoiceType? typeFilter,
    bool onlySales = false,
    bool onlyPurchases = false,
    bool onlyDrafts = false,
  }) async {
    final db = await _db.database;
    String where = 'is_deleted = 0';
    List<Object?> args = [];
    if (onlyDrafts) {
      where += ' AND is_draft = 1';
    } else {
      where += ' AND is_draft = 0';
    }
    if (typeFilter != null) {
      where += ' AND type = ?';
      args.add(typeFilter.dbValue);
    } else if (onlySales) {
      where += ' AND type != ?';
      args.add(InvoiceType.productPurchase.dbValue);
    } else if (onlyPurchases) {
      where += ' AND type = ?';
      args.add(InvoiceType.productPurchase.dbValue);
    }
    final rows =
        await db.query('invoices', where: where, whereArgs: args, orderBy: 'issue_date DESC, id DESC');
    return rows.map((r) => Invoice.fromMap(r)).toList();
  }

  Future<List<Invoice>> getByCustomer(int customerId) async {
    final db = await _db.database;
    final rows = await db.query('invoices',
        where: 'customer_id = ? AND is_deleted = 0', whereArgs: [customerId], orderBy: 'issue_date DESC');
    return rows.map((r) => Invoice.fromMap(r)).toList();
  }

  Future<List<Invoice>> getRecent({int limit = 5}) async {
    final db = await _db.database;
    final rows =
        await db.query('invoices', where: 'is_deleted = 0', orderBy: 'issue_date DESC, id DESC', limit: limit);
    return rows.map((r) => Invoice.fromMap(r)).toList();
  }

  Future<List<Map<String, dynamic>>> searchWithDetails(String q) async {
    final db = await _db.database;
    final like = '%$q%';
    return db.rawQuery('''
      SELECT i.*, c.name as customer_name
      FROM invoices i
      LEFT JOIN customers c ON c.id = i.customer_id
      WHERE i.is_deleted = 0 AND (i.invoice_number LIKE ? OR c.name LIKE ?)
      ORDER BY i.issue_date DESC
    ''', [like, like]);
  }

  // ----------------- گزارش‌ها -----------------
  Future<double> getTotalSales(String fromIso, String toIso) async {
    final db = await _db.database;
    final r = await db.rawQuery(
        "SELECT SUM(final_amount) t FROM invoices WHERE is_deleted = 0 AND type != 'productPurchase' AND issue_date BETWEEN ? AND ?",
        [fromIso, toIso]);
    final v = r.first['t'];
    return v == null ? 0.0 : (v as num).toDouble();
  }

  Future<int> countInvoices(String fromIso, String toIso) async {
    final db = await _db.database;
    final r = await db.rawQuery(
        'SELECT COUNT(*) c FROM invoices WHERE is_deleted = 0 AND issue_date BETWEEN ? AND ?',
        [fromIso, toIso]);
    return Sqflite.firstIntValue(r) ?? 0;
  }
}
