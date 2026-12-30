import 'package:flutter/foundation.dart' show listEquals;
import '../../../l10n/strings.dart';
import '../../design/design.dart';
import 'package:material_ui/material_ui.dart';

import '../../../core/agy_controller.dart';
import '../../widgets/agy_search_field.dart';

import 'controls.dart';

class SettingsNavigation extends StatefulWidget {
  const SettingsNavigation({
    super.key,
    required this.controller,
    required this.activePage,
    required this.selectedProjectId,
    required this.onSelect,
  });

  final AgyController controller;
  final SettingsPageId activePage;
  final String? selectedProjectId;
  final void Function(SettingsPageId, [String?]) onSelect;

  @override
  State<SettingsNavigation> createState() => _SettingsNavigationState();
}

class _SettingsNavigationState extends State<SettingsNavigation> {
  static const _navEntries = <(SettingsPageId, IconData, String, String)>[
    (
      SettingsPageId.general, Symbols.tune_rounded,
      'General',
      'language valoda saskarne atļaujas izkārtojums balss mikrofons ievade ziņojumi '
          'язык интерфейс разрешения макет голос микрофон диктовка ввод сообщения очередь отправка терминал песочница интернет файлы '
          'permissions interface layout knowledge work software engineering input box voice '
          'microphone speech whisper stt dictation audio '
          'terminal sandbox shell command allowlist denylist auto-execution internet access policy '
          'non-workspace file access queue queued messages send message ctrl+enter',
    ),
    (
      SettingsPageId.application, Symbols.apps_rounded,
      'Application',
      'serveris versija atjauninājumi attālā vadība '
          'сервер версия обновления удалённое управление спящий режим автозапуск папка серверов каталог серверов путь бинарник лог журналы регион '
          'prevent sleep auto-start language_server remote control version server logs updates '
          'check for updates app update ota region fix wsl ssh connect host backends folder binary path',
    ),
    (
      SettingsPageId.appearance, Symbols.palette_rounded,
      'Appearance',
      'motīvs krāsa fonts sarunas '
          'тема внешний вид оформление тёмная светлая системная цвет динамический шрифт размер чаты размышления шаги контекст ширина '
          'theme mode dark light use system dynamic color code font size chat display '
          'thinking blocks tool execution steps context window indicator conversation width',
    ),
    (
      SettingsPageId.shortcuts, Symbols.keyboard_rounded,
      'Shortcuts',
      'горячие клавиши сочетания клавиатура палитра сайдбар инспектор '
          'keyboard hotkeys ctrl enter keys shortcuts palette sidebar toggle inspector \\ backslash',
    ),
    (
      SettingsPageId.notifications, Symbols.notifications_none_rounded,
      'Notifications',
      'skaņas уведомления звуки оповещения завершение разрешения запросы '
          'alerts sound agent completed task permission question prompts',
    ),
    (
      SettingsPageId.models,
      Symbols.auto_awesome_rounded,
      'Models',
      'kvotas patēriņš квота квоты лимиты расход модели по умолчанию quota usage gemini claude default',
    ),
    (
      SettingsPageId.environment, Symbols.computer_rounded,
      'Environment',
      'mākonis darbvieta žurnāli окружение среда облако рабочая область журналы логи диагностика локальный '
          'local cloud workspace cli default execution target language server logs diagnostics',
    ),
    (
      SettingsPageId.browser, Symbols.language_rounded,
      'Browser',
      'kredīti norēķini браузер веб кредиты оплата биллинг '
          'web subagent headless use ai credits billing',
    ),
    (
      SettingsPageId.memrova, Symbols.neurology_rounded,
      'Memrova',
      'memrova atmiņa sinhronizācija память синхронизация хендоф перенос контекст '
          'memory handoff sync pairing mcp skill context self-hosted swarm',
    ),
  ];

  final _searchCtrl = TextEditingController();
  String _searchQuery = '';
  bool _showAllProjects = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = widget.controller;
    return SettingsValueBuilder(
      changes: ctrl.sidebarChanges,
      select: () => [for (final p in ctrl.visibleProjects) (p.id, p.name)],
      equals: listEquals,
      builder: (context) => _buildNavigation(context, ctrl),
    );
  }

  Widget _buildNavigation(BuildContext context, AgyController ctrl) {
    final scheme = Theme.of(context).colorScheme;
    final q = _searchQuery.toLowerCase();
    final projects = ctrl.visibleProjects;
    final shownProjects = _showAllProjects || q.isNotEmpty
        ? projects
        : projects.take(3).toList();

    final terms = q
        .split(RegExp(r'[\s_+\-]+'))
        .where((t) => t.isNotEmpty)
        .toList();
    bool matches(String label) => terms.every(label.toLowerCase().contains);
    final filteredNav = _navEntries
        .where((e) => matches('${e.$3} ${context.tr(e.$3)} ${e.$4}'))
        .toList();
    final filteredProjects = shownProjects
        .where((proj) => matches(proj.name))
        .toList();
    final showNotInProject = matches(
      'sarunas pielāgojumi prasmes kārtulas '
      'разговоры чаты кастомизации настройки навыки правила сценарии '
      'conversations customizations skills rules workflows',
    );
    final showUsageInNav = matches(
      'patēriņš kvotas limiti statistika stundas dienas nedēļas '
      'расход лимиты лимит квота квоты статистика сжигание часы дни недели аккумулятор '
      'usage quota limits burn statistics hours days weeks battery',
    );
    final showAboutInNav = matches(
      'par lietotni autori veidotāji versija organizācija '
      'о приложении о программе авторы разработчики контрибьюторы версия спасибо организация '
      'about contributors authors credits version github repultion organization gazyava kuroleesov cybertveu staaoposten',
    );
    final showAccountInSearch =
        q.isNotEmpty &&
        matches(
          'konts konti pierakstīties izrakstīties '
          'аккаунт аккаунты учётная запись профиль вход войти выйти авторизация '
          'account accounts authentication google pro sign in sign out',
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AgySearchField(
          controller: _searchCtrl,
          hintText: context.tr('Search settings'),
          onChanged: (v) => setState(() => _searchQuery = v.trim()),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: ListView(
            children: [
              if (filteredNav.isEmpty &&
                  filteredProjects.isEmpty &&
                  !showNotInProject &&
                  !showUsageInNav &&
                  !showAboutInNav &&
                  !showAccountInSearch)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Text(
                    context.tr('No settings found'),
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
              if (filteredNav.isNotEmpty || showAccountInSearch) ...[
                _navSectionTitle(context, context.tr('Settings')),
                for (final entry in filteredNav)
                  _leftNavItem(
                    context,
                    icon: entry.$2,
                    label: context.tr(entry.$3),
                    selected: widget.activePage == entry.$1,
                    onTap: () => widget.onSelect(entry.$1),
                  ),
                if (showAccountInSearch)
                  _leftNavItem(
                    context,
                    icon: Symbols.person_outline_rounded,
                    label: context.tr('Account'),
                    selected: widget.activePage == SettingsPageId.account,
                    onTap: () => widget.onSelect(SettingsPageId.account),
                  ),
              ],
              if (filteredProjects.isNotEmpty) ...[
                if (filteredNav.isNotEmpty || showAccountInSearch)
                  const SizedBox(height: 12),
                _navSectionTitle(context, context.tr('Projects')),
                for (final proj in filteredProjects)
                  _leftNavItem(
                    context,
                    icon: Symbols.folder_rounded,
                    label: proj.name,
                    selected:
                        widget.activePage == SettingsPageId.project &&
                        widget.selectedProjectId == proj.id,
                    onTap: () =>
                        widget.onSelect(SettingsPageId.project, proj.id),
                  ),
                if (projects.length > 3 && q.isEmpty)
                  _leftNavItem(
                    context,
                    icon: _showAllProjects
                        ? Symbols.expand_less_rounded
                        : Symbols.expand_more_rounded,
                    label: _showAllProjects ? context.tr('Show Less') : context.tr('Show All'),
                    muted: true,
                    selected: false,
                    onTap: () =>
                        setState(() => _showAllProjects = !_showAllProjects),
                  ),
              ],
              if (showNotInProject || showUsageInNav || showAboutInNav) ...[
                if (filteredNav.isNotEmpty ||
                    showAccountInSearch ||
                    filteredProjects.isNotEmpty)
                  const SizedBox(height: 12),
                _navSectionTitle(context, context.tr('Not in Project')),
                if (showNotInProject)
                  _leftNavItem(
                    context,
                    icon: Symbols.forum_rounded,
                    label: context.tr('Conversations'),
                    selected: widget.activePage == SettingsPageId.conversations,
                    onTap: () => widget.onSelect(SettingsPageId.conversations),
                  ),
                if (showUsageInNav)
                  _leftNavItem(
                    context,
                    icon: Symbols.bar_chart_rounded,
                    label: context.tr('Usage'),
                    selected: widget.activePage == SettingsPageId.usage,
                    onTap: () => widget.onSelect(SettingsPageId.usage),
                  ),
                if (showAboutInNav)
                  _leftNavItem(
                    context,
                    icon: Symbols.info_rounded,
                    label: context.tr('About'),
                    selected: widget.activePage == SettingsPageId.about,
                    onTap: () => widget.onSelect(SettingsPageId.about),
                  ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 8),
        // Bottom Account card (opens Accounts & Pro switcher page inside Settings)
        ListenableBuilder(
          listenable: Listenable.merge([
            ctrl.serverChanges,
            ctrl.settingsChanges,
          ]),
          builder: (context, _) => _buildAccountLink(context),
        ),
      ],
    );
  }

  Widget _buildAccountLink(BuildContext context) {
    final ctrl = widget.controller;
    final scheme = Theme.of(context).colorScheme;
    final auth = ctrl.authStatus;
    final activeAcct = ctrl.activeAccount;
    final displayName = auth.userName.isNotEmpty
        ? auth.userName
        : (auth.userEmail.isNotEmpty
              ? auth.userEmail
              : activeAcct.displayTitleFor(context.uiLanguage));
    final displayEmail = auth.userEmail.isNotEmpty
        ? auth.userEmail
        : activeAcct.email;
    final badge = auth.planBadge.isNotEmpty
        ? auth.planBadge
        : activeAcct.planBadge;

    return Material(
      color: widget.activePage == SettingsPageId.account
          ? scheme.secondaryContainer
          : scheme.surfaceContainerHighest,
      animationDuration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : ExpressiveMotion.durationFast,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => widget.onSelect(SettingsPageId.account),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Row(
            children: [
              CircleAvatar(
                radius: 14,
                backgroundColor: scheme.primaryContainer,
                child: Text(
                  displayName.isNotEmpty
                      ? displayName.characters.first.toUpperCase()
                      : 'A',
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: scheme.onPrimaryContainer,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            displayName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                        ),
                        if (badge.isNotEmpty) ...[
                          const SizedBox(width: 5),
                          Container(
                            constraints: const BoxConstraints(maxWidth: 72),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: Text(
                              badge,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    fontWeight: FontWeight.w700,
                                    color: scheme.onPrimaryContainer,
                                  ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (displayEmail.isNotEmpty && displayEmail != displayName)
                      Text(
                        displayEmail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _navSectionTitle(BuildContext context, String title) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
      child: Text(
        title,
        style: theme.textTheme.labelMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }

  Widget _leftNavItem(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool selected,
    bool muted = false,
    required VoidCallback onTap,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : ExpressiveMotion.durationFast;
    final foreground = selected ? scheme.onSecondaryContainer : scheme.onSurfaceVariant;
    final textColor = selected || muted ? foreground : scheme.onSurface;
    return Semantics(
      selected: selected,
      button: true,
      child: Material(
        color: selected ? scheme.secondaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        animationDuration: duration,
        child: InkWell(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 32),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            child: Row(
              children: [
                TweenAnimationBuilder<Color?>(
                  tween: ColorTween(end: foreground),
                  duration: duration,
                  curve: ExpressiveMotion.emphasizedDecelerate,
                  builder: (context, color, _) =>
                      Icon(icon, size: 16, color: color ?? foreground),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: AnimatedDefaultTextStyle(
                    duration: duration,
                    curve: ExpressiveMotion.emphasizedDecelerate,
                    style: (theme.textTheme.labelLarge ?? const TextStyle())
                        .copyWith(
                          fontWeight: selected
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: textColor,
                        ),
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
