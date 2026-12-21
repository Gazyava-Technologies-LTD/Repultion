import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../diag_reporter.dart';

import 'models.dart';

class ClusterHistory {
  ClusterHistory(this.historyFileOverride, this._logFilePath);
  final File? historyFileOverride;
  final String? Function() _logFilePath;
  static const int maxHistoryEntries = 15;
  List<HarnessRunRecord> records = const [];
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
      }
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_LOAD', e, null, 'DEBUG');
    }
  }

  void save() {
    final file = _resolveHistoryFile();
    if (file == null) return;
    try {
      if (!file.parent.existsSync()) {
        file.parent.createSync(recursive: true);
      }
      file.writeAsStringSync(
        const JsonEncoder.withIndent('  ')
            .convert(records.map((r) => r.toJson()).toList()),
      );
    } catch (e) {
      reportCaughtError('HARNESS_HISTORY_SAVE', e, null, 'DEBUG');
    }
  }
}
