import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path/path.dart' as p;

import '../agy_ffi.dart';
import '../models.dart';
import '../services/notifications.dart' show kHomeGreetingCount;
import '../services/quota.dart';
import '../session.dart';
import '../update_checker.dart';
import '../updates/backend.dart';

typedef NativeBackends = ({
  String? discovered,
  String version,
  List<InstalledBackendVersion> installed,
  Map<String, dynamic> alpha,
});

typedef NativeBackendsReader = Future<NativeBackends> Function(
  String? runningPath,
  String? configuredPath,
  bool serverError,
  Directory? managedRoot,
);

class SettingsController {
  SettingsController({
    required this._geminiConfigOverride,
    required this._session,
    required this._reportCaught,
    required this._notify,
    required this._backend,
    required this._readManagedBackendsOverrideDir,
    required this._updates,
    required this._readActiveAccount,
    required this._quota,
    this._refreshSlashCommands,
    this._onGeminiUserSettingsAdopted,
  });

  final String? _geminiConfigOverride;
  final ServerSession _session;
  final ReportCaught _reportCaught;
  final NotifyChanges _notify;
  final AgyCoreBackend _backend;
  final Directory? Function() _readManagedBackendsOverrideDir;
  final BackendUpdates _updates;
  final AccountProfile Function() _readActiveAccount;
  final QuotaService _quota;
  final Future<void> Function()? _refreshSlashCommands;
  final void Function(GeminiUserSettings)? _onGeminiUserSettingsAdopted;
  static Future<void> geminiSettingsWrite = Future.value();

  ({Map<String, dynamic> after, Set<String> edited, Completer<void> done})?
  _queuedGeminiSettings;

  ({ClientSettings next, Completer<bool> done, bool notify})?
  _queuedClientSettings;

  bool _writingClientSettings = false;
  Future<void>? _clientSettingsWrite;
  bool _reloadPending = false;
  int _geminiSettingsEpoch = 0;
  final _stopSettingsWatches = <void Function()>[];

  Stream<FileSystemEvent> Function(Directory)? debugSettingsWatcher;

  Future<ClientSettings> Function(ClientSettings, ClientSettings)?
  debugPersistClientSettings;

  NativeBackendsReader? debugReadNativeBackends;

  GeminiUserSettings geminiUserSettings = const GeminiUserSettings();

  static String? _resolveHomeDir() {
    final home =
        Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
    return home == null || home.isEmpty ? null : home;
  }

  /// Returns the allowed root directory for Gemini config symlink checks:
  /// the override's parent directory in tests, or HOME/USERPROFILE in production.
  String? geminiConfigHomeDir() {
    final override = _geminiConfigOverride;
    if (override != null) return File(override).parent.path;
    return _resolveHomeDir();
  }

  File? geminiConfigFile() {
    final override = _geminiConfigOverride;
    if (override != null) return File(override);
    final home = _resolveHomeDir();
    if (home == null) return null;
    final sep = Platform.pathSeparator;
    return File('$home$sep.gemini${sep}config${sep}config.json');
  }

  static Object sanitizeConfigError(Object error) => error is FormatException
      ? FormatException(error.message, null, error.offset)
      : error;

  static Map<String, dynamic> _readGeminiConfig(File file) {
    try {
      final decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Gemini config must be a JSON object');
      }
      if (decoded.containsKey('userSettings') &&
          decoded['userSettings'] is! Map<String, dynamic>) {
        throw const FormatException(
          'Gemini userSettings must be a JSON object',
        );
      }
      return decoded;
    } on FormatException catch (e, stack) {
      Error.throwWithStackTrace(sanitizeConfigError(e), stack);
    } on PathNotFoundException {
      if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
      return {};
    }
  }

  Future<void> loadGeminiUserSettings() async {
    final epoch = _geminiSettingsEpoch;
    try {
      final file = geminiConfigFile();
      if (file == null) return;
      final config = await _loadGeminiConfig(file);
      if (_session.disposed || epoch != _geminiSettingsEpoch) return;
      _adoptGeminiUserSettings(
        GeminiUserSettings.fromJson(
          config['userSettings'] as Map<String, dynamic>? ?? const {},
        ),
      );
    } catch (e) {
      _reportCaught('GEMINI_CONFIG', sanitizeConfigError(e));
    }
  }

  static Future<Map<String, dynamic>> _loadGeminiConfig(File file) =>
      Isolate.run(() => _readGeminiConfig(file));

  void _adoptGeminiUserSettings(GeminiUserSettings settings) {
    if (_session.disposed) return;
    if (jsonEquals(settings.toJsonPatch(), geminiUserSettings.toJsonPatch())) {
      return;
    }
    final useAiCreditsChanged =
        settings.useAiCredits != geminiUserSettings.useAiCredits;
    geminiUserSettings = settings;
    _onGeminiUserSettingsAdopted?.call(settings);
    _notify({ChangeSlice.settings});
    if (useAiCreditsChanged && _session.serverStatus.isRunning) {
      final refresh = _refreshSlashCommands;
      if (refresh != null) unawaited(refresh());
    }
  }

  Future<void> updateGeminiUserSettings(GeminiUserSettings next) {
    if (_session.disposed) return Future.value();
    final previous = geminiUserSettings.toJsonPatch();
    final after = next.toJsonPatch();
    final edited = {
      ...previous.keys,
      ...after.keys,
    }.where((key) => !jsonEquals(previous[key], after[key])).toList();
    if (edited.isEmpty) return Future.value();
    _geminiSettingsEpoch++;
    final queued =
        _queuedGeminiSettings ??
        (
          after: <String, dynamic>{},
          edited: <String>{},
          done: Completer<void>(),
        );
    for (final key in edited) {
      queued.edited.add(key);
      if (after.containsKey(key)) {
        queued.after[key] = after[key];
      } else {
        queued.after.remove(key);
      }
    }
    if (_queuedGeminiSettings == null) {
      _queuedGeminiSettings = queued;
      geminiSettingsWrite = geminiSettingsWrite.then((_) async {
        _queuedGeminiSettings = null;
        try {
          await _writeGeminiUserSettings(queued.after, queued.edited.toList());
        } finally {
          queued.done.complete();
        }
      });
    }
    return queued.done.future;
  }

  Future<void> _writeGeminiUserSettings(
    Map<String, dynamic> after,
    List<String> edited,
  ) async {
    if (_session.disposed) return;
    try {
      final file = geminiConfigFile();
      if (file == null) throw StateError('Gemini config path is unavailable');
      final saved = await _persistGeminiConfig(
        file,
        after,
        edited,
        homeDir: geminiConfigHomeDir(),
      );
      if (!_session.disposed) {
        _geminiSettingsEpoch++;
        _adoptGeminiUserSettings(saved);
      }
    } catch (e) {
      final error = sanitizeConfigError(e);
      _reportCaught('GEMINI_CONFIG', error);
      if (_session.disposed) return;
      _session.lastError =
          'Failed to save ~/.gemini/config/config.json: $error';
      _notify({});
    }
  }

  static Future<GeminiUserSettings> _persistGeminiConfig(
    File file,
    Map<String, dynamic> after,
    List<String> edited, {
    String? homeDir,
  }) => Isolate.run(
    () => _saveGeminiConfig(file, after, edited, homeDir: homeDir),
  );

  static GeminiUserSettings _saveGeminiConfig(
    File file,
    Map<String, dynamic> after,
    List<String> edited, {
    String? homeDir,
  }) => editGeminiConfig(
    file,
    (root) {
      final userSettings = root['userSettings'] as Map<String, dynamic>? ?? {};
      GeminiUserSettings.fromJson(userSettings);
      for (final key in edited) {
        if (after.containsKey(key)) {
          userSettings[key] = after[key];
        } else {
          userSettings.remove(key);
        }
      }
      final saved = GeminiUserSettings.fromJson(userSettings);
      root['userSettings'] = userSettings;
      return saved;
    },
    homeDir: homeDir,
  );

  static T editGeminiConfig<T>(
    File file,
    T Function(Map<String, dynamic>) edit, {
    String? homeDir,
  }) {
    final root = homeDir ?? _resolveHomeDir();
    if (root == null || root.isEmpty) {
      throw StateError('Gemini config path is unavailable');
    }
    final canonicalHome = _canonicalDirectoryPath(Directory(root));
    _assertNoSymlinkPath(file, canonicalHome: canonicalHome);
    file.parent.createSync(recursive: true);
    _assertNoSymlinkPath(file, canonicalHome: canonicalHome);
    final temporary = file.parent.createTempSync('.agy-gemini-');
    try {
      final staged = File(p.join(temporary.path, 'config.json'))..createSync();
      // Set permissions before writing data or taking the config lock.
      if (!Platform.isWindows &&
          Process.runSync('chmod', ['600', staged.path]).exitCode != 0) {
        throw FileSystemException(
          'Could not set Gemini config permissions',
          staged.path,
        );
      }
      _assertNoSymlinkPath(file, canonicalHome: canonicalHome);
      final lock = File('${file.path}.lock').openSync(mode: FileMode.append);
      try {
        lock.lockSync(FileLock.blockingExclusive);
        _assertNoSymlinkPath(file, canonicalHome: canonicalHome);
        final root = _readGeminiConfig(file);
        final saved = edit(root);
        staged.writeAsStringSync(
          const JsonEncoder.withIndent('  ').convert(root),
          flush: true,
        );
        _assertNoSymlinkPath(file, canonicalHome: canonicalHome);
        staged.renameSync(file.path);
        return saved;
      } finally {
        lock.closeSync();
      }
    } finally {
      temporary.deleteSync(recursive: true);
    }
  }

  static String _canonicalDirectoryPath(Directory directory) {
    var current = directory.absolute;
    final tail = <String>[];
    while (true) {
      final type = FileSystemEntity.typeSync(current.path, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        final resolved = current.resolveSymbolicLinksSync();
        return tail.isEmpty
            ? resolved
            : p.normalize(p.joinAll([resolved, ...tail.reversed]));
      }
      final parent = current.parent;
      if (parent.path == current.path) {
        return tail.isEmpty
            ? current.path
            : p.normalize(p.joinAll([current.path, ...tail.reversed]));
      }
      tail.add(p.basename(current.path));
      current = parent;
    }
  }

  static void _assertNoSymlinkPath(
    File file, {
    required String canonicalHome,
  }) {
    void checkLink(String path) {
      if (FileSystemEntity.typeSync(path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to operate through a symbolic link or junction',
          path,
        );
      }
    }

    final canonicalParent = _canonicalDirectoryPath(file.parent);
    if (!p.equals(canonicalParent, canonicalHome) &&
        !p.isWithin(canonicalHome, canonicalParent)) {
      throw FileSystemException(
        'Refusing to operate outside home directory',
        file.parent.path,
      );
    }
    checkLink(file.path);
    checkLink('${file.path}.lock');
  }

  void updateClientSettings(ClientSettings next) {
    unawaited(saveClientSettings(next));
  }

  Future<bool> saveClientSettings(ClientSettings next, {bool notify = true}) {
    if (_session.disposed) return Future.value(false);
    final persist =
        debugPersistClientSettings ??
        (_backend is AgyCoreFfi ? _persistClientSettings : null);
    if (persist != null) {
      final previous = _session.settings;
      final queued = _queuedClientSettings;
      final done = queued?.done ?? Completer<bool>();
      _queuedClientSettings = (
        next: next,
        done: done,
        notify: notify || queued?.notify == true,
      );
      final startWriter = !_writingClientSettings;
      _writingClientSettings = true;
      _adoptClientSettings(
        next,
        localContext: next,
        notify: notify,
        refreshBackends: false,
      );
      if (startWriter) {
        late final Future<void> drain;
        drain = _drainClientSettingsWrites(previous, persist).whenComplete(() {
          if (identical(_clientSettingsWrite, drain)) {
            _clientSettingsWrite = null;
          }
        });
        _clientSettingsWrite = drain;
      }
      return done.future;
    }
    try {
      final saved = _backend.saveClientSettingsChanges(_session.settings, next);
      _adoptClientSettings(saved, localContext: next, notify: notify);
      return Future.value(true);
    } catch (e) {
      _session.lastError = e.toString();
      _notify({});
      return Future.value(false);
    }
  }

  static Future<ClientSettings> _persistClientSettings(
    ClientSettings before,
    ClientSettings next,
  ) => Isolate.run(() {
    final backend = AgyCoreFfi.loadOrMock();
    if (backend is! AgyCoreFfi) {
      throw StateError(backend.loadError ?? 'Native core unavailable');
    }
    return backend.saveClientSettingsChanges(before, next);
  });

  Future<void> _drainClientSettingsWrites(
    ClientSettings previous,
    Future<ClientSettings> Function(ClientSettings, ClientSettings) persist,
  ) async {
    assert(_writingClientSettings);
    var refreshBackends = false;
    var persisted = previous;
    final failedWrites = <Completer<bool>>[];
    while (true) {
      final queued = _queuedClientSettings;
      if (queued == null) break;
      _queuedClientSettings = null;
      final next = queued.next;
      try {
        final saved = await persist(previous, next);
        refreshBackends =
            refreshBackends ||
            persisted.managedBackendsDir != saved.managedBackendsDir ||
            persisted.languageServerPath != saved.languageServerPath ||
            persisted.alphaChannelOverride != saved.alphaChannelOverride;
        previous = next;
        persisted = saved;
      } catch (e) {
        failedWrites.add(queued.done);
        if (!_session.disposed) {
          _session.lastError = e.toString();
          if (_queuedClientSettings == null) {
            _adoptClientSettings(
              persisted,
              localContext: previous,
              refreshBackends: false,
              refreshSlashOnModelChange: true,
            );
          }
          _notify({});
        }
        continue;
      }
      if (!_session.disposed && _queuedClientSettings == null) {
        _adoptClientSettings(
          persisted,
          localContext: next,
          notify: queued.notify,
          refreshBackends: false,
        );
        if (refreshBackends) {
          try {
            await _refreshBackendsAfterSettingsWrite(queued.notify);
          } catch (e) {
            _reportCaught('UPDATE_LOCAL_BACKENDS', e);
          }
          if (_queuedClientSettings == null) refreshBackends = false;
        }
      }
      queued.done.complete(true);
    }
    _writingClientSettings = false;
    // A failed switch must see the settled local selection, even with more writes queued.
    for (final done in failedWrites) {
      done.complete(false);
    }
    if (_reloadPending) {
      _reloadPending = false;
      _reloadClientSettings();
    }
  }

  static Future<NativeBackends> _readNativeBackends(
    String? runningPath,
    String? configuredPath,
    bool serverError,
    Directory? managedRoot,
  ) => Isolate.run(() {
    final backend = AgyCoreFfi.loadOrMock();
    if (backend is! AgyCoreFfi) {
      throw StateError(backend.loadError ?? 'Native core unavailable');
    }
    final discovered = backend.discoverBinary();
    final activePath = runningPath ?? configuredPath ?? discovered;
    return (
      discovered: discovered,
      version: serverError ? '' : detectInstalledAntigravityVersion(activePath),
      installed: scanInstalledBackends(
        activeBinaryPath: activePath,
        discoveredBinaryPath: discovered,
        managedRootOverride: managedRoot,
      ),
      alpha: backend.getAlphaGateState(),
    );
  });

  Future<void> _refreshBackendsAfterSettingsWrite(bool notify) async {
    final status = _session.serverStatus;
    final alphaRead = _updates.captureAlphaGateRead();
    final readNativeBackends = debugReadNativeBackends ?? _readNativeBackends;
    final local = await readNativeBackends(
      status.binaryPath,
      _session.settings.languageServerPath,
      status.isError,
      _readManagedBackendsOverrideDir(),
    );
    if (_session.disposed || _queuedClientSettings != null) return;
    _updates.applySettingsBackendSnapshot(
      alphaRead,
      discoveredPath: local.discovered,
      backends: (version: local.version, installed: local.installed),
      alpha: local.alpha,
      notifySettings: notify,
    );
  }

  File clientSettingsFile(String? dataDir) {
    // Match ProjectDirs in rust/src/config.rs.
    final env = Platform.environment;
    final home = env[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    final roaming = env['APPDATA'];
    final xdg = env['XDG_CONFIG_HOME'];
    final override = dataDir?.trim() ?? '';
    final directory = override.isNotEmpty
        ? override
        : switch (Platform.operatingSystem) {
            'windows' when roaming != null && roaming.isNotEmpty => p.join(
              roaming,
              'gitveu',
              'AgyClient',
              'config',
            ),
            'macos' when home != null && home.isNotEmpty => p.join(
              home,
              'Library',
              'Application Support',
              'dev.gitveu.AgyClient',
            ),
            'linux' when home != null && home.isNotEmpty => p.join(
              xdg != null && p.isAbsolute(xdg) ? xdg : p.join(home, '.config'),
              'agyclient',
            ),
            _ => p.join(home ?? '', '.agy_client'),
          };
    return File(p.join(directory, 'client_settings.json'));
  }

  void _watchSettingsFile(File file, void Function() reload) {
    final target = p.normalize(file.absolute.path);
    final parent = Directory(p.dirname(target));
    StreamSubscription<FileSystemEvent>? subscription;
    Timer? debounce;
    Timer? polling;
    var stopped = false;

    void fallback() {
      if (stopped || _session.disposed || polling != null) return;
      unawaited(subscription?.cancel());
      debounce?.cancel();
      polling = Timer.periodic(const Duration(seconds: 5), (_) {
        if (stopped || _session.disposed) return;
        reload();
      });
    }

    _stopSettingsWatches.add(() {
      stopped = true;
      unawaited(subscription?.cancel());
      debounce?.cancel();
      polling?.cancel();
    });
    try {
      final stream = debugSettingsWatcher?.call(parent) ?? parent.watch();
      subscription = stream.listen(
        (event) {
          if (stopped || _session.disposed || polling != null) return;
          if (p.equals(event.path, parent.path) &&
              (event is FileSystemDeleteEvent ||
                  event is FileSystemMoveEvent)) {
            fallback();
            return;
          }
          if (!p.equals(event.path, target) &&
              !(event is FileSystemMoveEvent &&
                  event.destination != null &&
                  p.equals(event.destination!, target))) {
            return;
          }
          debounce?.cancel();
          debounce = Timer(const Duration(milliseconds: 250), () {
            if (stopped || _session.disposed) return;
            reload();
          });
        },
        onError: (Object _) => fallback(),
        onDone: fallback,
      );
    } catch (_) {
      fallback();
    }
  }

  void _reloadClientSettings() {
    if (_session.disposed) return;
    if (_writingClientSettings) {
      _reloadPending = true;
      return;
    }
    try {
      _adoptClientSettings(
        _backend.getClientSettings(),
        localContext: _session.settings,
        refreshSlashOnModelChange: true,
      );
    } catch (e) {
      final error = 'Could not load client settings: $e';
      if (_session.lastError == error) return;
      _session.lastError = error;
      _notify({});
    }
  }

  void _adoptClientSettings(
    ClientSettings saved, {
    required ClientSettings localContext,
    bool notify = true,
    bool refreshBackends = true,
    bool refreshSlashOnModelChange = false,
  }) {
    if (_session.disposed) return;
    final selectedId = localContext.activeAccountId;
    final knownSelected = localContext.accounts
        .where((profile) => profile.id == selectedId)
        .firstOrNull;
    final merged = saved.copyWith(
      activeAccountId: selectedId,
      activeWorkspaceUri: localContext.activeWorkspaceUri,
      clearActiveWorkspaceUri: localContext.activeWorkspaceUri == null,
      executionMode: localContext.executionMode,
      plannerMode: localContext.plannerMode,
      accounts: [
        ...saved.accounts,
        if (knownSelected != null &&
            !saved.accounts.any((profile) => profile.id == selectedId))
          knownSelected,
      ],
    );
    if (jsonEquals(merged.toJson(), _session.settings.toJson())) return;
    final backendPathsChanged =
        merged.managedBackendsDir != _session.settings.managedBackendsDir ||
        merged.languageServerPath != _session.settings.languageServerPath;
    final selectedModelChanged =
        merged.selectedModel != _session.settings.selectedModel;
    final previous = _readActiveAccount();
    _session.settings = merged;
    _quota.syncQuotaProfiles(previous);
    if (backendPathsChanged) {
      _updates.invalidateBackendUpdateCheck();
    }
    if (refreshSlashOnModelChange &&
        selectedModelChanged &&
        _session.serverStatus.isRunning) {
      final refresh = _refreshSlashCommands;
      if (refresh != null) unawaited(refresh());
    }
    if (refreshBackends) {
      _session.discoveredBinaryPath = _backend.discoverBinary();
      if (backendPathsChanged) {
        unawaited(_updates.refreshLocalBackendsState());
      } else {
        unawaited(_updates.refreshAlphaGateState());
      }
    }
    if (notify) {
      _notify({
        ChangeSlice.settings,
        if (backendPathsChanged) ChangeSlice.server,
      });
    }
  }

  void startWatching(
    String? dataDir,
    Future<void> Function() loadGeminiUserSettings,
  ) {
    stopWatching();
    _watchSettingsFile(clientSettingsFile(dataDir), _reloadClientSettings);
    final geminiConfig = geminiConfigFile();
    if (geminiConfig != null) {
      _watchSettingsFile(
        geminiConfig,
        () => unawaited(loadGeminiUserSettings()),
      );
    }
  }

  double? _inspectorWidth;
  int _homeGreetingNext = 0;
  List<CustomModelConfig> _customModels = const [];
  File? _uiPreferencesFile;
  String? _uiPreferencesTrustedRoot;
  Future<void>? _uiPreferencesWrite;
  int _uiPreferencesEpoch = 0;

  double? get inspectorWidth => _inspectorWidth;
  int get homeGreetingNext => _homeGreetingNext;
  List<CustomModelConfig> get customModels => _customModels;

  @visibleForTesting
  Future<void> flushUiPreferences() => _uiPreferencesWrite ?? Future.value();

  Future<void> flushPendingWrites() => Future.wait([
    _uiPreferencesWrite ?? Future.value(),
    geminiSettingsWrite,
    _clientSettingsWrite ?? Future.value(),
  ]);

  File uiPreferencesFile(String? dataDir) => File(
    p.join(clientSettingsFile(dataDir).parent.path, 'ui_preferences.json'),
  );

  static String? _resolveUiPrefsTrustedRoot(File file, {String? homeDir}) {
    final normalizedFile = p.normalize(file.absolute.path);
    if (homeDir != null && homeDir.isNotEmpty) {
      return p.normalize(Directory(homeDir).absolute.path);
    }
    final envHome = _resolveHomeDir();
    if (envHome != null) {
      final normalizedHome = p.normalize(Directory(envHome).absolute.path);
      if (p.isWithin(normalizedHome, normalizedFile)) {
        return normalizedHome;
      }
    }
    final normalizedTemp = p.normalize(
      Directory.systemTemp.absolute.path,
    );
    if (p.isWithin(normalizedTemp, normalizedFile)) {
      return normalizedTemp;
    }
    return null;
  }

  static void _assertUiPrefsSafe(File file, {String? trustedRoot}) {
    final normalizedRoot = trustedRoot != null && trustedRoot.isNotEmpty
        ? p.normalize(Directory(trustedRoot).absolute.path)
        : null;
    var current = Directory(p.normalize(file.parent.absolute.path));
    while (true) {
      if (normalizedRoot != null && p.equals(current.path, normalizedRoot)) {
        break;
      }
      final skipMacSystemLink =
          Platform.isMacOS &&
          (current.path == '/var' ||
              current.path == '/tmp' ||
              current.path == '/etc');
      final type = FileSystemEntity.typeSync(current.path, followLinks: false);
      if (!skipMacSystemLink && type == FileSystemEntityType.link) {
        throw FileSystemException(
          'Refusing to operate through a symbolic link or junction',
          current.path,
        );
      }
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.directory &&
          !skipMacSystemLink) {
        throw FileSystemException(
          'UI preferences ancestor path is not a directory',
          current.path,
        );
      }
      final parent = current.parent;
      if (parent.path == current.path) break;
      current = parent;
    }
    final canonicalRoot = normalizedRoot != null
        ? _canonicalDirectoryPath(Directory(normalizedRoot))
        : _canonicalDirectoryPath(file.parent);
    _assertNoSymlinkPath(file, canonicalHome: canonicalRoot);
    final fileType = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (fileType != FileSystemEntityType.notFound &&
        fileType != FileSystemEntityType.file) {
      throw FileSystemException(
        'UI preferences path is not a regular file',
        file.path,
      );
    }
  }

  static const int kMaxUiPreferencesBytes = 65536;
  bool _uiPreferencesReadFailed = false;

  static String _encodeUiPreferencesPayload({
    required double? normalized,
    required int homeGreetingNext,
    required List<Map<String, dynamic>> customModelsJson,
  }) => jsonEncode({
    'inspectorWidth': ?normalized,
    if (homeGreetingNext != 0) 'homeGreetingNext': homeGreetingNext,
    if (customModelsJson.isNotEmpty) 'customModels': customModelsJson,
  });

  void loadUiPreferences(String? dataDir, {String? homeDir}) {
    if (_session.disposed) return;
    final file = File(p.normalize(uiPreferencesFile(dataDir).absolute.path));
    final sameFile =
        _uiPreferencesFile != null &&
        p.equals(
          p.normalize(_uiPreferencesFile!.absolute.path),
          file.path,
        );
    if (sameFile && _uiPreferencesWrite != null) {
      return;
    }
    if (!sameFile) {
      _uiPreferencesEpoch++;
    }
    final trustedRoot = _resolveUiPrefsTrustedRoot(file, homeDir: homeDir);
    _uiPreferencesFile = file;
    _uiPreferencesTrustedRoot = trustedRoot;
    double? parsed;
    int parsedGreeting = 0;
    var parsedCustomModels = const <CustomModelConfig>[];
    var readFailed = false;
    try {
      _assertUiPrefsSafe(file, trustedRoot: trustedRoot);
      final fileType = FileSystemEntity.typeSync(file.path, followLinks: false);
      if (fileType == FileSystemEntityType.file) {
        if (file.lengthSync() > kMaxUiPreferencesBytes) {
          readFailed = true;
          _reportCaught(
            'UI_PREFS',
            FileSystemException(
              'UI preferences file exceeds $kMaxUiPreferencesBytes byte limit',
              file.path,
            ),
            StackTrace.current,
            'WARN',
          );
        } else {
          final decoded = jsonDecode(file.readAsStringSync());
          if (decoded is Map<String, dynamic>) {
            final raw = decoded['inspectorWidth'];
            if (raw is num && raw.isFinite && raw > 0) {
              parsed = raw.toDouble();
            }
            final rawGreeting = decoded['homeGreetingNext'];
            if (rawGreeting is int && rawGreeting >= 0) {
              parsedGreeting = rawGreeting % kHomeGreetingCount;
            }
            final rawCustom = decoded['customModels'];
            if (rawCustom is List) {
              parsedCustomModels = List<CustomModelConfig>.unmodifiable(
                [
                  for (final item in rawCustom)
                    if (item is Map<String, dynamic>)
                      CustomModelConfig.fromJson(item),
                ].where((c) => c.label.isNotEmpty && c.modelName.isNotEmpty),
              );
            }
          } else {
            readFailed = true;
          }
        }
      }
    } catch (e, stack) {
      _reportCaught('UI_PREFS', e, stack, 'DEBUG');
      readFailed = true;
      parsed = null;
      parsedGreeting = 0;
      parsedCustomModels = const [];
    }
    if (_session.disposed) return;
    _uiPreferencesReadFailed = readFailed;
    _homeGreetingNext = parsedGreeting;
    final customChanged =
        jsonEncode([for (final c in _customModels) c.toJson()]) !=
        jsonEncode([for (final c in parsedCustomModels) c.toJson()]);
    _customModels = parsedCustomModels;
    if (_inspectorWidth == parsed && !customChanged) return;
    _inspectorWidth = parsed;
    _notify({
      ChangeSlice.settings,
      if (customChanged) ChangeSlice.mainConversation,
    });
  }

  static void _writeUiPreferencesSync(
    String filePath,
    double? normalized,
    int homeGreetingNext,
    List<Map<String, dynamic>> customModelsJson,
    String? trustedRoot,
  ) {
    final file = File(filePath);
    Directory? temporary;
    try {
      _assertUiPrefsSafe(file, trustedRoot: trustedRoot);
      file.parent.createSync(recursive: true);
      _assertUiPrefsSafe(file, trustedRoot: trustedRoot);
      temporary = file.parent.createTempSync('.agy-ui-prefs-');
      final staged = File(p.join(temporary.path, 'ui_preferences.json'))
        ..createSync();
      if (!Platform.isWindows &&
          Process.runSync('chmod', ['600', staged.path]).exitCode != 0) {
        throw FileSystemException(
          'Could not set UI preferences permissions',
          staged.path,
        );
      }
      final payload = _encodeUiPreferencesPayload(
        normalized: normalized,
        homeGreetingNext: homeGreetingNext,
        customModelsJson: customModelsJson,
      );
      final encodedBytes = utf8.encode(payload);
      if (encodedBytes.length > kMaxUiPreferencesBytes) {
        throw FileSystemException(
          'UI preferences exceed $kMaxUiPreferencesBytes byte limit',
          filePath,
        );
      }
      staged.writeAsBytesSync(encodedBytes, flush: true);
      _assertUiPrefsSafe(file, trustedRoot: trustedRoot);
      staged.renameSync(file.path);
    } finally {
      if (temporary != null) {
        try {
          if (temporary.existsSync()) {
            temporary.deleteSync(recursive: true);
          }
        } catch (_) {
          // ignore-silent-catch: avoid masking write failure during temp cleanup inside isolate.
        }
      }
    }
  }

  static Future<void> _writeUiPreferences(
    String filePath,
    double? normalized,
    int homeGreetingNext,
    List<Map<String, dynamic>> customModelsJson,
    String? trustedRoot,
  ) => Isolate.run(
    () => _writeUiPreferencesSync(
      filePath,
      normalized,
      homeGreetingNext,
      customModelsJson,
      trustedRoot,
    ),
  );

  void _enqueueUiPreferencesWrite() {
    final file = _uiPreferencesFile;
    if (file == null || _session.disposed || _uiPreferencesReadFailed) return;
    final filePath = file.path;
    final trustedRoot = _uiPreferencesTrustedRoot;
    final epoch = _uiPreferencesEpoch;
    final widthSnapshot = _inspectorWidth;
    final greetingSnapshot = _homeGreetingNext;
    final customSnapshot = [for (final c in _customModels) c.toJson()];
    final previous = _uiPreferencesWrite;
    Future<void> runWrite() async {
      if (_session.disposed || epoch != _uiPreferencesEpoch) return;
      try {
        await _writeUiPreferences(
          filePath,
          widthSnapshot,
          greetingSnapshot,
          customSnapshot,
          trustedRoot,
        );
      } catch (e, stack) {
        _reportCaught('UI_PREFS', e, stack, 'DEBUG');
      }
    }

    late final Future<void> current;
    current = (previous == null
            ? runWrite()
            : previous.then((_) => runWrite()))
        .whenComplete(() {
          if (identical(_uiPreferencesWrite, current)) {
            _uiPreferencesWrite = null;
          }
        });
    _uiPreferencesWrite = current;
  }

  bool get uiPreferencesReadFailed => _uiPreferencesReadFailed;

  @visibleForTesting
  Future<void> Function(
    String filePath,
    double? normalized,
    int homeGreetingNext,
    List<Map<String, dynamic>> customModelsJson,
    String? trustedRoot,
  )?
  debugWriteUiPreferences;

  @visibleForTesting
  void Function(File source, String backupPath)? debugBackupUiPreferences;

  static String _pickUniqueBackupPath(String originalPath) {
    final base = '$originalPath.bak';
    if (FileSystemEntity.typeSync(base, followLinks: false) ==
        FileSystemEntityType.notFound) {
      return base;
    }
    final stamp = DateTime.now().millisecondsSinceEpoch;
    for (var seq = 0; seq < 1000; seq++) {
      final candidate = seq == 0 ? '$base.$stamp' : '$base.$stamp.$seq';
      if (FileSystemEntity.typeSync(candidate, followLinks: false) ==
          FileSystemEntityType.notFound) {
        return candidate;
      }
    }
    throw FileSystemException(
      'Unable to allocate a unique backup path for ui_preferences.json',
      originalPath,
    );
  }

  /// Backs up a corrupted/oversized `ui_preferences.json` to a unique,
  /// non-existing `.bak` file and atomically writes fresh preferences.
  ///
  /// Refuses to overwrite the original file or clear [uiPreferencesReadFailed]
  /// unless BOTH the backup verification and atomic write succeed.
  Future<bool> resetCorruptedUiPreferences() async {
    if (_session.disposed) return false;
    final file = _uiPreferencesFile;
    if (file == null) return false;
    final trustedRoot = _uiPreferencesTrustedRoot;
    final epoch = _uiPreferencesEpoch;
    try {
      _assertUiPrefsSafe(file, trustedRoot: trustedRoot);
      final sourceType = FileSystemEntity.typeSync(
        file.path,
        followLinks: false,
      );
      if (sourceType == FileSystemEntityType.file) {
        final expectedBytes = file.lengthSync();
        final backupPath = _pickUniqueBackupPath(file.path);
        final backupHook = debugBackupUiPreferences;
        if (backupHook != null) {
          backupHook(file, backupPath);
        } else {
          file.copySync(backupPath);
        }
        final backupType = FileSystemEntity.typeSync(
          backupPath,
          followLinks: false,
        );
        if (backupType != FileSystemEntityType.file ||
            File(backupPath).lengthSync() != expectedBytes) {
          throw FileSystemException(
            'Backup verification failed for ui_preferences.json',
            backupPath,
          );
        }
      } else if (sourceType != FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Refusing to reset non-regular ui_preferences.json entry',
          file.path,
        );
      }
    } catch (e, stack) {
      _reportCaught('UI_PREFS', e, stack, 'WARN');
      _session.lastError =
          'Failed to back up corrupted ui_preferences.json: $e';
      _notify({ChangeSlice.server});
      return false;
    }

    await flushUiPreferences();
    if (_session.disposed || epoch != _uiPreferencesEpoch) return false;

    try {
      final writer = debugWriteUiPreferences ?? _writeUiPreferences;
      await writer(file.path, null, 0, const [], trustedRoot);
    } catch (e, stack) {
      _reportCaught('UI_PREFS', e, stack, 'WARN');
      if (!_session.disposed) {
        _session.lastError = 'Failed to write reset ui_preferences.json: $e';
        _notify({ChangeSlice.server});
      }
      return false;
    }
    if (_session.disposed || epoch != _uiPreferencesEpoch) return false;

    _uiPreferencesReadFailed = false;
    _inspectorWidth = null;
    _homeGreetingNext = 0;
    _customModels = const [];
    _notify({
      ChangeSlice.settings,
      ChangeSlice.mainConversation,
      ChangeSlice.server,
    });
    return true;
  }

  /// Returns the current empty-home greeting index and advances the stored
  /// counter for the next empty draft / launch (Antigravity 2.0 `agy.homeGreeting.next`).
  int consumeHomeGreetingIndex() {
    final current = _homeGreetingNext % kHomeGreetingCount;
    _homeGreetingNext = (current + 1) % kHomeGreetingCount;
    _enqueueUiPreferencesWrite();
    return current;
  }

  bool saveCustomModel(CustomModelConfig config, {String? oldLabel}) {
    if (_session.disposed) return false;
    if (_uiPreferencesReadFailed) {
      _session.lastError =
          'Cannot save custom models while ui_preferences.json is corrupted or exceeds ${kMaxUiPreferencesBytes ~/ 1024} KiB. Reset UI preferences to restore saving.';
      _notify({ChangeSlice.server});
      return false;
    }
    final label = config.label.trim();
    final modelName = config.modelName.trim();
    if (label.isEmpty || modelName.isEmpty) return false;
    final prevKey = oldLabel?.trim();
    final isEditing = prevKey != null && prevKey.isNotEmpty;
    final collides = _customModels.any(
      (existing) =>
          existing.label == label && (!isEditing || existing.label != prevKey),
    );
    if (collides) {
      _session.lastError = 'A custom model named "$label" already exists.';
      _notify({});
      return false;
    }
    final normalized = CustomModelConfig(
      label: label,
      modelName: modelName,
      baseModelId: config.baseModelId.trim(),
      thinkingLevel: config.thinkingLevel.trim(),
    );
    final next = <CustomModelConfig>[];
    var replaced = false;
    for (final existing in _customModels) {
      if (isEditing && existing.label == prevKey) {
        next.add(normalized);
        replaced = true;
      } else {
        next.add(existing);
      }
    }
    if (!replaced) next.add(normalized);
    final payload = _encodeUiPreferencesPayload(
      normalized: _inspectorWidth,
      homeGreetingNext: _homeGreetingNext,
      customModelsJson: [for (final c in next) c.toJson()],
    );
    if (utf8.encode(payload).length > kMaxUiPreferencesBytes) {
      _session.lastError =
          'Custom models exceed the ${kMaxUiPreferencesBytes ~/ 1024} KiB preferences limit.';
      _notify({});
      return false;
    }
    _customModels = List<CustomModelConfig>.unmodifiable(next);
    _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
    _enqueueUiPreferencesWrite();
    return true;
  }

  void removeCustomModel(String label) {
    if (_session.disposed) return;
    if (_uiPreferencesReadFailed) {
      _session.lastError =
          'Cannot modify custom models while ui_preferences.json is corrupted or exceeds ${kMaxUiPreferencesBytes ~/ 1024} KiB. Reset UI preferences to restore saving.';
      _notify({ChangeSlice.server});
      return;
    }
    final trimmed = label.trim();
    if (trimmed.isEmpty) return;
    final next = _customModels.where((c) => c.label != trimmed).toList();
    if (next.length == _customModels.length) return;
    _customModels = List<CustomModelConfig>.unmodifiable(next);
    _notify({ChangeSlice.settings, ChangeSlice.mainConversation});
    _enqueueUiPreferencesWrite();
  }

  void setInspectorWidth(double? width) {
    if (_session.disposed) return;
    final normalized =
        width != null && width.isFinite && width > 0 ? width : null;
    if (_inspectorWidth == normalized) return;
    _inspectorWidth = normalized;
    _notify({ChangeSlice.settings});
    _enqueueUiPreferencesWrite();
  }

  void stopWatching() {
    for (final stop in _stopSettingsWatches) {
      stop();
    }
    _stopSettingsWatches.clear();
  }
}
