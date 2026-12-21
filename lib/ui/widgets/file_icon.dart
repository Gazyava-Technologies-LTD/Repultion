import 'package:material_ui/material_ui.dart';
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
        expanded ? Icons.folder_open_outlined : Icons.folder_outlined,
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
    if (name == '.git' ||
        name == '.gitignore' ||
        name == '.gitattributes' ||
        name == '.gitmodules' ||
        name == '.gitconfig') {
      return (Icons.account_tree_outlined, orange);
    }
    if (name == 'dockerfile' ||
        name.startsWith('dockerfile.') ||
        name == '.dockerignore' ||
        name == 'compose.yml' ||
        name == 'compose.yaml' ||
        name.startsWith('docker-compose')) {
      return (Icons.view_in_ar_outlined, blue);
    }
    if (name == 'makefile' ||
        name == 'cmakelists.txt' ||
        name == 'justfile' ||
        name == 'rakefile' ||
        name == 'build' ||
        name == 'build.bazel' ||
        name == 'workspace') {
      return (Icons.build_outlined, orange);
    }
    if (name == 'license' ||
        name.startsWith('license.') ||
        name == 'copying' ||
        name == 'notice') {
      return (Icons.gavel_outlined, amber);
    }
    if (name == '.env' || name.startsWith('.env.')) {
      return (Icons.tune_rounded, amber);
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
      return (Icons.lock_outline_rounded, scheme.onSurfaceVariant);
    }
    if (name == 'pubspec.yaml') return (Icons.flutter_dash_rounded, blue);
    if (name == 'cargo.toml') return (Icons.settings_suggest_outlined, orange);
    if (name == 'package.json' || name == 'tsconfig.json') {
      return (Icons.data_object_rounded, amber);
    }
    if (name == '.editorconfig' ||
        name.startsWith('.eslintrc') ||
        name.startsWith('.prettierrc') ||
        name == 'analysis_options.yaml') {
      return (Icons.tune_rounded, purple);
    }

    final ext = p.posix.extension(name);
    return switch (ext) {
      // Flutter / Dart
      '.dart' => (Icons.flutter_dash_rounded, blue),
      // Rust
      '.rs' => (Icons.settings_suggest_outlined, orange),
      // TypeScript / JavaScript / Web
      '.ts' || '.tsx' || '.mts' || '.cts' => (Icons.code_rounded, blue),
      '.js' || '.jsx' || '.mjs' || '.cjs' => (Icons.javascript_rounded, amber),
      '.html' || '.htm' || '.xhtml' => (Icons.html_rounded, orange),
      '.css' => (Icons.css_rounded, blue),
      '.scss' || '.sass' || '.less' || '.styl' => (Icons.style_outlined, purple),
      '.vue' || '.svelte' || '.astro' => (Icons.code_rounded, green),
      // Python & Notebooks
      '.py' || '.pyw' || '.pyi' || '.pyx' => (Icons.data_object_rounded, blue),
      '.ipynb' => (Icons.science_outlined, orange),
      // Go, Java, Kotlin, Swift, C#, JVM, Functional
      '.go' => (Icons.code_rounded, cyan),
      '.java' => (Icons.coffee_outlined, orange),
      '.kt' || '.kts' => (Icons.code_rounded, purple),
      '.swift' || '.m' || '.mm' => (Icons.code_rounded, orange),
      '.cs' || '.fs' || '.fsx' || '.vb' => (Icons.code_rounded, purple),
      '.rb' || '.erb' => (Icons.diamond_outlined, red),
      '.php' => (Icons.php_rounded, purple),
      '.lua' || '.pl' || '.pm' || '.r' || '.jl' => (Icons.code_rounded, blue),
      '.ex' || '.exs' || '.erl' || '.hrl' || '.hs' || '.scala' || '.clj' =>
        (Icons.code_rounded, purple),
      '.zig' || '.nim' || '.v' || '.asm' || '.s' =>
        (Icons.developer_board_rounded, amber),
      // C / C++ / Shaders
      '.c' || '.cc' || '.cpp' || '.cxx' || '.h' || '.hh' || '.hpp' || '.hxx' =>
        (Icons.developer_board_rounded, blue),
      '.glsl' || '.wgsl' || '.hlsl' || '.vert' || '.frag' || '.metal' =>
        (Icons.gradient_rounded, purple),
      // Data, Config, Markup, Build
      '.json' || '.jsonc' || '.json5' || '.arb' || '.geojson' =>
        (Icons.data_object_rounded, amber),
      '.yaml' || '.yml' || '.toml' || '.ini' || '.cfg' || '.conf' ||
      '.properties' || '.env' => (Icons.tune_rounded, purple),
      '.xml' || '.plist' || '.xaml' || '.csproj' || '.vcxproj' || '.sln' ||
      '.gradle' || '.groovy' || '.rc' || '.iss' || '.cmake' =>
        (Icons.build_outlined, orange),
      '.nix' => (Icons.ac_unit_rounded, cyan),
      '.proto' || '.thrift' || '.avsc' => (Icons.hub_outlined, blue),
      '.graphql' || '.gql' || '.prisma' => (Icons.schema_outlined, purple),
      '.sql' || '.sqlite' || '.sqlite3' || '.db' =>
        (Icons.storage_rounded, blue),
      '.csv' || '.tsv' || '.xls' || '.xlsx' || '.ods' =>
        (Icons.table_chart_outlined, green),
      // Documentation & Text
      '.md' || '.markdown' || '.mdx' || '.rst' || '.adoc' || '.tex' =>
        (Icons.article_outlined, purple),
      '.pdf' => (Icons.picture_as_pdf_outlined, red),
      '.txt' || '.log' || '.rtf' || '.doc' || '.docx' =>
        (Icons.description_outlined, scheme.onSurfaceVariant),
      '.lock' => (Icons.lock_outline_rounded, scheme.onSurfaceVariant),
      '.diff' || '.patch' => (Icons.difference_outlined, green),
      // Shell & Scripts
      '.sh' || '.bash' || '.zsh' || '.fish' || '.ps1' || '.psm1' || '.psd1' ||
      '.bat' || '.cmd' => (Icons.terminal_rounded, green),
      // Executables, Installers & Native Libraries (Antigravity window-gear style)
      '.exe' || '.msi' || '.app' || '.appimage' || '.dmg' || '.pkg' ||
      '.deb' || '.rpm' || '.apk' || '.aab' || '.ipa' || '.msix' =>
        (Icons.settings_applications_outlined, slate),
      '.dll' || '.so' || '.dylib' || '.lib' || '.a' || '.o' || '.obj' ||
      '.pdb' || '.wasm' => (Icons.extension_outlined, slate),
      // Images & Vector
      '.png' || '.jpg' || '.jpeg' || '.gif' || '.svg' || '.webp' || '.ico' ||
      '.bmp' || '.tif' || '.tiff' || '.avif' || '.heic' || '.psd' || '.fig' =>
        (Icons.image_outlined, green),
      // Audio & Video
      '.mp4' || '.mov' || '.webm' || '.mkv' || '.avi' || '.m4v' =>
        (Icons.movie_outlined, purple),
      '.mp3' || '.wav' || '.ogg' || '.flac' || '.m4a' || '.aac' =>
        (Icons.audio_file_outlined, purple),
      // Fonts
      '.ttf' || '.otf' || '.woff' || '.woff2' || '.eot' =>
        (Icons.font_download_outlined, amber),
      // Archives & Packages
      '.zip' || '.tar' || '.gz' || '.tgz' || '.bz2' || '.xz' || '.7z' ||
      '.rar' || '.zst' || '.jar' || '.war' || '.whl' || '.nupkg' || '.vsix' =>
        (Icons.folder_zip_outlined, amber),
      // Keys & Certificates
      '.pem' || '.crt' || '.cer' || '.key' || '.p12' || '.pfx' || '.pub' ||
      '.jks' || '.keystore' => (Icons.vpn_key_outlined, amber),
      _ => (Icons.description_outlined, scheme.onSurfaceVariant),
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
