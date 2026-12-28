import 'package:sqflite/sqflite.dart';
import '../models/backup_models.dart';

const String _table = 'invoice_signatures';

Future<void> addSignaturesToBackup(DatabaseExecutor db,
    Map<String, dynamic> data, Map<String, int> counts) async {
  final rows = await db.query(_table);
  data[_table] = rows;
  counts[_table] = rows.length;
}

/// حالت افزودن: امضای موجود (با همان backup_uid) دوباره اضافه نمی‌شود.
Future<void> mergeInvoiceSignatures(Transaction txn, List<dynamic> raw,
    Map<int, int> invoiceIdMap, RestoreReport report) async {
  var added = 0;
  for (final r in raw) {
    final m = Map<String, dynamic>.from(r as Map);
    final newId = invoiceIdMap[(m['invoice_id'] as num?)?.toInt()];
    if (newId == null) continue;
    final dup = await txn.query(_table,
        where: 'backup_uid = ?', whereArgs: [m['backup_uid']], limit: 1);
    if (dup.isNotEmpty) continue;
    m.remove('id');
    m['invoice_id'] = newId;
    await txn.insert(_table, m);
    added++;
  }
  if (added > 0) report.notes.add('امضای مشتری: $added مورد اضافه شد');
}

/// حالت جایگزینی: امضاها همراه فاکتورها جایگزین می‌شوند.
Future<void> replaceInvoiceSignatures(Transaction txn, BackupType type,
    Map<String, dynamic> data, RestoreReport report) async {
  if (type != BackupType.invoices && type != BackupType.full) return;
  await txn.delete(_table);
  final raw = data[_table];
  if (raw is! List) return;
  for (final r in raw) {
    await txn.insert(_table, Map<String, dynamic>.from(r as Map));
  }
  report.notes.add('امضای مشتری: ${raw.length} مورد بازیابی شد');
}
