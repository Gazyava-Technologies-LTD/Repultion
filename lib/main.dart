import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:dynamic_color/dynamic_color.dart';
import 'package:material_ui/material_ui.dart';
import 'package:window_manager/window_manager.dart';

import 'core/agy_controller.dart';
import 'core/diag_reporter.dart';
import 'ui/app_shell.dart';
import 'ui/theme.dart';
import 'ui/widgets/code_syntax.dart';
import 'ui/widgets/markdown_view.dart';

Future<void> main(List<String> args) async {
  AgyController? activeController;
  await runZonedGuarded<Future<void>>(() async {
    WidgetsFlutterBinding.ensureInitialized();
    PaintingBinding.instance.imageCache.maximumSizeBytes = 32 * 1024 * 1024;
    PaintingBinding.instance.imageCache.maximumSize = 128;

    FlutterError.onError = (FlutterErrorDetails details) {
      activeController?.logDiag(
        'ERROR',
        'FLUTTER',
        '${details.exceptionAsString()}\n${details.stack ?? ""}',
      );
      FlutterError.presentError(details);
    };
    PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
      activeController?.logDiag('ERROR', 'PLATFORM', '$error\n$stack');
      return false;
    };

    String? initialWorkspace;
    for (var i = 0; i < args.length; i++) {
      if (args[i] == '--workspace' && i + 1 < args.length) {
        initialWorkspace = args[i + 1];
        break;
      }
    }

    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      try {
        final window = WindowManager.instance.getCurrent();
        if (window != null) {
          window.title = 'Repultion';
          if (Platform.isWindows) {
            window.titleBarStyle = TitleBarStyle.hidden;
          }
          window.setSize(const Size(1340, 860).toNative(), false);
          window.minimumSize = const Size(920, 620).toNative();
          window.center();
          window.show();
          window.focus();
        }
      } catch (e, st) {
        reportCaughtError('WINDOW_INIT', e, st);
      }
    }

    final controller = AgyController();
    activeController = controller;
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
    runApp(AgyClientApp(controller: controller));
  }, (Object error, StackTrace stack) {
    activeController?.logDiag('ERROR', 'ZONE', '$error\n$stack');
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
  late String _themeMode;
  late int _seedColorArgb;
  late bool _useDynamicColor;

  String? _cachedLightKey;
  ThemeData? _cachedLightTheme;
  String? _cachedDarkKey;
  ThemeData? _cachedDarkTheme;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final s = widget.controller.settings;
    _themeMode = s.themeMode;
    _seedColorArgb = s.seedColorArgb;
    _useDynamicColor = s.useDynamicColor;
    widget.controller.addListener(_onControllerChanged);
    widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
  }

  @override
  void didUpdateWidget(covariant AgyClientApp oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller == widget.controller) return;
    oldWidget.controller.removeListener(_onControllerChanged);
    oldWidget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
    widget.controller.addListener(_onControllerChanged);
    widget.controller.cacheEvictionSignal.addListener(_clearRenderCaches);
    _onControllerChanged();
  }

  void _clearRenderCaches() {
    clearMarkdownBlockCache();
    clearSyntaxLineCache();
  }

  @override
  void didHaveMemoryPressure() => widget.controller.handleMemoryPressure();

  void _onControllerChanged() {
    final s = widget.controller.settings;
    if (s.themeMode != _themeMode ||
        s.seedColorArgb != _seedColorArgb ||
        s.useDynamicColor != _useDynamicColor) {
      setState(() {
        _themeMode = s.themeMode;
        _seedColorArgb = s.seedColorArgb;
        _useDynamicColor = s.useDynamicColor;
      });
    }
  }

  ThemeData _getCachedTheme(Brightness brightness, ColorScheme? dynamicScheme) {
    final effDynamic = _useDynamicColor ? dynamicScheme : null;
    final key = '$_seedColorArgb|$_useDynamicColor|${effDynamic?.primary.toARGB32()}';
    if (brightness == Brightness.light) {
      if (_cachedLightKey != key || _cachedLightTheme == null) {
        _cachedLightKey = key;
        _cachedLightTheme = buildAgyTheme(
          brightness: Brightness.light,
          dynamicScheme: effDynamic,
          seedColor: Color(_seedColorArgb),
        );
      }
      return _cachedLightTheme!;
    } else {
      if (_cachedDarkKey != key || _cachedDarkTheme == null) {
        _cachedDarkKey = key;
        _cachedDarkTheme = buildAgyTheme(
          brightness: Brightness.dark,
          dynamicScheme: effDynamic,
          seedColor: Color(_seedColorArgb),
        );
      }
      return _cachedDarkTheme!;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.controller.cacheEvictionSignal.removeListener(_clearRenderCaches);
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final mode = switch (_themeMode) {
      'light' => ThemeMode.light,
      'dark' => ThemeMode.dark,
      _ => ThemeMode.system,
    };

    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        return MaterialApp(
          title: 'Repultion',
          debugShowCheckedModeBanner: false,
          themeMode: mode,
          theme: _getCachedTheme(Brightness.light, lightDynamic),
          darkTheme: _getCachedTheme(Brightness.dark, darkDynamic),
          builder: (context, child) => ValueListenableBuilder<bool>(
            valueListenable: widget.controller.trayMode,
            builder: (context, inTray, child) =>
                TickerMode(enabled: !inTray, child: child!),
            child: child,
          ),
          home: AgyAppShell(controller: widget.controller),
        );
      },
    );
  }
}
