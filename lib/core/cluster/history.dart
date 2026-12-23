import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

import 'models.dart';

int _atomicWriteSeq = 0;

/// Writes [content] to a sibling temp file in the same directory and renames
/// it over [file] so readers never observe a half-written file.
Future<void> writeFileAtomically(File file, String content) async {
  final parent = file.parent;
  if (!await parent.exists()) {
    await parent.create(recursive: true);
  }
  final tmp = File('${file.path}.tmp.${pid}_${++_atomicWriteSeq}');
  try {
    await tmp.writeAsString(content, flush: true);
    await tmp.rename(file.path);
  } catch (e) {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (cleanupErr) {
      reportCaughtError('HARNESS_ATOMIC_TMP_CLEANUP', cleanupErr, null, 'DEBUG');
    }
    rethrow;
  }
}

/// Preserves a corrupt file as `<path>.bak` so later saves cannot overwrite it.
void backupCorruptFileSync(File file, String tag) {
  try {
    if (!file.existsSync()) return;
    file.renameSync('${file.path}.bak');
  } catch (e) {
    reportCaughtError(tag, e);
  }
}

class ClusterHistory {
  ClusterHistory(this.historyFileOverride, this._logFilePath);
  final File? historyFileOverride;
  final String? Function() _logFilePath;
  static const int maxHistoryEntries = 15;
  List<HarnessRunRecord> records = const [];
  Future<void>? _writeQueue;

  File? _resolveHistoryFile() {
    if (historyFileOverride != null) return historyFileOverride;
    final logPath = _logFilePath();
    if (logPath == null || logPath.isEmpty) return null;
    try {
      final configDir = File(logPath).parent.parent;
      return File(p.join(configDir.path, 'cluster_history.json'));
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_PATH', e, null, 'DEBUG');
      return null;
    }
  }

  void load() {
    final file = _resolveHistoryFile();
    if (file == null || !file.existsSync()) return;
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is List) {
        records = decoded
            .whereType<Map<String, dynamic>>()
            .map(HarnessRunRecord.fromJson)
            .take(maxHistoryEntries)
            .toList();
      } else {
        reportCaughtError(
          'HARNESS_HISTORY_LOAD',
          FormatException('Expected JSON array in ${file.path}'),
        );
        records = const [];
        backupCorruptFileSync(file, 'HARNESS_HISTORY_BACKUP');
      }
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_LOAD', e);
      records = const [];
      backupCorruptFileSync(file, 'HARNESS_HISTORY_BACKUP');
    }
  }

  void upsert(HarnessRunRecord record) {
    if (record.id.isNotEmpty) {
      final idx = records.indexWhere((r) => r.id == record.id);
      if (idx >= 0) {
        final next = List<HarnessRunRecord>.of(records);
        next[idx] = record;
        records = next;
        return;
      }
    }
    records = [record, ...records].take(maxHistoryEntries).toList();
  }

  Future<void> save() {
    final file = _resolveHistoryFile();
    if (file == null) return Future<void>.value();
    final encoded = jsonEncode(records.map((r) => r.toJson()).toList());
    final previous = _writeQueue;
    final next = previous == null
        ? _writeAtomic(file, encoded)
        : previous.then((_) => _writeAtomic(file, encoded));
    _writeQueue = next;
    return next.whenComplete(() {
      if (identical(_writeQueue, next)) _writeQueue = null;
    });
  }

  Future<void> flush() => _writeQueue ?? Future<void>.value();

  Future<void> _writeAtomic(File file, String encoded) async {
    try {
      await writeFileAtomically(file, encoded);
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_SAVE', e);
    }
  }
}
