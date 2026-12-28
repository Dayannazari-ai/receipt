import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:sqflite/sqflite.dart';
import '../database/database_helper.dart';
import '../models/app_settings.dart';
import '../models/backup_models.dart';
import '../models/invoice_layout_settings.dart';
import '../repositories/finance_repository.dart';
import '../repositories/invoice_repository.dart';
import '../repositories/service_group_repository.dart';
import 'invoice_layout_storage.dart';
import 'service_expense_backup.dart';
import '../repositories/invoice_payment_backup.dart';
import 'invoice_signature_backup.dart';

/// نگاشت شناسه‌ی قدیمی (داخل فایل Backup) به شناسه‌ی جدید/موجود در دیتابیس
/// مقصد، برای برندها و مدل‌های خودرو.
class _RefMaps {
  final Map<int, int> brands = {};
  final Map<int, int> models = {};
}

/// سرویس پشتیبان‌گیری و بازیابی تفکیکی.
///
/// هر بخش (مشتریان، محصولات، خدمات، فاکتورها، تنظیمات) به‌صورت مستقل
/// Export/Import می‌شود و «کامل» همه را یکجا دارد. فرمت فایل JSON است؛
/// پسوند فقط برای تشخیص سریع نوع است، تشخیص واقعی همیشه از فیلد
/// backupType داخل خود فایل خوانده می‌شود.
///
/// دو حالت Restore وجود دارد:
/// - merge: افزودن به اطلاعات فعلی، با تشخیص رکورد تکراری بر اساس کلید
///   منطقی هر نوع (نه فقط id)، و Mapping شناسه‌های قدیمی به جدید تا روابط
///   (برند→مدل، مشتری→خودرو→فاکتور→ردیف) بعد از Import صحیح بمانند.
/// - replace: حذف اطلاعات فعلی همان بخش و جایگزینی کامل با Backup. در این
///   حالت شناسه‌های اصلی رکوردها حفظ می‌شوند تا ارجاع‌های موجود (اقلام
///   فاکتور، حرکت‌های موجودی و ...) سالم بمانند، و بررسی کلید خارجی تا
///   پایان تراکنش به تعویق می‌افتد.
///
/// تنظیمات (نوع settings): مقدار تنظیمات، قالب فاکتور و عکس مهر بازنویسی
/// می‌شوند و شماره کارت/شبایی که قبلاً نیست اضافه می‌شود؛ هیچ داده‌ی دیگری
/// تغییر نمی‌کند. رمز عبور برنامه هرگز جزو Backup نیست (فقط کلیدهای
/// شناخته‌شده‌ی AppSettings ذخیره می‌شوند).
///
/// حساب مالی فروش کالا (finance_accounts / finance_transactions) فقط در
/// Backup «کامل» می‌آید. Backupهای قدیمی‌تر این بخش را ندارند؛ بازیابی آن‌ها
/// دفتر مالی فعلی را دست نمی‌زند.
class BackupService {
  final _db = DatabaseHelper.instance;
  Map<int, int> _lastInvoiceIdMap = {};

  // ==================== Export ====================

  String _fileNameFor(BackupType type) {
    String two(int n) => n.toString().padLeft(2, '0');
    final now = DateTime.now();
    final date = '${now.year.toString().padLeft(4, '0')}-${two(now.month)}-${two(now.day)}';
    final time = '${two(now.hour)}-${two(now.minute)}-${two(now.second)}';
    final prefix = {
      BackupType.customers: 'Customers',
      BackupType.products: 'Products',
      BackupType.services: 'Services',
      BackupType.invoices: 'Invoices',
      BackupType.settings: 'Settings',
      BackupType.full: 'Full',
    }[type]!;
    return '${prefix}_${date}_$time.${type.fileExtension}';
  }

  Future<File> _writeEnvelopeToFile(BackupEnvelope envelope, String fileName) async {
    final dir = await getApplicationDocumentsDirectory();
    final file = File('${dir.path}/$fileName');
    await file.writeAsString(jsonEncode(envelope.toJson()));
    return file;
  }

  Future<List<Map<String, Object?>>> _queryByIds(DatabaseExecutor db, String table, Set<int> ids) async {
    if (ids.isEmpty) return [];
    final list = ids.toList();
    final out = <Map<String, Object?>>[];
    for (var i = 0; i < list.length; i += 500) {
      final end = i + 500 > list.length ? list.length : i + 500;
      final chunk = list.sublist(i, end);
      final placeholders = List.filled(chunk.length, '?').join(',');
      out.addAll(await db.query(table, where: 'id IN ($placeholders)', whereArgs: chunk));
    }
    return out;
  }

  /// برندها و مدل‌هایی که توسط رکوردهای داده‌شده (خودرو یا خدمت) ارجاع
  /// شده‌اند، تا در Restore روی دستگاه دیگر بتوان رابطه را با نام بازسازی کرد.
  Future<Map<String, List<Map<String, Object?>>>> _referencedBrandsAndModels(
      DatabaseExecutor db, Iterable<Map<String, Object?>> rows) async {
    final brandIds = <int>{};
    final modelIds = <int>{};
    for (final r in rows) {
      final b = r['brand_id'];
      final m = r['model_id'];
      if (b is int) brandIds.add(b);
      if (m is int) modelIds.add(m);
    }
    final models = await _queryByIds(db, 'vehicle_models', modelIds);
    for (final m in models) {
      final b = m['brand_id'];
      if (b is int) brandIds.add(b);
    }
    final brands = await _queryByIds(db, 'vehicle_brands', brandIds);
    return {'vehicle_brands': brands, 'vehicle_models': models};
  }

  /// فقط کلیدهای شناخته‌شده‌ی AppSettings (بدون مسیر عکس مهر). هر کلید دیگری
  /// که در جدول settings باشد (مثلاً مربوط به رمز عبور) عمداً ذخیره نمی‌شود.
  Future<Map<String, String>> _readAppSettingsMap(DatabaseExecutor db) async {
    final allowed = AppSettings().toKeyValueMap().keys.toSet()..remove('stamp_image_path');
    final rows = await db.query('settings');
    final map = <String, String>{};
    for (final r in rows) {
      final k = r['key'] as String;
      if (allowed.contains(k)) map[k] = (r['value'] as String?) ?? '';
    }
    return map;
  }

  /// محتوای فایل عکس مهر/امضا (در صورت وجود) به‌صورت base64، تا روی دستگاه
  /// دیگر هم قابل بازیابی باشد.
  Future<Map<String, String>?> _readStampImage(DatabaseExecutor db) async {
    try {
      final rows = await db.query('settings', where: 'key = ?', whereArgs: ['stamp_image_path'], limit: 1);
      if (rows.isEmpty) return null;
      final path = (rows.first['value'] as String?)?.trim() ?? '';
      if (path.isEmpty) return null;
      final file = File(path);
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      return {'fileName': p.basename(path), 'base64': base64Encode(bytes)};
    } catch (_) {
      return null;
    }
  }

  /// داده‌های بخش «تنظیمات»: مقادیر تنظیمات، حساب‌های پرداخت، قالب فاکتور
  /// (که در shared_preferences است) و عکس مهر.
  Future<Map<String, dynamic>> _collectSettingsData(DatabaseExecutor db) async {
    final data = <String, dynamic>{};
    data['app_settings'] = await _readAppSettingsMap(db);
    data['payment_accounts'] = await db.query('payment_accounts');
    final layout = await InvoiceLayoutStorage.load();
    data['invoice_layout'] = layout.toJson();
    final stamp = await _readStampImage(db);
    if (stamp != null) data['stamp_image'] = stamp;
    return data;
  }

  Map<String, int> _settingsCounts(Map<String, dynamic> d) => {
        'app_settings': (d['app_settings'] as Map).length,
        'payment_accounts': (d['payment_accounts'] as List).length,
        'invoice_layout': d['invoice_layout'] == null ? 0 : 1,
        'stamp_image': d.containsKey('stamp_image') ? 1 : 0,
      };

  /// بکاپ مشتریان، به‌همراه خودروهای وابسته به آن‌ها (طبق رابطه‌ی
  /// مشتری←چند خودرو) و برند/مدل‌هایی که این خودروها به آن‌ها اشاره می‌کنند.
  Future<File> exportCustomers() async {
    final db = await _db.database;
    final customers = await db.query('customers');
    final vehicles = await db.query('vehicles');
    final refs = await _referencedBrandsAndModels(db, vehicles);

    final envelope = BackupEnvelope(
      backupType: BackupType.customers,
      appDbVersion: DatabaseHelper.dbVersion,
      recordCounts: {
        'customers': customers.length,
        'vehicles': vehicles.length,
        'vehicle_brands': refs['vehicle_brands']!.length,
        'vehicle_models': refs['vehicle_models']!.length,
      },
      data: {
        'customers': customers,
        'vehicles': vehicles,
        'vehicle_brands': refs['vehicle_brands'],
        'vehicle_models': refs['vehicle_models'],
      },
    );
    return _writeEnvelopeToFile(envelope, _fileNameFor(BackupType.customers));
  }

  /// بکاپ محصولات. طبق تصمیم قطعی: stock_movements همراه نمی‌شود؛ فقط
  /// موجودی فعلی (stock) و اطلاعات اصلی محصول.
  Future<File> exportProducts() async {
    final db = await _db.database;
    final products = await db.query('products');

    final envelope = BackupEnvelope(
      backupType: BackupType.products,
      appDbVersion: DatabaseHelper.dbVersion,
      recordCounts: {'products': products.length},
      data: {'products': products},
    );
    return _writeEnvelopeToFile(envelope, _fileNameFor(BackupType.products));
  }

  /// بکاپ خدمات، به‌همراه دسته‌بندی‌ها، مجموعه‌ها، سوابق قیمت و برند/مدل‌های ارجاع‌شده.
  Future<File> exportServices() async {
    final db = await _db.database;
    final services = await db.query('services');
    final categories = await db.query('service_categories');
    final groups = await db.query('service_groups');
    final priceHistory = await db.query('service_price_history');
    final refs = await _referencedBrandsAndModels(db, services);

    final envelope = BackupEnvelope(
      backupType: BackupType.services,
      appDbVersion: DatabaseHelper.dbVersion,
      recordCounts: {
        'services': services.length,
        'service_categories': categories.length,
        'service_groups': groups.length,
        'service_price_history': priceHistory.length,
        'vehicle_brands': refs['vehicle_brands']!.length,
        'vehicle_models': refs['vehicle_models']!.length,
      },
      data: {
        'services': services,
        'service_categories': categories,
        'service_groups': groups,
        'service_price_history': priceHistory,
        'vehicle_brands': refs['vehicle_brands'],
        'vehicle_models': refs['vehicle_models'],
      },
    );
    return _writeEnvelopeToFile(envelope, _fileNameFor(BackupType.services));
  }

  /// بکاپ فاکتورها = invoices + invoice_items + side_costs، به‌همراه یک کپی
  /// حداقلی از مشتریان/خودروهای مرتبط (و برند/مدل آن خودروها) تا در Restore
  /// بتوان رابطه را بازسازی کرد. هزینه‌های جانبی بخش مستقل ندارند.
  Future<File> exportInvoices() async {
    final db = await _db.database;
    final invoices = await db.query('invoices');
    final items = await db.query('invoice_items');
    final sideCosts = await db.query('side_costs');

    final customerIds = invoices.map((i) => i['customer_id']).whereType<int>().toSet();
    final vehicleIds = invoices.map((i) => i['vehicle_id']).whereType<int>().toSet();

    final relatedCustomers = await _queryByIds(db, 'customers', customerIds);
    final relatedVehicles = await _queryByIds(db, 'vehicles', vehicleIds);
    final refs = await _referencedBrandsAndModels(db, relatedVehicles);

    final envelope = BackupEnvelope(
      backupType: BackupType.invoices,
      appDbVersion: DatabaseHelper.dbVersion,
      recordCounts: {
        'invoices': invoices.length,
        'invoice_items': items.length,
        'side_costs': sideCosts.length,
      },
      data: {
        'invoices': invoices,
        'invoice_items': items,
        'side_costs': sideCosts,
        'related_customers': relatedCustomers,
        'related_vehicles': relatedVehicles,
        'vehicle_brands': refs['vehicle_brands'],
        'vehicle_models': refs['vehicle_models'],
      },
    );
    final invoicePayments = await db.query('invoice_payments');
    envelope.data['invoice_payments'] = invoicePayments;
    envelope.recordCounts['invoice_payments'] = invoicePayments.length;
     await addSignaturesToBackup(db, envelope.data, envelope.recordCounts);
    return _writeEnvelopeToFile(envelope, _fileNameFor(BackupType.invoices));
  }

  /// بکاپ مستقل تنظیمات.
  Future<File> exportSettings() async {
    final db = await _db.database;
    final data = await _collectSettingsData(db);
    final envelope = BackupEnvelope(
      backupType: BackupType.settings,
      appDbVersion: DatabaseHelper.dbVersion,
      recordCounts: _settingsCounts(data),
      data: data,
    );
    return _writeEnvelopeToFile(envelope, _fileNameFor(BackupType.settings));
  }

  /// بکاپ کامل: همه‌ی بخش‌های بالا + همه‌ی برندها و مدل‌ها + تنظیمات +
  /// حساب مالی فروش کالا و تراکنش‌های آن.
  Future<BackupEnvelope> _buildFullEnvelope() async {
    final db = await _db.database;
    final customers = await db.query('customers');
    final vehicles = await db.query('vehicles');
    final brands = await db.query('vehicle_brands');
    final models = await db.query('vehicle_models');
    final products = await db.query('products');
    final services = await db.query('services');
    final categories = await db.query('service_categories');
    final serviceGroups = await db.query('service_groups');
    final priceHistory = await db.query('service_price_history');
    final invoices = await db.query('invoices');
    final items = await db.query('invoice_items');
    final sideCosts = await db.query('side_costs');
    final financeAccounts = await db.query('finance_accounts');
    final financeTx = await db.query('finance_transactions');
    final financeCheques = await db.query('finance_cheques');
    final settingsData = await _collectSettingsData(db);

    final counts = <String, int>{
      'customers': customers.length,
      'vehicles': vehicles.length,
      'vehicle_brands': brands.length,
      'vehicle_models': models.length,
      'products': products.length,
      'services': services.length,
      'service_categories': categories.length,
      'service_groups': serviceGroups.length,
      'service_price_history': priceHistory.length,
      'invoices': invoices.length,
      'invoice_items': items.length,
      'side_costs': sideCosts.length,
      'finance_accounts': financeAccounts.length,
      'finance_transactions': financeTx.length,
      'finance_cheques': financeCheques.length,
    }..addAll(_settingsCounts(settingsData));

    final data = <String, dynamic>{
      'customers': customers,
      'vehicles': vehicles,
      'vehicle_brands': brands,
      'vehicle_models': models,
      'products': products,
      'services': services,
      'service_categories': categories,
      'service_groups': serviceGroups,
      'service_price_history': priceHistory,
      'invoices': invoices,
      'invoice_items': items,
      'side_costs': sideCosts,
      'finance_accounts': financeAccounts,
      'finance_transactions': financeTx,
      'finance_cheques': financeCheques,
    }..addAll(settingsData);
    final serviceExpenses = await db.query('service_expenses');
    data['service_expenses'] = serviceExpenses;
    counts['service_expenses'] = serviceExpenses.length;
    final invoicePayments = await db.query('invoice_payments');
    data['invoice_payments'] = invoicePayments;
    counts['invoice_payments'] = invoicePayments.length;
    await addSignaturesToBackup(db, data, counts);

    final envelope = BackupEnvelope(
      backupType: BackupType.full,
      appDbVersion: DatabaseHelper.dbVersion,
      recordCounts: counts,
      data: data,
    );
    return envelope;
  }

  Future<File> exportFull() async {
    final envelope = await _buildFullEnvelope();
    return _writeEnvelopeToFile(envelope, _fileNameFor(BackupType.full));
  }

  Future<File> exportByType(BackupType type) {
    switch (type) {
      case BackupType.customers:
        return exportCustomers();
      case BackupType.products:
        return exportProducts();
      case BackupType.services:
        return exportServices();
      case BackupType.invoices:
        return exportInvoices();
      case BackupType.settings:
        return exportSettings();
      case BackupType.full:
        return exportFull();
    }
  }

  Future<void> shareBackup(File backupFile) async {
    await Share.shareXFiles([XFile(backupFile.path)], text: 'فایل پشتیبان اطلاعات');
  }

  Future<void> copyFileTo(File source, String destinationPath) async {
    await source.copy(destinationPath);
  }

  // ==================== خواندن و تشخیص نوع فایل Backup ====================

  Future<BackupEnvelope> readBackupFile(String path) async {
    final file = File(path);
    if (!await file.exists()) throw StateError('فایل یافت نشد');
    final content = await file.readAsString();
    dynamic decoded;
    try {
      decoded = jsonDecode(content);
    } on FormatException {
      throw StateError('فایل Backup خراب است یا قالب آن معتبر نیست');
    }
    if (decoded is! Map<String, dynamic>) {
      throw StateError('فایل Backup معتبر نیست');
    }
    final typeKey = decoded['backupType']?.toString();
    if (typeKey == null || !BackupType.values.any((t) => t.key == typeKey)) {
      throw StateError('نوع Backup در فایل مشخص نیست');
    }
    if (decoded['data'] is! Map) {
      throw StateError('محتوای Backup خراب است');
    }
    return BackupEnvelope.fromJson(decoded);
  }

  // ==================== توابع کمکی مشترک Import ====================

  /// تبدیل ایمن یک مقدار به int یا null (برای عبور دادن id از JSON که ممکن
  /// است به‌صورت num دیکد شده باشد).
  int? _asIntOrNull(dynamic v) => v == null ? null : (v as num).toInt();

  List<dynamic> _list(Map<String, dynamic> data, String key) => data[key] as List<dynamic>? ?? [];

  /// یک مجموعه‌ی خدمات از فایل Backup؛ name_key همیشه از روی نام و با نرمال‌سازی
  /// فعلی برنامه دوباره ساخته می‌شود تا با یکتایی (category_id, name_key) بخواند.
  Map<String, dynamic> _groupMap(dynamic raw) {
    final g = Map<String, dynamic>.from(raw as Map);
    final name = (g['name'] as String?)?.trim() ?? '';
    g['name_key'] = ServiceGroupRepository.nameKey(name);
    return g;
  }

  /// insert یک رکورد خام (Map از فایل Backup) در یک جدول و اعمال Mapping روی
  /// ستون‌های ارجاعی مشخص‌شده. اگر [keepId] درست باشد، شناسه‌ی اصلی رکورد
  /// حفظ می‌شود (فقط در Replace، بعد از خالی شدن جدول)؛ وگرنه شناسه‌ی جدید
  /// توسط SQLite ساخته می‌شود.
  Future<int> _insertRaw(
    Transaction txn,
    String table,
    Map<String, dynamic> raw, {
    Map<String, Map<int, int>> fkMappings = const {},
    bool keepId = false,
  }) async {
    final map = Map<String, dynamic>.from(raw);
    if (!keepId) map.remove('id');
    fkMappings.forEach((column, mapping) {
      final oldVal = _asIntOrNull(map[column]);
      if (oldVal != null && mapping.containsKey(oldVal)) {
        map[column] = mapping[oldVal];
      }
    });
    return txn.insert(table, map);
  }

  // ==================== Merge: برندها و مدل‌ها ====================

  /// کلید تشخیص برند: نام. کلید تشخیص مدل: نام داخل همان برند (بعد از
  /// Mapping). اگر برند موجود حذف منطقی شده ولی در Backup فعال است، دوباره
  /// فعال می‌شود تا خودروها/خدماتِ واردشده به برند مخفی وصل نشوند.
  Future<_RefMaps> _mergeBrandsAndModels(
    Transaction txn,
    List<dynamic> rawBrands,
    List<dynamic> rawModels,
    RestoreReport report,
  ) async {
    final maps = _RefMaps();

    for (final rawB in rawBrands) {
      final b = Map<String, dynamic>.from(rawB as Map);
      final oldId = _asIntOrNull(b['id']);
      final name = (b['name'] as String?)?.trim() ?? '';
      if (name.isEmpty) continue;

      final rows = await txn.query('vehicle_brands',
          where: 'TRIM(name) = ?', whereArgs: [name], orderBy: 'is_deleted ASC', limit: 1);
      if (rows.isNotEmpty) {
        final existing = rows.first;
        final existingId = existing['id'] as int;
        final backupDeleted = (_asIntOrNull(b['is_deleted']) ?? 0) == 1;
        if ((existing['is_deleted'] as int? ?? 0) == 1 && !backupDeleted) {
          await txn.update('vehicle_brands', {'is_deleted': 0}, where: 'id = ?', whereArgs: [existingId]);
        }
        if (oldId != null) maps.brands[oldId] = existingId;
        report.brandsMatched++;
      } else {
        final newId = await _insertRaw(txn, 'vehicle_brands', b);
        if (oldId != null) maps.brands[oldId] = newId;
        report.brandsAdded++;
      }
    }

    for (final rawM in rawModels) {
      final m = Map<String, dynamic>.from(rawM as Map);
      final oldId = _asIntOrNull(m['id']);
      final oldBrandId = _asIntOrNull(m['brand_id']);
      final newBrandId = oldBrandId != null ? maps.brands[oldBrandId] : null;
      final name = (m['name'] as String?)?.trim() ?? '';
      if (newBrandId == null || name.isEmpty) {
        report.notes.add('یک مدل خودرو به دلیل نبود برند متناظر نادیده گرفته شد.');
        continue;
      }
      final rows = await txn.query('vehicle_models',
          where: 'brand_id = ? AND TRIM(name) = ?', whereArgs: [newBrandId, name], limit: 1);
      if (rows.isNotEmpty) {
        if (oldId != null) maps.models[oldId] = rows.first['id'] as int;
        report.modelsMatched++;
      } else {
        final newId = await _insertRaw(txn, 'vehicle_models', m, fkMappings: {'brand_id': maps.brands});
        if (oldId != null) maps.models[oldId] = newId;
        report.modelsAdded++;
      }
    }

    return maps;
  }

  // ==================== Merge: مشتریان + خودروها ====================

  /// پیدا کردن خودروی معادل در دیتابیس مقصد. کلید تشخیص: مشتری مقصد + برند
  /// + مدل (بعد از Mapping) + پلاک قدیمی (برای داده‌های قبلی) + توضیحات.
  Future<int?> _findMatchingVehicleId(
      DatabaseExecutor txn, int customerId, Map<String, dynamic> v, _RefMaps refMaps) async {
    final rawBrand = _asIntOrNull(v['brand_id']);
    final rawModel = _asIntOrNull(v['model_id']);
    final brandId = rawBrand == null ? null : (refMaps.brands[rawBrand] ?? rawBrand);
    final modelId = rawModel == null ? null : (refMaps.models[rawModel] ?? rawModel);
    final plate = (v['plate_number'] as String?)?.trim() ?? '';
    final notes = (v['notes'] as String?)?.trim() ?? '';
    final rows = await txn.query(
      'vehicles',
      where: "customer_id = ? AND COALESCE(brand_id, -1) = ? AND COALESCE(model_id, -1) = ? "
          "AND TRIM(COALESCE(plate_number, '')) = ? AND TRIM(COALESCE(notes, '')) = ?",
      whereArgs: [customerId, brandId ?? -1, modelId ?? -1, plate, notes],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first['id'] as int;
  }

  /// Import مشتریان (و خودروهای وابسته) با حالت افزودن (merge). کلید
  /// تشخیص مشتری: شماره موبایل (اگر خالی بود، همیشه رکورد جدید ساخته
  /// می‌شود چون کلید یکتای دیگری نداریم).
  Future<Map<int, int>> _mergeCustomersAndVehicles(
    Transaction txn,
    List<dynamic> rawCustomers,
    List<dynamic> rawVehicles,
    RestoreReport report,
    _RefMaps refMaps,
  ) async {
    final customerIdMap = <int, int>{}; // id قدیمی -> id جدید/موجود

    for (final rawC in rawCustomers) {
      final c = Map<String, dynamic>.from(rawC as Map);
      final oldId = _asIntOrNull(c['id']);
      final mobile = (c['mobile'] as String?)?.trim() ?? '';

      int? matchedId;
      if (mobile.isNotEmpty) {
        final rows = await txn.query('customers', where: 'mobile = ?', whereArgs: [mobile], limit: 1);
        if (rows.isNotEmpty) matchedId = rows.first['id'] as int?;
      }

      if (matchedId != null) {
        if (oldId != null) customerIdMap[oldId] = matchedId;
        report.customersMatched++;
      } else {
        final newId = await _insertRaw(txn, 'customers', c);
        if (oldId != null) customerIdMap[oldId] = newId;
        report.customersAdded++;
      }
    }

    for (final rawV in rawVehicles) {
      final v = Map<String, dynamic>.from(rawV as Map);
      final oldCustomerId = _asIntOrNull(v['customer_id']);
      final newCustomerId = oldCustomerId != null ? customerIdMap[oldCustomerId] : null;
      if (newCustomerId == null) {
        report.notes.add('یک خودرو به دلیل نبود مشتری متناظر، نادیده گرفته شد.');
        continue;
      }
      final matchedVehicleId = await _findMatchingVehicleId(txn, newCustomerId, v, refMaps);
      if (matchedVehicleId != null) {
        report.vehiclesMatched++;
      } else {
        await _insertRaw(txn, 'vehicles', v, fkMappings: {
          'customer_id': customerIdMap,
          'brand_id': refMaps.brands,
          'model_id': refMaps.models,
        });
        report.vehiclesAdded++;
      }
    }

    return customerIdMap;
  }

  /// بعد از merge مشتری/خودرو، یک نگاشت id قدیمیِ خودرو -> id جدید/موجود
  /// می‌سازد؛ لازم برای اتصال صحیح invoices.vehicle_id.
  Future<Map<int, int>> _buildVehicleIdMapAfterMerge(
      Transaction txn, List<dynamic> rawVehicles, Map<int, int> customerIdMap, _RefMaps refMaps) async {
    final map = <int, int>{};
    for (final rawV in rawVehicles) {
      final v = Map<String, dynamic>.from(rawV as Map);
      final oldId = _asIntOrNull(v['id']);
      if (oldId == null) continue;
      final oldCustomerId = _asIntOrNull(v['customer_id']);
      final newCustomerId = oldCustomerId != null ? customerIdMap[oldCustomerId] : null;
      if (newCustomerId == null) continue;
      final matchedId = await _findMatchingVehicleId(txn, newCustomerId, v, refMaps);
      if (matchedId != null) map[oldId] = matchedId;
    }
    return map;
  }

  // ==================== Merge: محصولات ====================

  /// کلید تشخیص: کد کالا (code). خروجی: نگاشت id قدیمی -> id جدید/موجود.
  Future<Map<int, int>> _mergeProducts(Transaction txn, List<dynamic> rawProducts, RestoreReport report) async {
    final productIdMap = <int, int>{};
    for (final rawP in rawProducts) {
      final prod = Map<String, dynamic>.from(rawP as Map);
      final oldId = _asIntOrNull(prod['id']);
      final code = (prod['code'] as String?)?.trim() ?? '';
      int? matchedId;
      if (code.isNotEmpty) {
        final rows = await txn.query('products', where: 'code = ? COLLATE NOCASE', whereArgs: [code], limit: 1);
        if (rows.isNotEmpty) matchedId = rows.first['id'] as int?;
      }
      if (matchedId != null) {
        if (oldId != null) productIdMap[oldId] = matchedId;
        report.productsMatched++;
      } else {
        final newId = await _insertRaw(txn, 'products', prod);
        if (oldId != null) productIdMap[oldId] = newId;
        report.productsAdded++;
      }
    }
    return productIdMap;
  }

  // ==================== Merge: خدمات + دسته‌بندی + مجموعه + سوابق قیمت ====================

  /// کلید تشخیص دسته‌بندی: نام. کلید تشخیص مجموعه: (دسته‌ی مقصد + name_key).
  /// کلید تشخیص خدمت: کد (code).
  /// خروجی: نگاشت id قدیمی -> id جدید/موجود خدمات.
  Future<Map<int, int>> _mergeServices(
    Transaction txn,
    List<dynamic> rawServices,
    List<dynamic> rawCategories,
    List<dynamic> rawPriceHistory,
    RestoreReport report,
    _RefMaps refMaps, {
    List<dynamic> rawGroups = const [],
  }) async {
    final categoryIdMap = <int, int>{};
    for (final rawCat in rawCategories) {
      final cat = Map<String, dynamic>.from(rawCat as Map);
      final oldId = _asIntOrNull(cat['id']);
      final name = (cat['name'] as String?)?.trim() ?? '';
      int? matchedId;
      if (name.isNotEmpty) {
        final rows = await txn.query('service_categories', where: 'name = ?', whereArgs: [name], limit: 1);
        if (rows.isNotEmpty) matchedId = rows.first['id'] as int?;
      }
      if (matchedId != null) {
        if (oldId != null) categoryIdMap[oldId] = matchedId;
      } else {
                // پیشوند کد باید در کل دسته‌ها یکتا بماند؛ اگر این دستگاه قبلاً آن را به دسته‌ی دیگری داده، خالی می‌ماند.
        final bp = (cat['code_prefix'] as String?)?.trim() ?? '';
        if (bp.isNotEmpty) {
          final clash = await txn.query('service_categories',
              columns: ['id'], where: 'code_prefix = ? COLLATE NOCASE', whereArgs: [bp], limit: 1);
          if (clash.isNotEmpty) {
            cat['code_prefix'] = null;
            report.notes.add('پیشوند «$bp» برای دسته‌ی «$name» قبلاً برای دسته‌ی دیگری ثبت شده بود؛ '
                'پیشوند این دسته خالی ماند. در «مدیریت دسته‌بندی‌ها» پیشوند جدید تعیین کنید.');
          }
        }
        final newId = await _insertRaw(txn, 'service_categories', cat);
        if (oldId != null) categoryIdMap[oldId] = newId;
      }
    }

    // مجموعه‌های خدمات (بعد از دسته‌ها و قبل از خدمات). Backup قدیمی مجموعه ندارد
    // و این بخش بدون خطا رد می‌شود.
    final groupIdMap = <int, int>{};
    var groupsAdded = 0;
    var groupsMatched = 0;
    var groupsSkipped = 0;
    for (final rawG in rawGroups) {
      final g = _groupMap(rawG);
      final oldId = _asIntOrNull(g['id']);
      final oldCat = _asIntOrNull(g['category_id']);
      final newCat = oldCat == null ? null : categoryIdMap[oldCat];
      final gName = (g['name'] as String?)?.trim() ?? '';
      if (newCat == null || gName.isEmpty) {
        groupsSkipped++;
        continue;
      }
      final key = g['name_key'] as String;
      final rows = await txn.query('service_groups',
          columns: ['id'], where: 'category_id = ? AND name_key = ?', whereArgs: [newCat, key], limit: 1);
      if (rows.isNotEmpty) {
        if (oldId != null) groupIdMap[oldId] = rows.first['id'] as int;
        groupsMatched++;
      } else {
        final newId = await _insertRaw(txn, 'service_groups', g, fkMappings: {'category_id': categoryIdMap});
        if (oldId != null) groupIdMap[oldId] = newId;
        groupsAdded++;
      }
    }
    if (rawGroups.isNotEmpty) {
      report.notes.add('مجموعه‌های خدمات: $groupsAdded اضافه شد و $groupsMatched از قبل بود.');
      if (groupsSkipped > 0) {
        report.notes.add('$groupsSkipped مجموعه‌ی خدمات به دلیل نبود دسته‌ی متناظر نادیده گرفته شد.');
      }
    }

    final serviceIdMap = <int, int>{};
    final newlyAddedServiceIds = <int>{}; // id قدیمی خدماتی که تازه اضافه شدند
    for (final rawS in rawServices) {
      final s = Map<String, dynamic>.from(rawS as Map);
      final oldId = _asIntOrNull(s['id']);
      final code = (s['code'] as String?)?.trim() ?? '';
      int? matchedId;
      if (code.isNotEmpty) {
        final rows = await txn.query('services', where: 'code = ?', whereArgs: [code], limit: 1);
        if (rows.isNotEmpty) matchedId = rows.first['id'] as int?;
      }
      if (matchedId != null) {
        if (oldId != null) serviceIdMap[oldId] = matchedId;
        report.servicesMatched++;
      } else {
        // مجموعه‌ی خدمت به مجموعه‌ی مقصد نگاشت می‌شود؛ اگر نگاشتی نبود (یا Backup قدیمی
        // است)، خدمت بدون مجموعه وارد می‌شود تا هرگز شناسه‌ی قدیمیِ اشتباه نماند.
        final oldGroup = _asIntOrNull(s['service_group_id']);
        s['service_group_id'] = oldGroup == null ? null : groupIdMap[oldGroup];
        final newId = await _insertRaw(txn, 'services', s, fkMappings: {
          'category_id': categoryIdMap,
          'brand_id': refMaps.brands,
          'model_id': refMaps.models,
        });
        if (oldId != null) {
          serviceIdMap[oldId] = newId;
          newlyAddedServiceIds.add(oldId);
        }
        report.servicesAdded++;
      }
    }

    // سوابق قیمت فقط برای خدماتی که تازه اضافه شدند منتقل می‌شود؛ برای
    // خدمات از قبل موجود، سابقه‌ی مقصد دست‌نخورده می‌ماند تا تاریخچه‌ی
    // واقعی دستگاه مقصد با داده‌ی وارداتی قاطی نشود.
    for (final rawH in rawPriceHistory) {
      final h = Map<String, dynamic>.from(rawH as Map);
      final oldServiceId = _asIntOrNull(h['service_id']);
      if (oldServiceId == null || !newlyAddedServiceIds.contains(oldServiceId)) continue;
      await _insertRaw(txn, 'service_price_history', h, fkMappings: {'service_id': serviceIdMap});
    }

    return serviceIdMap;
  }

  // ==================== Merge: فاکتورها ====================

  /// مقایسه‌ی محتوایی دو فاکتور برای تشخیص «همان فاکتور» وقتی شماره یکسان
  /// است ولی backup_uid موجود نیست یا تطابق ندارد.
  bool _invoiceContentEquals(Map<String, dynamic> a, Map<String, Object?> b) {
    return a['type'] == b['type'] &&
        a['issue_date'] == b['issue_date'] &&
        (a['final_amount'] as num?)?.toDouble() == (b['final_amount'] as num?)?.toDouble() &&
        a['payment_type'] == b['payment_type'];
  }

  /// Import فاکتورها با حالت افزودن. اولویت تشخیص «همان فاکتور»: backup_uid
  /// دقیق؛ سپس شماره‌ی فاکتور + مقایسه‌ی محتوا. اگر شماره یکسان اما محتوا
  /// متفاوت بود، فاکتور با شماره‌ی جدید Import می‌شود (هرگز حذف یا نادیده
  /// گرفته نمی‌شود). اقلام و هزینه‌های جانبی فقط برای فاکتورهایی منتقل
  /// می‌شوند که واقعاً تازه درج شده‌اند.
  Future<void> _mergeInvoices(
    Transaction txn,
    List<dynamic> rawInvoices,
    List<dynamic> rawItems,
    List<dynamic> rawSideCosts,
    Map<int, int> customerIdMap,
    Map<int, int> vehicleIdMap,
    Map<int, int> productIdMap,
    Map<int, int> serviceIdMap,
    RestoreReport report,
  ) async {
    final invoiceIdMap = <int, int>{}; // id قدیمی (در فایل) -> id جدید در مقصد
    _lastInvoiceIdMap = invoiceIdMap;
    final freshlyInsertedOldIds = <int>{};

    for (final rawInv in rawInvoices) {
      final inv = Map<String, dynamic>.from(rawInv as Map);
      final oldId = _asIntOrNull(inv['id']);
      final backupUid = (inv['backup_uid'] as String?)?.trim();
      final invoiceNumber = (inv['invoice_number'] as String?)?.trim() ?? '';

      Map<String, Object?>? existing;
      if (backupUid != null && backupUid.isNotEmpty) {
        final rows =
            await txn.query('invoices', where: 'backup_uid = ?', whereArgs: [backupUid], limit: 1);
        if (rows.isNotEmpty) existing = rows.first;
      }
      existing ??= (await txn.query('invoices',
              where: 'invoice_number = ?', whereArgs: [invoiceNumber], limit: 1))
          .firstOrNull;

      if (existing != null) {
        final sameContent = backupUid != null && backupUid.isNotEmpty
            ? true // تطابق backup_uid یعنی قطعاً همان فاکتور است
            : _invoiceContentEquals(inv, existing);

        if (sameContent) {
          // Duplicate واقعی: Import نمی‌شود (و اقلامش هم وارد نمی‌شود).
          report.invoicesSkippedDuplicate++;
          if (oldId != null) invoiceIdMap[oldId] = existing['id'] as int;
          continue;
        } else {
          // شماره یکسان ولی فاکتور متفاوت: با شماره‌ی جدید از سری واقعی
          // Import می‌شود تا هیچ فاکتور واقعی از دست نرود.
          final type = inv['type'] as String? ?? 'electrical';
          final newNumber = await _generateFreshNumberForMerge(txn, type, invoiceNumber);
          inv['invoice_number'] = newNumber;
          inv['backup_uid'] = InvoiceRepository.generateBackupUid();
          report.invoicesRenumbered++;
        }
      }

      final newId = await _insertRaw(txn, 'invoices', inv, fkMappings: {
        'customer_id': customerIdMap,
        'vehicle_id': vehicleIdMap,
      });
      if (oldId != null) {
        invoiceIdMap[oldId] = newId;
        freshlyInsertedOldIds.add(oldId);
      }
      report.invoicesAdded++;
    }

    for (final rawItem in rawItems) {
      final item = Map<String, dynamic>.from(rawItem as Map);
      final oldInvoiceId = _asIntOrNull(item['invoice_id']);
      if (oldInvoiceId == null || !freshlyInsertedOldIds.contains(oldInvoiceId)) continue;
      await _insertRaw(txn, 'invoice_items', item, fkMappings: {
        'invoice_id': invoiceIdMap,
        'product_id': productIdMap,
        'service_id': serviceIdMap,
      });
    }

    for (final rawCost in rawSideCosts) {
      final cost = Map<String, dynamic>.from(rawCost as Map);
      final oldInvoiceId = _asIntOrNull(cost['invoice_id']);
      if (oldInvoiceId == null || !freshlyInsertedOldIds.contains(oldInvoiceId)) continue;
      await _insertRaw(txn, 'side_costs', cost, fkMappings: {'invoice_id': invoiceIdMap});
    }
  }

  Future<String> _generateFreshNumberForMerge(Transaction txn, String type, String fallbackPrefix) async {
    // پیشوند را از خود شماره‌ی قدیمی استخراج می‌کنیم (قسمت قبل از '/')
    final prefix = fallbackPrefix.contains('/') ? fallbackPrefix.split('/').first : 'B';
    final rows = await txn.query('invoices', where: 'invoice_number LIKE ?', whereArgs: ['$prefix/%']);
    int maxNum = 1000;
    for (final row in rows) {
      final numStr = (row['invoice_number'] as String).split('/').last;
      final n = int.tryParse(numStr);
      if (n != null && n > maxNum) maxNum = n;
    }
    return '$prefix/${maxNum + 1}';
  }

  // ==================== Merge: حساب مالی فروش کالا ====================

  /// ادغام دفتر مالی در حالت «افزودن». حساب‌ها بر اساس نوع حساب تطبیق
  /// داده می‌شوند (فعلاً فقط یک حساب فروش کالا داریم). تراکنش‌ها بر اساس
  /// backup_uid تطبیق می‌خورند؛ تراکنش موجود دوباره اضافه نمی‌شود و هیچ
  /// تراکنش مقصد حذف یا تغییر نمی‌کند.
  Future<void> _mergeFinance(
    Transaction txn,
    List<dynamic> rawAccounts,
    List<dynamic> rawTx,
    RestoreReport report,
  ) async {
    if (rawAccounts.isEmpty && rawTx.isEmpty) return;

    final accountIdMap = <int, int>{};
    for (final rawA in rawAccounts) {
      final a = Map<String, dynamic>.from(rawA as Map);
      final oldId = _asIntOrNull(a['id']);
      final type = (a['account_type'] as String?) ?? 'goods_sales';
      final rows = await txn.query('finance_accounts',
          where: 'account_type = ?', whereArgs: [type], orderBy: 'id ASC', limit: 1);
      if (rows.isNotEmpty) {
        if (oldId != null) accountIdMap[oldId] = rows.first['id'] as int;
        report.financeAccountsMatched++;
      } else {
        final newId = await _insertRaw(txn, 'finance_accounts', a);
        if (oldId != null) accountIdMap[oldId] = newId;
        report.financeAccountsAdded++;
      }
    }

    final txs = rawTx.map((e) => Map<String, dynamic>.from(e as Map)).toList()
      ..sort((x, y) => (_asIntOrNull(x['id']) ?? 0).compareTo(_asIntOrNull(y['id']) ?? 0));
    final txIdMap = <int, int>{};

    for (final t in txs) {
      final oldId = _asIntOrNull(t['id']);
      final oldAccount = _asIntOrNull(t['account_id']);
      if (oldAccount == null || !accountIdMap.containsKey(oldAccount)) {
        report.notes.add('یک تراکنش مالی به دلیل نبود حساب متناظر نادیده گرفته شد.');
        continue;
      }

      final uid = (t['backup_uid'] as String?)?.trim() ?? '';
      if (uid.isNotEmpty) {
        final rows =
            await txn.query('finance_transactions', where: 'backup_uid = ?', whereArgs: [uid], limit: 1);
        if (rows.isNotEmpty) {
          if (oldId != null) txIdMap[oldId] = rows.first['id'] as int;
          report.financeTxMatched++;
          continue;
        }
      } else {
        t['backup_uid'] = FinanceRepository.generateUid();
      }

      // اصلاحیه باید به تراکنش اصلیِ نگاشت‌شده وصل شود، و هر تراکنش در مقصد
      // فقط یک اصلاحیه می‌تواند داشته باشد.
      final oldRev = _asIntOrNull(t['reverses_id']);
      if (oldRev != null) {
        final mappedRev = txIdMap[oldRev];
        if (mappedRev == null) {
          report.notes.add('یک اصلاحیه‌ی مالی به دلیل نبود تراکنش اصلی نادیده گرفته شد.');
          continue;
        }
        final dup = await txn.query('finance_transactions', where: 'reverses_id = ?', whereArgs: [mappedRev], limit: 1);
        if (dup.isNotEmpty) {
          report.notes.add('یک اصلاحیه‌ی مالی نادیده گرفته شد چون آن تراکنش قبلاً اصلاح شده بود.');
          continue;
        }
      }

      final newId = await _insertRaw(txn, 'finance_transactions', t,
          fkMappings: {'account_id': accountIdMap, 'reverses_id': txIdMap, 'invoice_id': _lastInvoiceIdMap});
      if (oldId != null) txIdMap[oldId] = newId;
      report.financeTxAdded++;
    }

    if (report.financeTxAdded > 0 && report.financeAccountsMatched > 0) {
      report.notes.add('دفتر مالی فروش کالا با دفتر فعلی ادغام شد. اگر هر دو دفتر موجودی اولیه‌ی جداگانه داشتند، '
          'گردش مالی را بررسی کنید و در صورت لزوم اصلاحیه ثبت کنید.');
    }
  }

  /// ادغام چک‌های حساب مالی (فقط Backup کامل). چک‌ها با backup_uid تطبیق
  /// می‌خورند؛ شناسه‌ی فاکتور و تراکنش وصول به شناسه‌های مقصد نگاشت می‌شوند.
  Future<void> _mergeFinanceCheques(
    Transaction txn,
    List<dynamic> rawCheques,
    List<dynamic> rawTx,
    RestoreReport report,
  ) async {
    if (rawCheques.isEmpty) return;
    final accRows = await txn.query('finance_accounts',
        where: 'account_type = ?', whereArgs: ['goods_sales'], orderBy: 'id ASC', limit: 1);
    if (accRows.isEmpty) {
      report.notes.add('چک‌های مالی به دلیل نبود حساب فروش کالا نادیده گرفته شد.');
      return;
    }
    final accountId = accRows.first['id'] as int;

    final uidByOldTxId = <int, String>{};
    for (final rawT in rawTx) {
      final t = Map<String, dynamic>.from(rawT as Map);
      final id = _asIntOrNull(t['id']);
      final uid = (t['backup_uid'] as String?)?.trim() ?? '';
      if (id != null && uid.isNotEmpty) uidByOldTxId[id] = uid;
    }

    for (final rawC in rawCheques) {
      final c = Map<String, dynamic>.from(rawC as Map);
      final uid = (c['backup_uid'] as String?)?.trim() ?? '';
      if (uid.isNotEmpty) {
        final rows = await txn.query('finance_cheques', where: 'backup_uid = ?', whereArgs: [uid], limit: 1);
        if (rows.isNotEmpty) {
          report.financeChequesMatched++;
          continue;
        }
      } else {
        c['backup_uid'] = FinanceRepository.generateUid().replaceFirst('fin-', 'chq-');
      }
      final oldInv = _asIntOrNull(c['invoice_id']);
      final newInv = oldInv == null ? null : (_lastInvoiceIdMap[oldInv] ?? oldInv);
      if (newInv != null) {
        final dup = await txn.query('finance_cheques', where: 'invoice_id = ?', whereArgs: [newInv], limit: 1);
        if (dup.isNotEmpty) {
          report.financeChequesMatched++;
          continue;
        }
      }
      c['invoice_id'] = newInv;
      c['account_id'] = accountId;
      final oldTx = _asIntOrNull(c['collected_tx_id']);
      if (oldTx != null) {
        final uidTx = uidByOldTxId[oldTx];
        int? newTx;
        if (uidTx != null) {
          final r = await txn.query('finance_transactions',
              where: 'backup_uid = ?', whereArgs: [uidTx], limit: 1);
          if (r.isNotEmpty) newTx = r.first['id'] as int;
        }
        c['collected_tx_id'] = newTx;
      }
      await _insertRaw(txn, 'finance_cheques', c);
      report.financeChequesAdded++;
    }
  }
  /// بخش دیتابیسیِ تنظیمات، داخل تراکنش:
  /// - [overwriteValues]: مقادیر تنظیمات (فقط کلیدهای شناخته‌شده) بازنویسی شوند.
  /// - [replaceAccounts]: حساب‌های پرداخت کاملاً جایگزین شوند (وگرنه فقط
  ///   حساب‌هایی که قبلاً نیست اضافه می‌شوند).
  Future<void> _restoreSettingsPart(
    Transaction txn,
    Map<String, dynamic> data,
    RestoreReport report, {
    required bool overwriteValues,
    required bool replaceAccounts,
  }) async {
    if (overwriteValues) {
      final raw = data['app_settings'];
      if (raw is Map) {
        final allowed = AppSettings().toKeyValueMap().keys.toSet()..remove('stamp_image_path');
        var n = 0;
        for (final entry in raw.entries) {
          final key = entry.key.toString();
          if (!allowed.contains(key)) continue;
          await txn.insert('settings', {'key': key, 'value': entry.value?.toString() ?? ''},
              conflictAlgorithm: ConflictAlgorithm.replace);
          n++;
        }
        if (n > 0) report.settingsRestored = true;
      }
    }

    final rawAccounts = data['payment_accounts'];
    if (rawAccounts is List) {
      if (replaceAccounts) await txn.delete('payment_accounts');
      for (final rawA in rawAccounts) {
        final a = Map<String, dynamic>.from(rawA as Map);
        if (replaceAccounts) {
          await _insertRaw(txn, 'payment_accounts', a, keepId: true);
          report.accountsAdded++;
          continue;
        }
        final title = (a['title'] as String?)?.trim() ?? '';
        final number = (a['number'] as String?)?.trim() ?? '';
        if (title.isEmpty && number.isEmpty) continue;
        final rows = await txn.query('payment_accounts',
            where: 'TRIM(title) = ? AND TRIM(number) = ?', whereArgs: [title, number], limit: 1);
        if (rows.isNotEmpty) {
          report.accountsMatched++;
        } else {
          await _insertRaw(txn, 'payment_accounts', a);
          report.accountsAdded++;
        }
      }
    }
  }

  /// بخش‌های خارج از دیتابیس (قالب فاکتور در shared_preferences و فایل عکس
  /// مهر). بعد از موفقیت تراکنش اجرا می‌شود؛ خطای این بخش‌ها Restore را
  /// ناموفق نمی‌کند و فقط در گزارش می‌آید.
  Future<void> _applySettingsExtras(Map<String, dynamic> data, RestoreReport report) async {
    final layoutRaw = data['invoice_layout'];
    if (layoutRaw is Map) {
      try {
        final ok = await InvoiceLayoutStorage.save(
            InvoiceLayoutSettings.fromJson(Map<String, dynamic>.from(layoutRaw)));
        if (ok) {
          report.layoutRestored = true;
        } else {
          report.notes.add('قالب فاکتور بازیابی نشد.');
        }
      } catch (_) {
        report.notes.add('قالب فاکتور بازیابی نشد.');
      }
    }

    final stamp = data['stamp_image'];
    if (stamp is Map) {
      try {
        final b64 = stamp['base64']?.toString() ?? '';
        if (b64.isNotEmpty) {
          final dir = await getApplicationDocumentsDirectory();
          final ext = p.extension(stamp['fileName']?.toString() ?? '');
          final path = p.join(dir.path, 'stamp_${DateTime.now().millisecondsSinceEpoch}${ext.isEmpty ? '.png' : ext}');
          await File(path).writeAsBytes(base64Decode(b64));
          final db = await _db.database;
          await db.insert('settings', {'key': 'stamp_image_path', 'value': path},
              conflictAlgorithm: ConflictAlgorithm.replace);
          report.stampRestored = true;
        }
      } catch (_) {
        report.notes.add('عکس مهر/امضا بازیابی نشد.');
      }
    }
  }

  // ==================== نقطه‌ی ورود اصلی: Restore با حالت Merge ====================

  /// بازیابی یک فایل Backup با حالت «افزودن به اطلاعات فعلی». نوع فایل از
  /// خود envelope.backupType خوانده می‌شود؛ هر نوع فقط جدول‌های مرتبط با
  /// خودش را لمس می‌کند. کل عملیات در یک تراکنش است: یا همه موفق می‌شوند
  /// یا هیچ‌کدام (Transaction-safe).
  ///  /// نکته: در حالت افزودن برای نوع «کامل»، مقادیر تنظیمات/قالب/مهر تغییر
  /// نمی‌کنند (فقط شماره کارت/شبای جدید اضافه می‌شود). برای نوع «تنظیمات» این
  /// بازنویسی انجام می‌شود.
  Future<void> _runMerge(Database db, BackupEnvelope envelope, RestoreReport report) async {
    final data = envelope.data;

    await db.transaction((txn) async {
      switch (envelope.backupType) {
        case BackupType.customers:
          final refMaps = await _mergeBrandsAndModels(
              txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
          await _mergeCustomersAndVehicles(
              txn, _list(data, 'customers'), _list(data, 'vehicles'), report, refMaps);
          break;

        case BackupType.products:
          await _mergeProducts(txn, _list(data, 'products'), report);
          break;

        case BackupType.services:
          final refMaps = await _mergeBrandsAndModels(
              txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
          await _mergeServices(
            txn,
            _list(data, 'services'),
            _list(data, 'service_categories'),
            _list(data, 'service_price_history'),
            report,
            refMaps,
            rawGroups: _list(data, 'service_groups'),
          );
          break;

        case BackupType.invoices:
          final refMaps = await _mergeBrandsAndModels(
              txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
          final customerIdMap = await _mergeCustomersAndVehicles(
              txn, _list(data, 'related_customers'), _list(data, 'related_vehicles'), report, refMaps);
          final vehicleIdMap = await _buildVehicleIdMapAfterMerge(
              txn, _list(data, 'related_vehicles'), customerIdMap, refMaps);
          await _mergeInvoices(
            txn,
            _list(data, 'invoices'),
            _list(data, 'invoice_items'),
            _list(data, 'side_costs'),
            customerIdMap,
            vehicleIdMap,
            const {},
            const {},
            report,
          );
          await mergeInvoicePayments(txn, _list(data, 'invoice_payments'), _lastInvoiceIdMap, report);
          await mergeInvoiceSignatures(txn, _list(data, 'invoice_signatures'), _lastInvoiceIdMap, report);
          break;

        case BackupType.settings:
          await _restoreSettingsPart(txn, data, report, overwriteValues: true, replaceAccounts: false);
          break;

        case BackupType.full:
          final refMaps = await _mergeBrandsAndModels(
              txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
          final customerIdMap = await _mergeCustomersAndVehicles(
              txn, _list(data, 'customers'), _list(data, 'vehicles'), report, refMaps);
          final vehicleIdMap =
              await _buildVehicleIdMapAfterMerge(txn, _list(data, 'vehicles'), customerIdMap, refMaps);
          final productIdMap = await _mergeProducts(txn, _list(data, 'products'), report);
          final serviceIdMap = await _mergeServices(
            txn,
            _list(data, 'services'),
            _list(data, 'service_categories'),
            _list(data, 'service_price_history'),
            report,
            refMaps,
            rawGroups: _list(data, 'service_groups'),
          );
          await _mergeInvoices(
            txn,
            _list(data, 'invoices'),
            _list(data, 'invoice_items'),
            _list(data, 'side_costs'),
            customerIdMap,
            vehicleIdMap,
            productIdMap,
            serviceIdMap,
            report,
          );
          await mergeInvoicePayments(txn, _list(data, 'invoice_payments'), _lastInvoiceIdMap, report);
          await mergeInvoiceSignatures(txn, _list(data, 'invoice_signatures'), _lastInvoiceIdMap, report);
          await _mergeFinance(txn, _list(data, 'finance_accounts'), _list(data, 'finance_transactions'), report);
          await _mergeFinanceCheques(
              txn, _list(data, 'finance_cheques'), _list(data, 'finance_transactions'), report);
          await mergeServiceExpenses(txn, _list(data, 'service_expenses'), report);
          await _restoreSettingsPart(txn, data, report, overwriteValues: false, replaceAccounts: false);
          report.notes.add('در حالت «افزودن»، تنظیمات برنامه تغییر نکرد.');
          break;
      }
    });
  }

  // ==================== نقطه‌ی ورود اصلی: Restore با حالت Replace ====================

  /// جایگزینی کامل بخش انتخاب‌شده. قبل از حذف، یک Backup ایمنی از همان
  /// بخش گرفته می‌شود. عملیات در یک تراکنش است: یا کامل انجام می‌شود یا
  /// هیچ تغییری اعمال نمی‌شود. شناسه‌های اصلی رکوردها حفظ می‌شوند و بررسی
  /// کلید خارجی تا لحظه‌ی Commit به تعویق می‌افتد؛ اگر در پایان رکوردی به
  /// داده‌ی ناموجود اشاره کند، کل عملیات لغو می‌شود.
  Future<void> _runReplace(Database db, BackupEnvelope envelope, RestoreReport report) async {
    final data = envelope.data;

    try {
      await db.transaction((txn) async {
        await txn.execute('PRAGMA defer_foreign_keys = ON');

        switch (envelope.backupType) {
          case BackupType.customers:
            await txn.delete('vehicles');
            await txn.delete('customers');
            final refMaps = await _mergeBrandsAndModels(
                txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
            for (final rawC in _list(data, 'customers')) {
              await _insertRaw(txn, 'customers', Map<String, dynamic>.from(rawC as Map), keepId: true);
              report.customersAdded++;
            }
            for (final rawV in _list(data, 'vehicles')) {
              await _insertRaw(txn, 'vehicles', Map<String, dynamic>.from(rawV as Map),
                  keepId: true, fkMappings: {'brand_id': refMaps.brands, 'model_id': refMaps.models});
              report.vehiclesAdded++;
            }
            break;

          case BackupType.products:
            await txn.delete('products');
            for (final rawP in _list(data, 'products')) {
              await _insertRaw(txn, 'products', Map<String, dynamic>.from(rawP as Map), keepId: true);
              report.productsAdded++;
            }
            await _cleanupOrphanStockMovements(txn, report);
            break;

          case BackupType.services:
            await txn.delete('service_price_history');
            await txn.delete('services');
            await txn.delete('service_groups');
            await txn.delete('service_categories');
            final refMaps = await _mergeBrandsAndModels(
                txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
            for (final rawCat in _list(data, 'service_categories')) {
              await _insertRaw(txn, 'service_categories', Map<String, dynamic>.from(rawCat as Map), keepId: true);
            }
            for (final rawG in _list(data, 'service_groups')) {
              await _insertRaw(txn, 'service_groups', _groupMap(rawG), keepId: true);
            }
            for (final rawS in _list(data, 'services')) {
              await _insertRaw(txn, 'services', Map<String, dynamic>.from(rawS as Map),
                  keepId: true, fkMappings: {'brand_id': refMaps.brands, 'model_id': refMaps.models});
              report.servicesAdded++;
            }
            for (final rawH in _list(data, 'service_price_history')) {
              await _insertRaw(txn, 'service_price_history', Map<String, dynamic>.from(rawH as Map));
            }
            break;

          case BackupType.invoices:
            await txn.delete('side_costs');
            await txn.delete('invoice_items');
            await txn.delete('invoices');
            // مشتری/خودروهای همراه در حالت Replace فاکتورها حذف نمی‌شوند؛
            // فقط در صورت نبودشان اضافه می‌شوند.
            final refMaps = await _mergeBrandsAndModels(
                txn, _list(data, 'vehicle_brands'), _list(data, 'vehicle_models'), report);
            final customerIdMap = await _mergeCustomersAndVehicles(
                txn, _list(data, 'related_customers'), _list(data, 'related_vehicles'), report, refMaps);
            final vehicleIdMap = await _buildVehicleIdMapAfterMerge(
                txn, _list(data, 'related_vehicles'), customerIdMap, refMaps);
            for (final rawInv in _list(data, 'invoices')) {
              await _insertRaw(txn, 'invoices', Map<String, dynamic>.from(rawInv as Map),
                  keepId: true, fkMappings: {'customer_id': customerIdMap, 'vehicle_id': vehicleIdMap});
              report.invoicesAdded++;
            }
            for (final rawItem in _list(data, 'invoice_items')) {
              await _insertRaw(txn, 'invoice_items', Map<String, dynamic>.from(rawItem as Map));
            }
            for (final rawCost in _list(data, 'side_costs')) {
              await _insertRaw(txn, 'side_costs', Map<String, dynamic>.from(rawCost as Map));
            }
            break;

          case BackupType.settings:
            await replaceServiceExpenses(txn, data, report);
            await _restoreSettingsPart(txn, data, report, overwriteValues: true, replaceAccounts: true);
            break;

          case BackupType.full:
            // ترتیب حذف: از وابسته‌ترین به مستقل‌ترین.
            await txn.delete('side_costs');
            await txn.delete('invoice_items');
            await txn.delete('invoices');
            await txn.delete('service_price_history');
            await txn.delete('services');
            await txn.delete('service_groups');
            await txn.delete('service_categories');
            await txn.delete('products');
            await txn.delete('vehicles');
            await txn.delete('customers');
            // دفتر مالی فقط وقتی جایگزین می‌شود که خود Backup آن را دارد
            // (Backupهای نسخه‌ی ۱ و ۲ بخش مالی ندارند و دفتر فعلی را
            // دست‌نخورده می‌گذارند).
            final hasFinance = data['finance_accounts'] is List;
            if (hasFinance) {
              await txn.delete('finance_cheques');
              await txn.delete('finance_transactions');
              await txn.delete('finance_accounts');
            }
            // برند/مدل فقط وقتی جایگزین می‌شوند که خود Backup آن‌ها را دارد
            // (Backupهای نسخه‌ی ۱ برند/مدل ندارند).
            final hasRefData = data['vehicle_brands'] is List;
            if (hasRefData) {
              await txn.delete('vehicle_models');
              await txn.delete('vehicle_brands');
              for (final rawB in _list(data, 'vehicle_brands')) {
                await _insertRaw(txn, 'vehicle_brands', Map<String, dynamic>.from(rawB as Map), keepId: true);
                report.brandsAdded++;
              }
              for (final rawM in _list(data, 'vehicle_models')) {
                await _insertRaw(txn, 'vehicle_models', Map<String, dynamic>.from(rawM as Map), keepId: true);
                report.modelsAdded++;
              }
            }
            for (final rawC in _list(data, 'customers')) {
              await _insertRaw(txn, 'customers', Map<String, dynamic>.from(rawC as Map), keepId: true);
              report.customersAdded++;
            }
            for (final rawV in _list(data, 'vehicles')) {
              await _insertRaw(txn, 'vehicles', Map<String, dynamic>.from(rawV as Map), keepId: true);
              report.vehiclesAdded++;
            }
            for (final rawP in _list(data, 'products')) {
              await _insertRaw(txn, 'products', Map<String, dynamic>.from(rawP as Map), keepId: true);
              report.productsAdded++;
            }
            for (final rawCat in _list(data, 'service_categories')) {
              await _insertRaw(txn, 'service_categories', Map<String, dynamic>.from(rawCat as Map), keepId: true);
            }
            for (final rawG in _list(data, 'service_groups')) {
              await _insertRaw(txn, 'service_groups', _groupMap(rawG), keepId: true);
            }
            for (final rawS in _list(data, 'services')) {
              await _insertRaw(txn, 'services', Map<String, dynamic>.from(rawS as Map), keepId: true);
              report.servicesAdded++;
            }
            for (final rawH in _list(data, 'service_price_history')) {
              await _insertRaw(txn, 'service_price_history', Map<String, dynamic>.from(rawH as Map));
            }
            for (final rawInv in _list(data, 'invoices')) {
              await _insertRaw(txn, 'invoices', Map<String, dynamic>.from(rawInv as Map), keepId: true);
              report.invoicesAdded++;
            }
            for (final rawItem in _list(data, 'invoice_items')) {
              await _insertRaw(txn, 'invoice_items', Map<String, dynamic>.from(rawItem as Map));
            }
            for (final rawCost in _list(data, 'side_costs')) {
              await _insertRaw(txn, 'side_costs', Map<String, dynamic>.from(rawCost as Map));
            }
            if (hasFinance) {
              for (final rawA in _list(data, 'finance_accounts')) {
                await _insertRaw(txn, 'finance_accounts', Map<String, dynamic>.from(rawA as Map), keepId: true);
                report.financeAccountsAdded++;
              }
              for (final rawT in _list(data, 'finance_transactions')) {
                await _insertRaw(txn, 'finance_transactions', Map<String, dynamic>.from(rawT as Map),
                    keepId: true);
                report.financeTxAdded++;
              }
            }
            await _cleanupOrphanStockMovements(txn, report);
            if (data['finance_cheques'] is List) {
              for (final rawQ in _list(data, 'finance_cheques')) {
                await _insertRaw(txn, 'finance_cheques', Map<String, dynamic>.from(rawQ as Map), keepId: true);
                report.financeChequesAdded++;
              }
            }
            await _restoreSettingsPart(txn, data, report, overwriteValues: true, replaceAccounts: true);
            break;        }

        // پرداخت‌ها و چک‌های فاکتور (فقط در Backup فاکتورها و کامل)
        await replaceInvoicePayments(txn, envelope.backupType, data, report);
        await replaceInvoiceSignatures(txn, envelope.backupType, data, report);
        // هزینه‌های خدماتی (فقط در Backup کامل)
        if (envelope.backupType == BackupType.full) {
          await replaceServiceExpenses(txn, data, report);
        }
      });
    } on DatabaseException catch (e) {
      if (e.toString().toUpperCase().contains('FOREIGN KEY')) {
        throw StateError('جایگزینی انجام نشد و هیچ تغییری اعمال نشد: بعضی اطلاعات فعلی '
            '(مثل فاکتورها یا موجودی) به رکوردهایی اشاره می‌کنند که در این Backup نیستند. '
            'حالت «افزودن» را امتحان کنید یا Backup کامل را بازیابی کنید.');
      }
      rethrow;
    }
  }

  /// حرکت‌های موجودی که کالایشان دیگر وجود ندارد (بعد از جایگزینی محصولات).
  Future<void> _cleanupOrphanStockMovements(Transaction txn, RestoreReport report) async {
    final n = await txn.rawDelete('DELETE FROM stock_movements WHERE product_id NOT IN (SELECT id FROM products)');
    if (n > 0) report.notes.add('$n حرکت موجودی مربوط به کالاهای حذف‌شده پاک شد.');
  }

  // ==================== اعتبارسنجی، Snapshot اضطراری، Restore آزمایشی ====================

  static const Map<BackupType, List<String>> _requiredKeys = {
    BackupType.customers: ['customers', 'vehicles'],
    BackupType.products: ['products'],
    BackupType.services: ['services', 'service_categories', 'service_price_history'],
    BackupType.invoices: ['invoices', 'invoice_items', 'side_costs'],
    BackupType.settings: ['app_settings'],
    BackupType.full: [
      'customers',
      'vehicles',
      'products',
      'services',
      'service_categories',
      'service_price_history',
      'invoices',
      'invoice_items',
      'side_costs',
    ],
  };

  /// نام فارسی هر بخش داخل Backup، برای پیام‌ها و Preview.
  static String sectionLabel(String key) {
    const labels = {
      'customers': 'مشتریان',
      'vehicles': 'خودروها',
      'vehicle_brands': 'برندها',
      'vehicle_models': 'مدل‌ها',
      'products': 'محصولات',
      'services': 'خدمات',
      'service_categories': 'دسته‌بندی خدمات',
      'service_groups': 'مجموعه خدمات',
      'service_price_history': 'سوابق قیمت خدمات',
      'invoices': 'فاکتورها',
      'invoice_items': 'اقلام فاکتور',
      'side_costs': 'هزینه‌های جانبی',
      'payment_accounts': 'شماره کارت/شبا',
      'app_settings': 'تنظیمات برنامه',
      'invoice_layout': 'قالب فاکتور',
      'stamp_image': 'عکس مهر/امضا',
      'finance_accounts': 'حساب مالی فروش کالا',
      'finance_transactions': 'تراکنش‌های مالی فروش کالا',
      'finance_cheques': 'چک‌های حساب مالی فروش کالا',
      'invoice_payments': 'پرداخت‌ها و چک‌های فاکتور',
      'invoice_signatures': 'امضای مشتری',
    };
    return labels[key] ?? key;
  }

  /// اعتبارسنجی فایل Backup قبل از هر Restore: نسخه، تطابق پسوند با نوع،
  /// وجود بخش‌های ضروری هر نوع، و تطابق تعداد رکوردها با محتوای واقعی فایل
  /// (برای تشخیص فایل ناقص یا خراب).
  BackupValidation validateEnvelope(BackupEnvelope env, {String? path}) {
    final errors = <String>[];
    final warnings = <String>[];

    if (env.backupVersion > BackupEnvelope.currentVersion) {
      errors.add('این Backup با نسخه‌ی جدیدتری از برنامه ساخته شده؛ ابتدا برنامه را به‌روزرسانی کنید.');
    }
    if (env.appDbVersion > DatabaseHelper.dbVersion) {
      errors.add('ساختار دیتابیس این Backup جدیدتر از برنامه‌ی فعلی است؛ ابتدا برنامه را به‌روزرسانی کنید.');
    }
    if (env.backupVersion < BackupEnvelope.currentVersion) {
      warnings.add('این Backup با نسخه‌ی قدیمی‌تری ساخته شده و ممکن است برخی بخش‌ها '
          '(برند/مدل، تنظیمات، قالب فاکتور یا حساب مالی فروش کالا) را نداشته باشد؛ بخش‌های ناموجود دست‌نخورده می‌مانند.');
    }

    if (path != null) {
      final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
      for (final t in BackupType.values) {
        if (t.fileExtension == ext && t != env.backupType) {
          errors.add('پسوند فایل (${t.label}) با نوع واقعی داخل آن (${env.backupType.label}) مطابقت ندارد.');
        }
      }
    }

    for (final key in _requiredKeys[env.backupType] ?? const <String>[]) {
      final v = env.data[key];
      final ok = key == 'app_settings' ? v is Map : v is List;
      if (!ok) errors.add('بخش «${sectionLabel(key)}» در فایل نیست یا خراب است.');
    }

    env.recordCounts.forEach((key, count) {
      if (key == 'invoice_layout' || key == 'stamp_image') {
        if (count > 0 && !env.data.containsKey(key)) {
          errors.add('بخش «${sectionLabel(key)}» در فایل نیست.');
        }
        return;
      }
      final v = env.data[key];
      final actual = v is List ? v.length : (v is Map ? v.length : null);
      if (actual == null) {
        if (count > 0) errors.add('بخش «${sectionLabel(key)}» در فایل نیست.');
      } else if (actual != count) {
        errors.add('تعداد رکوردهای «${sectionLabel(key)}» با اطلاعات فایل نمی‌خواند (فایل ناقص یا خراب است).');
      }
    });

    return BackupValidation(errors: errors, warnings: warnings);
  }

  /// Backup کامل اضطراری از وضعیت فعلی، قبل از هر Restore. ابتدا در فایل
  /// موقت نوشته و دوباره خوانده و اعتبارسنجی می‌شود؛ فقط بعد از موفقیت به
  /// نام نهایی منتقل می‌شود. اگر شکست بخورد، خطا پرتاب می‌شود و Restore
  /// نباید ادامه پیدا کند. فقط ۱۰ Snapshot آخر نگه داشته می‌شود.
  Future<File> createPreRestoreSnapshot() async {
    final envelope = await _buildFullEnvelope();
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'pre_restore_snapshots'));
    if (!await dir.exists()) await dir.create(recursive: true);

    String two(int n) => n.toString().padLeft(2, '0');
    final now = DateTime.now();
    final name =
        'PreRestore_${now.year}-${two(now.month)}-${two(now.day)}_${two(now.hour)}-${two(now.minute)}-${two(now.second)}.${BackupType.full.fileExtension}';
    final tmp = File(p.join(dir.path, '$name.tmp'));
    final finalFile = File(p.join(dir.path, name));

    try {
      await tmp.writeAsString(jsonEncode(envelope.toJson()), flush: true);
      final check = await readBackupFile(tmp.path);
      final validation = validateEnvelope(check);
      if (!validation.isValid) throw StateError(validation.errors.join('\n'));
      await tmp.rename(finalFile.path);
    } catch (e) {
      try {
        if (await tmp.exists()) await tmp.delete();
      } catch (_) {}
      throw StateError('تهیه‌ی Backup اضطراری ناموفق بود، پس Restore انجام نشد: $e');
    }

    try {
      final files = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.${BackupType.full.fileExtension}'))
          .toList()
        ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
      for (final f in files.skip(10)) {
        try {
          await f.delete();
        } catch (_) {}
      }
    } catch (_) {}

    return finalFile;
  }

  /// شمارنده‌ی مشکلات ساختاری دیتابیس. قبل و بعد از Restore گرفته و فقط
  /// «افزایش» مشکلات گزارش می‌شود تا مشکلات قدیمیِ خود کاربر مانع نشود.
  Future<Map<String, int>> _integrityCounts(DatabaseExecutor db) async {
    Future<int> count(String sql) async => Sqflite.firstIntValue(await db.rawQuery(sql)) ?? 0;
    final fk = await db.rawQuery('PRAGMA foreign_key_check');
    return {
      'ارجاع نامعتبر بین جدول‌ها (مثلاً خودرو یا فاکتور بدون مشتری)': fk.length,
      'خودرو با مدلی که متعلق به برندش نیست': await count(
          'SELECT COUNT(*) FROM vehicles v JOIN vehicle_models m ON m.id = v.model_id '
          'WHERE v.brand_id IS NOT NULL AND m.brand_id != v.brand_id'),
      'خدمت با مدلی که متعلق به برندش نیست': await count(
          'SELECT COUNT(*) FROM services s JOIN vehicle_models m ON m.id = s.model_id '
          'WHERE s.brand_id IS NOT NULL AND m.brand_id != s.brand_id'),
      'قلم فاکتور بدون فاکتور':
          await count('SELECT COUNT(*) FROM invoice_items WHERE invoice_id NOT IN (SELECT id FROM invoices)'),
      'هزینه‌ی جانبی بدون فاکتور':
          await count('SELECT COUNT(*) FROM side_costs WHERE invoice_id NOT IN (SELECT id FROM invoices)'),
    };
  }

  List<String> _newIssues(Map<String, int> before, Map<String, int> after) {
    final out = <String>[];
    after.forEach((label, n) {
      final b = before[label] ?? 0;
      if (n > b) out.add('$label: ${n - b} مورد جدید');
    });
    return out;
  }

  Future<bool> _integrityOk(DatabaseExecutor db) async {
    final rows = await db.rawQuery('PRAGMA integrity_check');
    return rows.length == 1 && rows.first.values.first.toString().toLowerCase() == 'ok';
  }

  /// در حالت جایگزینی، تعداد رکوردهای هر جدولِ جایگزین‌شده باید دقیقاً برابر
  /// تعداد داخل Backup باشد.
  Future<List<String>> _countIssues(DatabaseExecutor db, BackupEnvelope env) async {
    final tables = <String>[];
    switch (env.backupType) {
      case BackupType.customers:
        tables.addAll(['customers', 'vehicles']);
        break;
      case BackupType.products:
        tables.add('products');
        break;
      case BackupType.services:
        tables.addAll(['services', 'service_categories', 'service_price_history']);
        if (env.data['service_groups'] is List) tables.add('service_groups');
        break;
      case BackupType.invoices:
        tables.addAll(['invoices', 'invoice_items', 'side_costs']);
        break;
      case BackupType.settings:
        break;
      case BackupType.full:
        tables.addAll([
          'customers',
          'vehicles',
          'products',
          'services',
          'service_categories',
          'service_price_history',
          'invoices',
          'invoice_items',
          'side_costs',
        ]);
        if (env.data['service_groups'] is List) tables.add('service_groups');
        if (env.data['vehicle_brands'] is List) tables.addAll(['vehicle_brands', 'vehicle_models']);
        if (env.data['payment_accounts'] is List) tables.add('payment_accounts');
        if (env.data['finance_accounts'] is List) tables.addAll(['finance_accounts', 'finance_transactions']);
        if (env.data['finance_cheques'] is List) tables.add('finance_cheques');
        break;
    }
    final issues = <String>[];
    for (final t in tables) {
      final expected = env.recordCounts[t];
      if (expected == null) continue;
      final actual = Sqflite.firstIntValue(await db.rawQuery('SELECT COUNT(*) FROM $t')) ?? 0;
      if (actual != expected) {
        issues.add('تعداد «${sectionLabel(t)}» بعد از بازیابی ($actual) با Backup ($expected) برابر نیست.');
      }
    }
    return issues;
  }

  Future<RestoreReport> _execute(Database db, BackupEnvelope env, RestoreMode mode,
      {required bool applyExtras}) async {
    final report = RestoreReport();
    final isSettings = env.backupType == BackupType.settings;
    final replace = !isSettings && mode == RestoreMode.replace;
    if (replace) {
      await _runReplace(db, env, report);
    } else {
      await _runMerge(db, env, report);
    }
    if (applyExtras && (isSettings || (replace && env.backupType == BackupType.full))) {
      await _applySettingsExtras(env.data, report);
    }
    return report;
  }

  /// Restore آزمایشی روی یک کپی ایزوله از دیتابیس فعلی (فایل موقت). هیچ
  /// تغییری روی اطلاعات واقعی ایجاد نمی‌کند. مشکلات پیداشده در
  /// report.issues می‌آید؛ اگر خالی نبود، Restore واقعی نباید انجام شود.
  Future<RestoreReport> dryRun(BackupEnvelope env, RestoreMode mode) async {
    await _db.database;
    final tmpDir = await getTemporaryDirectory();
    final tmpPath = p.join(tmpDir.path, 'restore_dryrun_${DateTime.now().millisecondsSinceEpoch}.db');
    await File(await _db.getDbFilePath()).copy(tmpPath);
    Database? tmpDb;
    try {
      tmpDb = await openDatabase(tmpPath, onConfigure: (db) async => db.execute('PRAGMA foreign_keys = ON'));
      final before = await _integrityCounts(tmpDb);
      final report = await _execute(tmpDb, env, mode, applyExtras: false);
      report.issues.addAll(_newIssues(before, await _integrityCounts(tmpDb)));
      final isReplace = env.backupType != BackupType.settings && mode == RestoreMode.replace;
      if (isReplace) report.issues.addAll(await _countIssues(tmpDb, env));
      if (!await _integrityOk(tmpDb)) report.issues.add('بررسی سلامت دیتابیس در Restore آزمایشی خطا داد.');
      return report;
    } finally {
      try {
        await tmpDb?.close();
      } catch (_) {}
      for (final suffix in ['', '-journal', '-wal', '-shm']) {
        try {
          final f = File('$tmpPath$suffix');
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }

  /// Restore واقعی. همیشه ابتدا اعتبارسنجی می‌شود و قبل از هر تغییر یک
  /// Snapshot اضطراری وجود دارد (اگر [snapshot] داده نشود همین‌جا ساخته
  /// می‌شود و شکستش Restore را متوقف می‌کند). بعد از Restore، اعتبارسنجی
  /// خودکار انجام و مشکلات در report.issues گزارش می‌شود.
  /// بازیابی تنظیمات حالت افزودن/جایگزینی ندارد و همیشه یک رفتار دارد.
  Future<RestoreReport> restore(BackupEnvelope envelope, RestoreMode mode, {File? snapshot}) async {
    final validation = validateEnvelope(envelope);
    if (!validation.isValid) throw StateError(validation.errors.join('\n'));

    final snap = snapshot ?? await createPreRestoreSnapshot();
    final db = await _db.database;
    final before = await _integrityCounts(db);

    final report = await _execute(db, envelope, mode, applyExtras: true);
    report.snapshotPath = snap.path;

    report.issues.addAll(_newIssues(before, await _integrityCounts(db)));
    final isReplace = envelope.backupType != BackupType.settings && mode == RestoreMode.replace;
    if (isReplace) report.issues.addAll(await _countIssues(db, envelope));
    if (!await _integrityOk(db)) report.issues.add('بررسی سلامت فایل دیتابیس خطا داد.');
    return report;
  }

  /// برگشت به وضعیت قبل از Restore با استفاده از Snapshot اضطراری (که یک
  /// Backup کامل است و با جایگزینی کامل بازیابی می‌شود).
  Future<RestoreReport> rollbackToSnapshot(File snapshot) async {
    final env = await readBackupFile(snapshot.path);
    final validation = validateEnvelope(env);
    if (!validation.isValid) throw StateError(validation.errors.join('\n'));
    final db = await _db.database;
    return _execute(db, env, RestoreMode.replace, applyExtras: true);
  }

  // ==================== به‌روزرسانی یک Backup موجود ====================

  /// به‌روزرسانی یک فایل Backup موجود با وضعیت فعلی دیتابیس: Export تازه از
  /// وضعیت فعلی و بازنویسی همان فایل؛ createdAt اصلی حفظ و فقط updatedAt
  /// تغییر می‌کند.
  Future<File> updateExistingBackup(String existingFilePath) async {
    final oldEnvelope = await readBackupFile(existingFilePath);
    final fresh = await exportByType(oldEnvelope.backupType);
    final freshContent = await fresh.readAsString();
    final freshJson = jsonDecode(freshContent) as Map<String, dynamic>;
    final freshEnvelope = BackupEnvelope.fromJson(freshJson);

    final merged = BackupEnvelope(
      backupType: freshEnvelope.backupType,
      appDbVersion: freshEnvelope.appDbVersion,
      createdAt: oldEnvelope.createdAt, // تاریخ ایجاد اصلی حفظ می‌شود
      updatedAt: DateTime.now().toIso8601String(),
      recordCounts: freshEnvelope.recordCounts,
      data: freshEnvelope.data,
    );

    await File(existingFilePath).writeAsString(jsonEncode(merged.toJson()));
    // فایل موقت exportByType دیگر لازم نیست.
    try {
      await fresh.delete();
    } catch (_) {}
    return File(existingFilePath);
  }

  // ==================== سازگاری با نسخه‌ی قدیمی (فایل .db کامل) ====================

  Future<File> createLegacyFullDbBackup() async {
    await _db.database;
    final dbPath = await _db.getDbFilePath();
    final dbFile = File(dbPath);
    if (!await dbFile.exists()) throw StateError('فایل دیتابیس یافت نشد');
    final backupDir = await getApplicationDocumentsDirectory();
    final timestamp = DateTime.now().millisecondsSinceEpoch;
    final backupPath = '${backupDir.path}/receipt_backup_$timestamp.db';
    return dbFile.copy(backupPath);
  }

  Future<void> restoreLegacyFullDbFromPath(String pickedPath) async {
    final dbPath = await _db.getDbFilePath();
    await _db.close();
    final pickedFile = File(pickedPath);
    if (!await pickedFile.exists()) throw StateError('فایل یافت نشد');
    await pickedFile.copy(dbPath);
    await _db.database;
  }
}
