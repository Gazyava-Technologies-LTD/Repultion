import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/services.dart'
    show MethodChannel, MissingPluginException, PlatformException, SystemChannels;
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'core/agy_controller.dart';
import 'core/agy_ffi.dart';
import 'core/diag_reporter.dart';
import 'core/models.dart' show PluginThemeInfo;
import 'l10n/strings.dart';
import 'ui/app_shell.dart';
import 'ui/pages/inspector/review_cache.dart' show clearReviewDiffSharedCache;
import 'ui/theme.dart';
import 'ui/widgets/code_syntax.dart';
import 'ui/widgets/markdown_view.dart';
import 'ui/widgets/remote_image_gate.dart';

String? parseWorkspaceArg(List<String> args) {
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--workspace') {
      if (i + 1 < args.length) {
        final value = args[i + 1];
        if (value.isNotEmpty) return value;
        i++;
      }
      continue;
    }
    if (arg.startsWith('--workspace=')) {
      final value = arg.substring('--workspace='.length);
      if (value.isNotEmpty) return value;
    }
  }
  return null;
}

const int kDesktopImageCacheMaxBytes = 24 << 20;
const int kDesktopImageCacheMaxCount = 150;
const int kDesktopSkiaResourceCacheMaxBytes = 32 * 1024 * 1024;

Future<void> main(List<String> args) async {
  await runZonedGuarded<Future<void>>(() async {
    WidgetsFlutterBinding.ensureInitialized();
    PaintingBinding.instance.imageCache.maximumSizeBytes =
        kDesktopImageCacheMaxBytes;
    PaintingBinding.instance.imageCache.maximumSize =
        kDesktopImageCacheMaxCount;

    FlutterError.onError = (FlutterErrorDetails details) {
      reportCaughtError('FLUTTER', details.exceptionAsString(), details.stack, 'ERROR');
      FlutterError.presentError(details);
    };
    PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
      reportCaughtError('PLATFORM', error, stack, 'ERROR');
      return false;
    };

    final initialWorkspace = parseWorkspaceArg(args);

    final controller = AgyController(backend: AgyCoreFfi.loadOrMock());
    unawaited(controller.initialize().then((_) {
      controller.logDiag(
        'INFO',
        'APP',
        'Repultion started os=${Platform.operatingSystem} pid=$pid log=${controller.logFilePath ?? ""}',
      );
      if (initialWorkspace != null && initialWorkspace.isNotEmpty) {
        unawaited(controller.openWorkspace(initialWorkspace));
      }
    }));

    final isDesktop = Platform.isWindows || Platform.isLinux || Platform.isMacOS;
    if (isDesktop) {
      try {
        final window = WindowManager.instance.getCurrent();
        if (window != null) {
          window.title = 'Repultion';
          if (Platform.isWindows) {
            final useFlutterBar = controller.settings.useFlutterTitleBarFor(
              defaultTargetPlatform,
            );
            window.titleBarStyle =
                useFlutterBar ? TitleBarStyle.hidden : TitleBarStyle.normal;
          }
          window.setSize(const Size(1340, 860).toNative(), false);
          window.minimumSize = const Size(920, 620).toNative();
          window.center();
          if (Platform.isWindows) {
            // On Windows the Win32 frame is DWM-cloaked at creation; marking it
            // WS_VISIBLE lets Impeller present the initial themed frame off-screen
            // before `revealAfterFirstFrame` uncloaks it with zero white flash.
            window.show();
            window.focus();
          }
        }
      } catch (e, st) {
        reportCaughtError('WINDOW_INIT', e, st);
      }
    }

    runApp(AgyClientApp(controller: controller));

    // Reveal the native window only after Flutter + Impeller have rendered and
    // presented the initial themed frame, eliminating the blank white flash.
    if (isDesktop) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        WidgetsBinding.instance.scheduleFrame();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (Platform.isWindows) {
            unawaited(
              const MethodChannel('agy_client/tray')
                  .invokeMethod<void>('revealAfterFirstFrame')
                  .catchError((Object e, StackTrace st) {
                    reportCaughtError('WINDOW_REVEAL', e, st, 'DEBUG');
                  }),
            );
          } else {
            try {
              final window = WindowManager.instance.getCurrent();
              if (window != null) {
                window.show();
                window.focus();
              }
            } catch (e, st) {
              reportCaughtError('WINDOW_SHOW', e, st);
            }
          }
        });
      });
    }
  }, (Object error, StackTrace stack) {
    reportCaughtError('ZONE', error, stack, 'ERROR');
  });
}

class AgyClientApp extends StatefulWidget {
  const AgyClientApp({super.key, required this.controller});

  final AgyController controller;

  @override
  State<AgyClientApp> createState() => _AgyClientAppState();
}

class _AgyClientAppState extends State<AgyClientApp>
    with WidgetsBindingObserver {
  late final AppLifecycleListener _lifecycleListener;
  late String _uiLanguage;
  late String _themeMode;
  late String _windowTitleBarStyle;
  late int _seedColorArgb;
  late bool _useDynamicColor;
  String? _activePluginThemeId;
  PluginThemeInfo? _activePluginTheme;
  String _pluginThemeSig = '';

  String? _cachedLightKey;
  ThemeData? _cachedLightTheme;
  String? _cachedDarkKey;
  ThemeData? _cachedDarkTheme;

  static String _themeSignature(PluginThemeInfo? pt) => pt == null
      ? ''
      : '${pt.id}|${pt.mode}|${pt.primaryHex}|${pt.backgroundHex}|${pt.foregroundHex}|${pt.sidebarHex}|${pt.cardHex}|${pt.primaryForegroundHex}|${pt.errorHex}';

  String _resolveEffectiveThemeMode() {
    final pluginMode = _activePluginTheme?.mode.trim().toLowerCase();
    if (pluginMode == 'light' || pluginMode == 'dark') {
      return pluginMode!;
    }
    return switch (_themeMode) {
      'light' => 'light',
      'dark' => 'dark',
      _ => 'system',
    };
  }

  void _syncNativeTrayTheme() {
    unawaited(widget.controller.setTrayThemeMode(_resolveEffectiveThemeMode()));
  }

  static const MethodChannel _windowChromeChannel = MethodChannel(
    'agy_client/window_chrome',
  );

  void _syncWindowTitleBarStyle() {
    if (!_isDesktop) return;
    final settings = widget.controller.settings;
    final useFlutter = settings.useFlutterTitleBarFor(defaultTargetPlatform);
    try {
      final window = WindowManager.instance.getCurrent();
      if (window != null) {
        window.titleBarStyle =
            useFlutter ? TitleBarStyle.hidden : TitleBarStyle.normal;
      }
    } catch (e) {
      reportCaughtError('WINDOW_TITLEBAR', e, null, 'DEBUG');
    }
    if (Platform.isLinux) {
      unawaited(
        _windowChromeChannel
            .invokeMethod<void>(
              'setTitleBarStyle',
              useFlutter ? 'flutter' : 'native',
            )
            .catchError((Object e) {
              reportCaughtError('WINDOW_TITLEBAR', e, null, 'DEBUG');
            }),
      );
    }
  }

  static final bool _isDesktop =
      Platform.isWindows || Platform.isLinux || Platform.isMacOS;
  bool _lifecycleHidden = false;
  bool _skiaCachePurged = false;

  Future<void> _setSkiaResourceCacheMaxBytes(int bytes) async {
    if (!_isDesktop) return;
    try {
      await SystemChannels.skia.invokeMethod<void>(
        'Skia.setResourceCacheMaxBytes',
        bytes,
      );
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  void _syncSkiaResourceCache() {
    if (!_isDesktop) return;
    final hidden = _lifecycleHidden || widget.controller.trayMode.value;
    if (hidden && !_skiaCachePurged) {
      _skiaCachePurged = true;
      unawaited(_setSkiaResourceCacheMaxBytes(0));
    } else if (!hidden && _skiaCachePurged) {
      _skiaCachePurged = false;
      unawaited(
        _setSkiaResourceCacheMaxBytes(kDesktopSkiaResourceCacheMaxBytes),
      );
    }
  }

  void _syncWindowFocusFromLifecycle(AppLifecycleState state) {
    widget.controller.setWindowFocused(state == AppLifecycleState.resumed);
    final hidden =
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached;
    if (hidden != _lifecycleHidden) {
      setState(() => _lifecycleHidden = hidden);
      _syncSkiaResourceCache();
    }
  }

  Future<AppExitResponse> _onExitRequested() async {
    await widget.controller.prepareForExit();
    return AppExitResponse.exit;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final initialLifecycle = WidgetsBinding.instance.lifecycleState;
    if (initialLifecycle != null) {
      widget.controller.setWindowFocused(
        initialLifecycle == AppLifecycleState.resumed,
      );
      _lifecycleHidden =
          initialLifecycle == AppLifecycleState.hidden ||
          initialLifecycle == AppLifecycleState.paused ||
          initialLifecycle == AppLifecycleState.detached;
    }
    _lifecycleListener = AppLifecycleListener(
      onExitRequested: _onExitRequested,
      onStateChange: _syncWindowFocusFromLifecycle,
    );
    final s = widget.controller.settings;
    _uiLanguage = s.uiLanguage;
    unawaited(widget.controller.setTrayMenuLanguage(_uiLanguage));
    _themeMode = s.themeMode;
    _windowTitleBarStyle = s.windowTitleBarStyle;
    _seedColorArgb = s.seedColorArgb;
    _useDynamicColor = s.useDynamicColor;
    _activePluginThemeId = s.activePluginThemeId;
    final pt = widget.controller.activePluginTheme;
    _activePluginTheme = pt;
    _pluginThemeSig = _themeSignature(pt);
    widget.controller.addListener(_onControllerChanged);
    widget.controller.trayMode.addListener(_syncSkiaResourceCache);
    widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    _syncNativeTrayTheme();
    _syncWindowTitleBarStyle();
    if (_isDesktop) {
      final hidden = _lifecycleHidden || widget.controller.trayMode.value;
      _skiaCachePurged = hidden;
      unawaited(
        _setSkiaResourceCacheMaxBytes(
          hidden ? 0 : kDesktopSkiaResourceCacheMaxBytes,
        ),
      );
    }
  }

  @override
  void didUpdateWidget(covariant AgyClientApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.removeListener(_onControllerChanged);
    oldWidget.controller.trayMode.removeListener(_syncSkiaResourceCache);
    oldWidget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
    widget.controller.addListener(_onControllerChanged);
    widget.controller.trayMode.addListener(_syncSkiaResourceCache);
    widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    _onControllerChanged();
    _syncSkiaResourceCache();
    _syncNativeTrayTheme();
    _syncWindowTitleBarStyle();
  }

  void _clearRenderCaches() {
    if (widget.controller.preserveBoundedRenderCaches) return;
    clearMarkdownBlockCache();
    clearSyntaxLineCache();
    clearReviewDiffSharedCache();
  }

  @override
  void didHaveMemoryPressure() => widget.controller.handleMemoryPressure();

  void _onControllerChanged() {
    final s = widget.controller.settings;
    final pt = widget.controller.activePluginTheme;
    final nextSig = _themeSignature(pt);
    if (s.uiLanguage != _uiLanguage) {
      setState(() => _uiLanguage = s.uiLanguage);
      unawaited(widget.controller.setTrayMenuLanguage(_uiLanguage));
    }
    if (s.windowTitleBarStyle != _windowTitleBarStyle) {
      _windowTitleBarStyle = s.windowTitleBarStyle;
      _syncWindowTitleBarStyle();
    }
    if (s.themeMode != _themeMode ||
        s.seedColorArgb != _seedColorArgb ||
        s.useDynamicColor != _useDynamicColor ||
        s.activePluginThemeId != _activePluginThemeId ||
        nextSig != _pluginThemeSig) {
      setState(() {
        _themeMode = s.themeMode;
        _seedColorArgb = s.seedColorArgb;
        _useDynamicColor = s.useDynamicColor;
        _activePluginThemeId = s.activePluginThemeId;
        _activePluginTheme = pt;
        _pluginThemeSig = nextSig;
      });
      _syncNativeTrayTheme();
    _syncWindowTitleBarStyle();
    }
  }

  ThemeData _getCachedTheme(Brightness brightness, ColorScheme? dynamicScheme) {
    final pt = _activePluginTheme;
    final pluginApplies = pt != null && pluginThemeMatchesBrightness(pt, brightness);
    final pluginSeed = pluginApplies ? pt.primaryArgb : null;
    final usePluginSeed = pluginSeed != null;
    final effDynamic = (_useDynamicColor && !usePluginSeed) ? dynamicScheme : null;
    final effSeed = usePluginSeed ? (pluginSeed | 0xFF000000) : _seedColorArgb;
    final key = '$effSeed|${_useDynamicColor && !usePluginSeed}|${effDynamic?.primary.toARGB32()}|${pluginApplies ? _pluginThemeSig : ''}';
    if (brightness == Brightness.light) {
      if (_cachedLightKey != key || _cachedLightTheme == null) {
        _cachedLightKey = key;
        _cachedLightTheme = buildAgyTheme(
          brightness: Brightness.light,
          dynamicScheme: effDynamic,
          seedColor: Color(effSeed),
          pluginTheme: pluginApplies ? pt : null,
        );
      }
      return _cachedLightTheme!;
    } else {
      if (_cachedDarkKey != key || _cachedDarkTheme == null) {
        _cachedDarkKey = key;
        _cachedDarkTheme = buildAgyTheme(
          brightness: Brightness.dark,
          dynamicScheme: effDynamic,
          seedColor: Color(effSeed),
          pluginTheme: pluginApplies ? pt : null,
        );
      }
      return _cachedDarkTheme!;
    }
  }

  @override
  void dispose() {
    _lifecycleListener.dispose();
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
    widget.controller.trayMode.removeListener(_syncSkiaResourceCache);
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final effectiveMode = _resolveEffectiveThemeMode();
    final mode = switch (effectiveMode) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };

    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        return MaterialApp(
          title: 'Repultion',
          locale: Locale(_uiLanguage),
          supportedLocales: supportedUiLocales,
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          debugShowCheckedModeBanner: false,
          themeMode: mode,
          // AnimatedTheme rebuilds the entire widget tree on every frame during
          // theme/accent switches; snap cleanly instead.
          themeAnimationDuration: Duration.zero,
          theme: _getCachedTheme(Brightness.light, lightDynamic),
          darkTheme: _getCachedTheme(Brightness.dark, darkDynamic),
          builder: (context, child) => RemoteImageSettings(
            controller: widget.controller,
            child: ValueListenableBuilder<bool>(
              valueListenable: widget.controller.trayMode,
              builder: (context, inTray, child) => TickerMode(
                enabled: !inTray && !_lifecycleHidden,
                child: child!,
              ),
              child: child,
            ),
          ),
          home: AgyAppShell(controller: widget.controller),
        );
      },
    );
  }
}
