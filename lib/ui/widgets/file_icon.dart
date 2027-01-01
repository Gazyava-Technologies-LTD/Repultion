import 'package:material_ui/material_ui.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:path/path.dart' as p;

/// A file or folder icon for workspace lists and references in agent output,
/// covering all Antigravity-supported source, config, binary, media, and build
/// file types with clean Material 3 tonal accents.
class AgyFileIcon extends StatelessWidget {
  const AgyFileIcon(
    this.path, {
    super.key,
    this.isDirectory = false,
    this.expanded = false,
    this.size = 16,
    this.color,
  });

  final String path;
  final bool isDirectory;
  final bool expanded;
  final double size;
  final Color? color;

  /// Resolves the normalized lowercase basename from a file path or `file://`
  /// URI, stripping `#L12-L34` line fragments and `?query` suffixes.
  static String normalizedFileName(String rawPath) {
    final trimmed = rawPath.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    String candidate;
    if (uri != null && uri.scheme == 'file') {
      candidate =
          uri.pathSegments.where((part) => part.isNotEmpty).lastOrNull ?? '';
    } else {
      var cleaned = trimmed;
      final hashIdx = cleaned.indexOf('#');
      if (hashIdx >= 0) cleaned = cleaned.substring(0, hashIdx);
      final queryIdx = cleaned.indexOf('?');
      if (queryIdx >= 0) cleaned = cleaned.substring(0, queryIdx);
      candidate = p.posix.basename(cleaned.replaceAll('\\', '/'));
    }
    return candidate.toLowerCase();
  }

  /// Resolves the `(icon, accent)` pair for [rawPath] under [brightness] and
  /// [scheme], exposed for unit testing and shared rendering.
  static (IconData, Color) resolve(
    String rawPath, {
    required bool isDirectory,
    required bool expanded,
    required Brightness brightness,
    required ColorScheme scheme,
  }) {
    final dark = brightness == Brightness.dark;
    final name = normalizedFileName(rawPath);

    final blue = Color(dark ? 0xFF81C5F5 : 0xFF17659B);
    final cyan = Color(dark ? 0xFF7AD7E3 : 0xFF0E7490);
    final green = Color(dark ? 0xFF8DDDB1 : 0xFF24734C);
    final purple = Color(dark ? 0xFFD4B3F5 : 0xFF773BA6);
    final amber = Color(dark ? 0xFFF9D382 : 0xFF8B5C08);
    final orange = Color(dark ? 0xFFF0AD8D : 0xFF9A4326);
    final red = Color(dark ? 0xFFF5A3A3 : 0xFFB42318);
    final slate = Color(dark ? 0xFF9FB0C4 : 0xFF526275);

    if (isDirectory) {
      return (
        expanded ? Symbols.folder_open_rounded : Symbols.folder_rounded,
        switch (name) {
          '.git' || '.github' => orange,
          'lib' || 'src' || 'app' => blue,
          'test' || 'tests' || '__tests__' => green,
          'doc' || 'docs' => purple,
          'assets' || 'images' || 'res' || 'resources' => cyan,
          'build' || 'dist' || 'out' || 'target' || 'node_modules' =>
            scheme.onSurfaceVariant,
          _ => amber,
        },
      );
    }

    // Special filenames matched before extension fallback.
    if (name.endsWith('.url.json') || name.endsWith('.url')) {
      return (Symbols.link_rounded, blue);
    }
    if (name == '.git' ||
        name == '.gitignore' ||
        name == '.gitattributes' ||
        name == '.gitmodules' ||
        name == '.gitconfig') {
      return (Symbols.account_tree_rounded, orange);
    }
    if (name == 'dockerfile' ||
        name.startsWith('dockerfile.') ||
        name == '.dockerignore' ||
        name == 'compose.yml' ||
        name == 'compose.yaml' ||
        name.startsWith('docker-compose')) {
      return (Symbols.view_in_ar_rounded, blue);
    }
    if (name == 'makefile' ||
        name == 'cmakelists.txt' ||
        name == 'justfile' ||
        name == 'rakefile' ||
        name == 'build' ||
        name == 'build.bazel' ||
        name == 'workspace') {
      return (Symbols.build_rounded, orange);
    }
    if (name == 'license' ||
        name.startsWith('license.') ||
        name == 'copying' ||
        name == 'notice') {
      return (Symbols.gavel_rounded, amber);
    }
    if (name == '.env' || name.startsWith('.env.')) {
      return (Symbols.tune_rounded, amber);
    }
    if (name == 'package-lock.json' ||
        name == 'yarn.lock' ||
        name == 'pnpm-lock.yaml' ||
        name == 'bun.lockb' ||
        name == 'flake.lock' ||
        name == 'cargo.lock' ||
        name == 'pubspec.lock' ||
        name == 'poetry.lock' ||
        name == 'uv.lock' ||
        name == 'gemfile.lock') {
      return (Symbols.lock_rounded, scheme.onSurfaceVariant);
    }
    if (name == 'pubspec.yaml') return (Symbols.flutter_dash_rounded, blue);
    if (name == 'cargo.toml') return (Symbols.settings_suggest_rounded, orange);
    if (name == 'package.json' || name == 'tsconfig.json') {
      return (Symbols.data_object_rounded, amber);
    }
    if (name == '.editorconfig' ||
        name.startsWith('.eslintrc') ||
        name.startsWith('.prettierrc') ||
        name == 'analysis_options.yaml') {
      return (Symbols.tune_rounded, purple);
    }

    final ext = p.posix.extension(name);
    return switch (ext) {
      // Flutter / Dart
      '.dart' => (Symbols.flutter_dash_rounded, blue),
      // Rust
      '.rs' => (Symbols.settings_suggest_rounded, orange),
      // TypeScript / JavaScript / Web
      '.ts' || '.tsx' || '.mts' || '.cts' => (Symbols.code_rounded, blue),
      '.js' || '.jsx' || '.mjs' || '.cjs' => (Symbols.javascript_rounded, amber),
      '.html' || '.htm' || '.xhtml' => (Symbols.html_rounded, orange),
      '.css' => (Symbols.css_rounded, blue),
      '.scss' || '.sass' || '.less' || '.styl' => (Symbols.style_rounded, purple),
      '.vue' || '.svelte' || '.astro' => (Symbols.code_rounded, green),
      // Python & Notebooks
      '.py' || '.pyw' || '.pyi' || '.pyx' => (Symbols.data_object_rounded, blue),
      '.ipynb' => (Symbols.science_rounded, orange),
      // Go, Java, Kotlin, Swift, C#, JVM, Functional
      '.go' => (Symbols.code_rounded, cyan),
      '.java' => (Symbols.coffee_rounded, orange),
      '.kt' || '.kts' => (Symbols.code_rounded, purple),
      '.swift' || '.m' || '.mm' => (Symbols.code_rounded, orange),
      '.cs' || '.fs' || '.fsx' || '.vb' => (Symbols.code_rounded, purple),
      '.rb' || '.erb' => (Symbols.diamond_rounded, red),
      '.php' => (Symbols.php_rounded, purple),
      '.lua' || '.pl' || '.pm' || '.r' || '.jl' => (Symbols.code_rounded, blue),
      '.ex' || '.exs' || '.erl' || '.hrl' || '.hs' || '.scala' || '.clj' =>
        (Symbols.code_rounded, purple),
      '.zig' || '.nim' || '.v' || '.asm' || '.s' =>
        (Symbols.developer_board_rounded, amber),
      // C / C++ / Shaders
      '.c' || '.cc' || '.cpp' || '.cxx' || '.h' || '.hh' || '.hpp' || '.hxx' =>
        (Symbols.developer_board_rounded, blue),
      '.glsl' || '.wgsl' || '.hlsl' || '.vert' || '.frag' || '.metal' =>
        (Symbols.gradient_rounded, purple),
      // Data, Config, Markup, Build
      '.json' || '.jsonc' || '.json5' || '.arb' || '.geojson' =>
        (Symbols.data_object_rounded, amber),
      '.yaml' || '.yml' || '.toml' || '.ini' || '.cfg' || '.conf' ||
      '.properties' || '.env' => (Symbols.tune_rounded, purple),
      '.xml' || '.plist' || '.xaml' || '.csproj' || '.vcxproj' || '.sln' ||
      '.gradle' || '.groovy' || '.rc' || '.iss' || '.cmake' =>
        (Symbols.build_rounded, orange),
      '.nix' => (Symbols.ac_unit_rounded, cyan),
      '.proto' || '.thrift' || '.avsc' => (Symbols.hub_rounded, blue),
      '.graphql' || '.gql' || '.prisma' => (Symbols.schema_rounded, purple),
      '.sql' || '.sqlite' || '.sqlite3' || '.db' =>
        (Symbols.storage_rounded, blue),
      '.csv' || '.tsv' || '.xls' || '.xlsx' || '.ods' =>
        (Symbols.table_chart_rounded, green),
      // Documentation & Text
      '.md' || '.markdown' || '.mdx' || '.rst' || '.adoc' || '.tex' =>
        (Symbols.article_rounded, purple),
      '.pdf' => (Symbols.picture_as_pdf_rounded, red),
      '.txt' || '.log' || '.rtf' || '.doc' || '.docx' =>
        (Symbols.description_rounded, scheme.onSurfaceVariant),
      '.lock' => (Symbols.lock_rounded, scheme.onSurfaceVariant),
      '.diff' || '.patch' => (Symbols.difference_rounded, green),
      // Shell & Scripts
      '.sh' || '.bash' || '.zsh' || '.fish' || '.ps1' || '.psm1' || '.psd1' ||
      '.bat' || '.cmd' => (Symbols.terminal_rounded, green),
      // Executables, Installers & Native Libraries (Antigravity window-gear style)
      '.exe' || '.msi' || '.app' || '.appimage' || '.dmg' || '.pkg' ||
      '.deb' || '.rpm' || '.apk' || '.aab' || '.ipa' || '.msix' =>
        (Symbols.settings_applications_rounded, slate),
      '.dll' || '.so' || '.dylib' || '.lib' || '.a' || '.o' || '.obj' ||
      '.pdb' || '.wasm' => (Symbols.extension_rounded, slate),
      // Images & Vector
      '.png' || '.jpg' || '.jpeg' || '.gif' || '.svg' || '.webp' || '.ico' ||
      '.bmp' || '.tif' || '.tiff' || '.avif' || '.heic' || '.psd' || '.fig' =>
        (Symbols.image_rounded, green),
      // Audio & Video
      '.mp4' || '.mov' || '.webm' || '.mkv' || '.avi' || '.m4v' =>
        (Symbols.movie_rounded, purple),
      '.mp3' || '.wav' || '.ogg' || '.flac' || '.m4a' || '.aac' =>
        (Symbols.audio_file_rounded, purple),
      // Fonts
      '.ttf' || '.otf' || '.woff' || '.woff2' || '.eot' =>
        (Symbols.font_download_rounded, amber),
      // Archives & Packages
      '.zip' || '.tar' || '.gz' || '.tgz' || '.bz2' || '.xz' || '.7z' ||
      '.rar' || '.zst' || '.jar' || '.war' || '.whl' || '.nupkg' || '.vsix' =>
        (Symbols.folder_zip_rounded, amber),
      // Keys & Certificates
      '.pem' || '.crt' || '.cer' || '.key' || '.p12' || '.pfx' || '.pub' ||
      '.jks' || '.keystore' => (Symbols.vpn_key_rounded, amber),
      _ => (Symbols.description_rounded, scheme.onSurfaceVariant),
    };
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final (icon, accent) = resolve(
      path,
      isDirectory: isDirectory,
      expanded: expanded,
      brightness: theme.brightness,
      scheme: theme.colorScheme,
    );
    return Icon(icon, size: size, color: color ?? accent);
  }
}
