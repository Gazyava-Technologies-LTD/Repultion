/// Selects the Russian plural form for [count] (CLDR one/few/many).
String russianPlural(
  int count, {
  required String one,
  required String few,
  required String many,
}) {
  final abs = count.abs();
  final mod100 = abs % 100;
  if (mod100 >= 11 && mod100 <= 14) return many;
  final mod10 = abs % 10;
  if (mod10 == 1) return one;
  if (mod10 >= 2 && mod10 <= 4) return few;
  return many;
}

int? _parseCount(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) {
    final cleaned = value.replaceAll(RegExp(r'[\s,\u00A0]'), '');
    return int.tryParse(cleaned);
  }
  return null;
}

/// Applies Russian plural agreement for numeric message templates.
/// Returns `null` when [message] has no dedicated plural rule or count is
/// non-numeric, allowing fallback to the static [russian] map.
String? translateRussianPlural(String message, List<Object?> values) {
  if (values.isEmpty) return null;

  int? countAt(int index) =>
      index < values.length ? _parseCount(values[index]) : null;

  switch (message) {
    case 'Resets in {0}d {1}h':
      final d = countAt(0);
      final h = countAt(1);
      if (d == null || h == null) return null;
      final dWord = russianPlural(d, one: 'день', few: 'дня', many: 'дней');
      final hWord = russianPlural(h, one: 'час', few: 'часа', many: 'часов');
      return 'Сброс через $d $dWord $h $hWord';
    case 'Resets in {0}h {1}m':
      final h = countAt(0);
      final m = countAt(1);
      if (h == null || m == null) return null;
      final hWord = russianPlural(h, one: 'час', few: 'часа', many: 'часов');
      final mWord = russianPlural(m, one: 'минуту', few: 'минуты', many: 'минут');
      return 'Сброс через $h $hWord $m $mWord';
    case 'Resets in {0}m':
      final m = countAt(0);
      if (m == null) return null;
      final mWord = russianPlural(m, one: 'минуту', few: 'минуты', many: 'минут');
      return 'Сброс через $m $mWord';
    case '{0}m ago':
      final m = countAt(0);
      if (m == null) return null;
      final mWord = russianPlural(m, one: 'минуту', few: 'минуты', many: 'минут');
      return '$m $mWord назад';
    case '{0}h ago':
      final h = countAt(0);
      if (h == null) return null;
      final hWord = russianPlural(h, one: 'час', few: 'часа', many: 'часов');
      return '$h $hWord назад';
    case '{0}d ago':
      final d = countAt(0);
      if (d == null) return null;
      final dWord = russianPlural(d, one: 'день', few: 'дня', many: 'дней');
      return '$d $dWord назад';
    case ' · {0} steps':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'шаг', few: 'шага', many: 'шагов');
      return ' · $n $word';
    case 'Started from parent conversation ({0} steps)':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'шаг', few: 'шага', many: 'шагов');
      return 'Начато из родительского разговора ($n $word)';
    case '{0} file changed':
    case '{0} files changed':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'Изменён', few: 'Изменено', many: 'Изменено');
      final word = russianPlural(n, one: 'файл', few: 'файла', many: 'файлов');
      return '$verb $n $word';
    case 'edited {0} file':
    case 'edited {0} files':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'изменён', few: 'изменено', many: 'изменено');
      final word = russianPlural(n, one: 'файл', few: 'файла', many: 'файлов');
      return '$verb $n $word';
    case 'read {0} file':
    case 'read {0} files':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'прочитан', few: 'прочитано', many: 'прочитано');
      final word = russianPlural(n, one: 'файл', few: 'файла', many: 'файлов');
      return '$verb $n $word';
    case 'ran {0} command':
    case 'ran {0} commands':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'выполнена', few: 'выполнены', many: 'выполнено');
      final word = russianPlural(n, one: 'команда', few: 'команды', many: 'команд');
      return '$verb $n $word';
    case '{0} task running':
    case '{0} tasks running':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'Выполняется', few: 'Выполняются', many: 'Выполняется');
      final word = russianPlural(n, one: 'задача', few: 'задачи', many: 'задач');
      return '$verb $n $word';
    case '{0} conversations':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'разговор', few: 'разговора', many: 'разговоров');
      return '$n $word';
    case 'Total worked ({0} turns): {1}':
      final n = countAt(0);
      if (n == null || values.length < 2) return null;
      final word = russianPlural(n, one: 'ход', few: 'хода', many: 'ходов');
      return 'Всего в работе ($n $word): ${values[1]}';
    case 'Full turn ({0} LLM calls):':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'вызов', few: 'вызова', many: 'вызовов');
      return 'Полный ход ($n $word LLM):';
    case '{0} conversations in this project':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'разговор', few: 'разговора', many: 'разговоров');
      return '$n $word в этом проекте';
    case '{0} nodes':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'узел', few: 'узла', many: 'узлов');
      return '$n $word';
    case 'Account Cluster ({0} nodes)':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'узел', few: 'узла', many: 'узлов');
      return 'Кластер аккаунтов ($n $word)';
    case 'Launch {0} Nodes':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'узел', few: 'узла', many: 'узлов');
      return 'Запустить $n $word';
    case '+{0} more line':
    case '+{0} more lines':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'строка', few: 'строки', many: 'строк');
      return '+ ещё $n $word';
    case '+ {0} more fields':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'поле', few: 'поля', many: 'полей');
      return '+ ещё $n $word';
    case '{0} handler in hooks.json':
    case '{0} handlers in hooks.json':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'обработчик', few: 'обработчика', many: 'обработчиков');
      return '$n $word в hooks.json';
    case '{0} accounts':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'аккаунт', few: 'аккаунта', many: 'аккаунтов');
      return '$n $word';
    case '{0} attachment(s)':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'вложение', few: 'вложения', many: 'вложений');
      return '$n $word';
    case '{0} attachments exceed 15 MB limit':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'вложение превышает', few: 'вложения превышают', many: 'вложений превышают');
      return '$n $word лимит 15 МБ';
    case 'Skipped {0} duplicate attachments':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'Пропущено', few: 'Пропущены', many: 'Пропущено');
      final word = russianPlural(n, one: 'дублирующееся вложение', few: 'дублирующихся вложения', many: 'дублирующихся вложений');
      return '$verb $n $word';
    case 'Could not read {0} selected files':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'выбранный файл', few: 'выбранных файла', many: 'выбранных файлов');
      return 'Не удалось прочитать $n $word';
    case '{0} plugin update available':
    case '{0} plugin updates available':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'Доступно', few: 'Доступны', many: 'Доступно');
      final word = russianPlural(n, one: 'обновление плагина', few: 'обновления плагинов', many: 'обновлений плагинов');
      return '$verb $n $word';
    case '{0} SSH host configured':
    case '{0} SSH hosts configured':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'Настроен', few: 'Настроены', many: 'Настроено');
      final word = russianPlural(n, one: 'SSH-хост', few: 'SSH-хоста', many: 'SSH-хостов');
      return '$verb $n $word';
    case '{0} tools':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'инструмент', few: 'инструмента', many: 'инструментов');
      return '$n $word';
    case '{0} tools · {1}':
      final n = countAt(0);
      if (n == null || values.length < 2) return null;
      final word = russianPlural(n, one: 'инструмент', few: 'инструмента', many: 'инструментов');
      return '$n $word · ${values[1]}';
    case '{0} tokens':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'токен', few: 'токена', many: 'токенов');
      return '${values[0]} $word';
    case '{0} hits':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'совпадение', few: 'совпадения', many: 'совпадений');
      return '$n $word';
    case '{0} installs':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'установка', few: 'установки', many: 'установок');
      return '${values[0]} $word';
    case '{0} pixels':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'пиксель', few: 'пикселя', many: 'пикселей');
      return '$n $word';
    case 'Showing latest {0} messages':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'сообщение', few: 'сообщения', many: 'сообщений');
      return 'Показаны последние $n $word';
    case 'Show {0} breakdown':
    case 'Show {0} breakdowns':
      final n = countAt(0);
      if (n == null) return null;
      final word = russianPlural(n, one: 'раздел', few: 'раздела', many: 'разделов');
      return 'Показать расшифровку ($n $word)';
    case 'Changelog: v{0} → v{1} ({2} release)':
    case 'Changelog: v{0} → v{1} ({2} releases)':
      final n = countAt(2);
      if (n == null || values.length < 3) return null;
      final word = russianPlural(n, one: 'релиз', few: 'релиза', many: 'релизов');
      return 'Изменения: v${values[0]} → v${values[1]} ($n $word)';
    case 'Changes between v{0} and v{1} ({2} release)':
    case 'Changes between v{0} and v{1} ({2} releases)':
      final n = countAt(2);
      if (n == null || values.length < 3) return null;
      final word = russianPlural(n, one: 'релиз', few: 'релиза', many: 'релизов');
      return 'Изменения между v${values[0]} и v${values[1]} ($n $word)';
    case 'are {0} unmerged worktrees':
      final n = countAt(0);
      if (n == null) return null;
      final verb = russianPlural(n, one: 'остался', few: 'остались', many: 'осталось');
      final adj = russianPlural(n, one: 'неслитый', few: 'неслитых', many: 'неслитых');
      return '$verb $n $adj worktree';
    default:
      return null;
  }
}

// English source messages with positional placeholders for runtime values.
const russian = <String, String>{
  'Resets soon': 'Скоро сбросится',
  'Resets at {0}': 'Сброс в {0}',
  'Resets tomorrow, {0}': 'Сброс завтра в {0}',
  'Resets {0}, {1}': 'Сброс {0} в {1}',
  'Resets in {0}d {1}h': 'Сброс через {0} д {1} ч',
  'Resets in {0}h {1}m': 'Сброс через {0} ч {1} мин',
  'Resets in <1m': 'Сброс менее чем через минуту',
  'Resets in {0}m': 'Сброс через {0} мин',
  '5h limit': 'Лимит 5 ч',
  'Default account': 'Аккаунт по умолчанию',
  'Default (Fola)': 'По умолчанию (Fola)',
  'Clear and friendly': 'Чистый и дружелюбный',
  'Confident and clear': 'Уверенный и чёткий',
  'Warm and engaging': 'Тёплый и живой',
  'Warm and approachable': 'Тёплый и располагающий',
  'Deep and velvety': 'Глубокий и бархатистый',
  'Light and precise': 'Лёгкий и точный',
  'Open Repultion': 'Открыть Repultion',
  'Quit Repultion': 'Выйти из Repultion',
  'Repultion — Confirmation needed': 'Repultion — требуется подтверждение',
  'Agent is waiting for your confirmation': 'Агент ждёт вашего подтверждения',
  'Agent completed response': 'Агент завершил ответ',
  'Notifications are active': 'Уведомления включены',
  'starting': 'запускается',
  'running': 'работает',
  'stopped': 'остановлен',
  'error': 'ошибка',
  'Stopped': 'Остановлен',
  'Starting': 'Запускается',
  'Errored': 'Ошибка',
  'Backoff': 'Пауза перед повтором',
  'Windows Installer': 'Установщик Windows',
  'Windows Portable': 'Портативная Windows',
  'Linux Portable': 'Портативная Linux',
  'Arch Package': 'Пакет Arch',
  'Manual Download': 'Ручная загрузка',
  'Transcribing speech…': 'Распознавание речи…',
  'Preparing download…': 'Подготовка загрузки…',
  'Extracting speech engine…': 'Распаковка движка распознавания речи…',
  'Checking for Repultion updates…': 'Проверка обновлений Repultion…',
  'Verifying SHA-256 checksum…': 'Проверка контрольной суммы SHA-256…',
  'Verifying update signature and SHA-256 checksum…':
      'Проверка подписи обновления и контрольной суммы SHA-256…',
  'Preparing update installation…': 'Подготовка установки обновления…',
  'Language server is not running.': 'Сервер language_server не запущен.',
  'Start language_server first before signing in.':
      'Сначала запустите language_server, затем войдите.',
  'File changed on disk. Compare with your edits before saving.':
      'Файл изменился на диске. Сравните с вашими правками перед сохранением.',
  'No active workspace': 'Нет активной рабочей области',
  'Cannot send an empty message without valid attachments.':
      'Нельзя отправить пустое сообщение без корректных вложений.',
  'Voice text added to the current draft':
      'Распознанный текст добавлен в текущий черновик',
  'Created': 'Создан',
  'Deleted': 'Удалён',
  'Artifact': 'Артефакт',
  'Write File': 'Запись файла',
  'Create File': 'Создание файла',
  'List Directory': 'Список файлов',
  'Read File': 'Чтение файла',
  'Run Command': 'Запуск команды',
  'MCP Tool': 'Инструмент MCP',
  'Choose the language of the Repultion interface.':
      'Выберите язык интерфейса Repultion.',
  '{0} handler in hooks.json': '{0} обработчик в hooks.json',
  '{0} handlers in hooks.json': '{0} обработчиков в hooks.json',
  ' (failover)': ' (резервный переход)',
  ' (lowest)': ' (минимальный)',
  ' for {0}': ' для {0}',
  ' · {0} steps': ' · {0} шагов',
  '"{0}" is an executable file or script. Opening it externally may run arbitrary code on your computer.\n\n{1}':
      '«{0}» — исполняемый файл или скрипт. Открытие во внешней программе может выполнить произвольный код на вашем компьютере.\n\n{1}',
  '(Custom slices)': '(Свои подзадачи)',
  '+ New': '+ Новый',
  '+ {0} more fields': '+ ещё {0} полей',
  '+{0} more line': '+ ещё {0} строка',
  '+{0} more lines': '+ ещё {0} строк',
  '0 matches': '0 совпадений',
  '1 conversation': '1 разговор',
  '1 conversation in this project': '1 разговор в этом проекте',
  '1 node': '1 узел',
  '5-hour limit': '5-часовой лимит',
  '@Preview functions ({0})': 'Функции @Preview ({0})',
  'A new Antigravity update is available.':
      'Доступно обновление Antigravity.',
  'ADB Devices ({0}) · AVDs ({1})': 'Устройства ADB ({0}) · AVD ({1})',
  'API key': 'API-ключ',
  'API key / token': 'API-ключ / токен',
  'API model': 'Модель API',
  'API presets': 'Пресеты API',
  'Accept': 'Принять',
  'Accept file': 'Принять файл',
  'Accepted': 'Принято',
  'Accepted (click to unmark)': 'Принято (нажмите, чтобы снять отметку)',
  'Account': 'Аккаунт',
  'Account & Authentication': 'Аккаунт и вход',
  'Account Cluster': 'Кластер аккаунтов',
  'Account Cluster ({0} nodes)': 'Кластер аккаунтов ({0} узлов)',
  'Account Workers ({0})': 'Воркеры аккаунтов ({0})',
  'Account settings': 'Настройки аккаунта',
  'Accounts': 'Аккаунты',
  'Action requires approval': 'Действие требует подтверждения',
  'Actions': 'Действия',
  'Active': 'Активен',
  'Active / Waiting': 'Активные / ждут',
  'Active MCP App': 'Активное MCP-приложение',
  'Active on disk (1) — patched externally without backup; switch to a clean version to revert to 0.':
      'Активен на диске (1) — пропатчен извне без резервной копии; переключитесь на чистую версию для отката на 0.',
  'Active on disk (1) — turn off and {0} server to restore original (0).':
      'Активен на диске (1) — отключите и {0} сервер для возврата оригинала (0).',
  'Active terminal ({0}) output': 'Вывод активного терминала ({0})',
  'Active · Reset': 'Активен · Сбросить',
  'Add': 'Добавить',
  'Add Context': 'Добавить контекст',
  'Add Folder': 'Добавить папку',
  'Add account': 'Добавить аккаунт',
  'Add account (Pro / Google)': 'Добавить аккаунт (Pro / Google)',
  'Add another account (Google / Pro)':
      'Добавить ещё аккаунт (Google / Pro)',
  'Add context': 'Добавить контекст',
  'Add folder to context': 'Добавить папку в контекст',
  'Add to Chat': 'Добавить в чат',
  'Add to Context': 'Добавить в контекст',
  'Add to {0}': 'Добавить в «{0}»',
  'Added cluster result to chat input':
      'Результат кластера добавлен в поле ввода',
  'Added comment on line {0} to chat draft':
      'Комментарий к строке {0} добавлен в черновик',
  'Added review comment on {0} to chat draft':
      'Комментарий по {0} добавлен в черновик',
  'Added selection comment to chat draft':
      'Комментарий к выделению добавлен в черновик',
  'Adding plugin': 'Добавление плагина',
  'Adding…': 'Добавление…',
  'Advanced Settings ({0} logs)': 'Расширенные настройки ({0} логов)',
  'After': 'После',
  'Agent Edits': 'Правки агента',
  'Agent completed task': 'Агент завершил задачу',
  'Agent edits ({0})': 'Правки агента ({0})',
  'Agents ({0})': 'Агенты ({0})',
  'Alert when an active agent run finishes responding.':
      'Уведомлять, когда агент завершает ответ.',
  'Alert when the agent is waiting for your confirmation.':
      'Уведомлять, когда агент ждёт вашего подтверждения.',
  'All': 'Все',
  'All conversations': 'Все разговоры',
  'Allow': 'Разрешить',
  'Allow overage usage with Google AI Credits when plan quota is exhausted.':
      'Разрешить использование Google AI Credits сверх лимита тарифа.',
  'Allow replacing disk version': 'Разрешить замену файла на диске',
  'Analyzed': 'Проанализирован',
  'Antigravity server is offline': 'Сервер Antigravity не в сети',
  'App update error': 'Ошибка обновления приложения',
  'Appearance': 'Внешний вид',
  'Application': 'Приложение',
  'Applies to code blocks, diffs, and terminal.':
      'Применяется к блокам кода, diff и терминалу.',
  'Apply Theme': 'Применить тему',
  'Artifacts': 'Артефакты',
  'Ask': 'Спрашивать',
  'Ask a quick question without interrupting the main conversation.':
      'Задать быстрый вопрос, не прерывая основной разговор.',
  'Ask a side question without interrupting the main chat.':
      'Задайте побочный вопрос, не прерывая основной чат.',
  'Ask a side question…': 'Задайте побочный вопрос…',
  'Ask anything, @ to mention, / for actions':
      'Спросите что угодно, @ для ссылок, / для команд',
  'Ask how to use, configure, or troubleshoot Google Antigravity.':
      'Спросить о настройке, использовании и устранении проблем Google Antigravity.',
  'Assigned sub-task for {0}…': 'Назначенная подзадача для {0}…',
  'Attach a detached read-only worktree copy to workers':
      'Подключать воркерам отдельную worktree-копию только для чтения',
  'Attach image or file': 'Прикрепить изображение или файл',
  'Attach workspace': 'Подключить рабочую область',
  'Attachment exceeds 15 MB limit': 'Вложение превышает лимит 15 МБ',
  'Auto': 'Авто',
  'Executor model': 'Модель-исполнитель',
  'Executor model for plan & execute orchestration':
      'Модель-исполнитель для оркестрации планирования и выполнения',
  'Auto-Split': 'Авторазбиение',
  'Auto-failover': 'Автопереключение',
  'Auto-failover: reassigning rate-limited slices to healthy nodes…':
      'Автопереключение: переназначение задач с ограниченных узлов на свободные…',
  'Auto-sleep idle pool workers': 'Автосон простаивающих воркеров',
  'Auto-sleep: 15 min idle': 'Автосон: через 15 мин простоя',
  'Auto-sleep: 5 min idle': 'Автосон: через 5 мин простоя',
  'Auto-sleep: Immediately after run': 'Автосон: сразу после запуска',
  'Auto-sleep: Off': 'Автосон: выкл',
  'Auto-start language_server': 'Автозапуск language_server',
  'Automatic desktop updates from GitHub Releases.':
      'Автоматические обновления приложения из GitHub Releases.',
  'Automatically decide if commands run.':
      'Автоматически решать, запускать ли команды.',
  'Automatically load remote Markdown images':
      'Автоматически загружать внешние изображения в Markdown',
  'Automation ({0})': 'Автоматизация ({0})',
  'Automations': 'Автоматизации',
  'Available Models ({0})': 'Доступные модели ({0})',
  'Back': 'Назад',
  'Back to Plugins': 'К плагинам',
  'Back to models': 'К моделям',
  'Backend up to date (v{0})': 'Бэкенд актуален (v{0})',
  'Backend update': 'Обновление бэкенда',
  'Backend update available: v{0}': 'Доступно обновление бэкенда: v{0}',
  'Backend update available: v{0} → v{1}':
      'Доступно обновление бэкенда: v{0} → v{1}',
  'Backend update available: {0}': 'Доступно обновление бэкенда: {0}',
  'Backend update available: {0} → {1}':
      'Доступно обновление бэкенда: {0} → {1}',
  'Backend updates & versions': 'Обновления и версии бэкенда',
  'Backends folder': 'Папка бэкендов',
  'Background Tasks': 'Фоновые задачи',
  'Background task running': 'Выполняется фоновая задача',
  'Generating response': 'Генерирует ответ',
  'Generating response…': 'Генерирует ответ…',
  'Has unsent draft': 'Есть неотправленный черновик',
  'Bad response': 'Плохой ответ',
  'Before': 'До',
  'Binary': 'Бинарный',
  'Binary content unchanged': 'Бинарное содержимое не изменилось',
  'Binary file added': 'Добавлен бинарный файл',
  'Binary file changed': 'Изменён бинарный файл',
  'Binary file removed': 'Удалён бинарный файл',
  'Binary path': 'Путь к бинарнику',
  'Blocked in Read-Only mode: {0}': 'Заблокировано в режиме чтения: {0}',
  'Board ({0})': 'Доска ({0})',
  'Board ({0}+)': 'Доска ({0}+)',
  'Booting account workers in parallel…':
      'Параллельный запуск воркеров аккаунтов…',
  'Booting…': 'Запуск…',
  'Branch: {0} (staged: {1}, modified: {2})':
      'Ветка: {0} (в индексе: {1}, изменено: {2})',
  'Broadcast': 'Рассылка',
  'Browse Marketplace': 'Открыть каталог',
  'Browser': 'Браузер',
  'Browser & Billing': 'Браузер и оплата',
  'Browser subagent': 'Субагент браузера',
  'Built-in': 'Встроенный',
  'Built-in plugins cannot be uninstalled; disable them instead.':
      'Встроенные плагины нельзя удалить — их можно только отключить.',
  'Built-in plugins ship with Antigravity and cannot be uninstalled. Toggle the switch to disable.':
      'Встроенные плагины входят в состав Antigravity и не удаляются. Используйте переключатель для отключения.',
  'Bundle': 'Пакет',
  'Cancel': 'Отмена',
  'Cancel queued message': 'Отменить сообщение в очереди',
  'Cancel sign-in': 'Отменить вход',
  'Canceling': 'Отмена…',
  'Cancellation in progress…': 'Отмена…',
  'Cancelled': 'Отменено',
  'Cancelling…': 'Отмена…',
  'Capsule: {0}': 'Capsule: {0}',
  'Capture screen': 'Снимок экрана',
  'Changelog: v{0}': 'Изменения: v{0}',
  'Changelog: v{0} → v{1} ({2} release)':
      'Изменения: v{0} → v{1} ({2} релиз)',
  'Changelog: v{0} → v{1} ({2} releases)':
      'Изменения: v{0} → v{1} ({2} релизов)',
  'Changes & Diffs': 'Изменения и diff',
  'Changes ({0})': 'Изменения ({0})',
  'Changes between v{0} and v{1} ({2} release)':
      'Изменения между v{0} и v{1} ({2} релиз)',
  'Changes between v{0} and v{1} ({2} releases)':
      'Изменения между v{0} и v{1} ({2} релизов)',
  'Chat': 'Чат',
  'Chat Display': 'Отображение чата',
  'Check Backend Updates': 'Проверить обновления бэкенда',
  'Check antigravity.google releases & changelog':
      'Проверить релизы и список изменений antigravity.google',
  'Check for updates': 'Проверить обновления',
  'Check updates': 'Проверить обновления',
  'Checking for updates…': 'Проверка обновлений…',
  'Checking…': 'Проверка…',
  'Checkout {0}': 'Переключиться на {0}',
  'Chinese': 'Китайский',
  'Choose the offline speech recognition model.':
      'Выберите локальную модель распознавания речи.',
  'Choose when Repultion alerts you.':
      'Выберите, когда Repultion должен присылать уведомления.',
  'Choose which key sends a message in the chat composer.':
      'Выберите клавишу для отправки сообщения в чате.',
  'Clean worktrees': 'Очистить worktree',
  'Clear': 'Очистить',
  'Clear run': 'Очистить запуск',
  'Clear search': 'Очистить поиск',
  'Click Refresh or switch to this account to check its limits.':
      'Нажмите «Обновить» или переключитесь на этот аккаунт, чтобы проверить лимиты.',
  'Close': 'Закрыть',
  'Close Split View': 'Закрыть разделённый вид',
  'Close find and replace': 'Закрыть поиск и замену',
  'Close inline diff': 'Закрыть встроенный diff',
  'Close panel': 'Закрыть панель',
  'Close search': 'Закрыть поиск',
  'Close search (Esc)': 'Закрыть поиск (Esc)',
  'Close settings (Esc)': 'Закрыть настройки (Esc)',
  'Close settings / return to chat': 'Закрыть настройки / вернуться в чат',
  'Close split file view': 'Закрыть разделённый просмотр файла',
  'Close {0}': 'Закрыть {0}',
  'Cloud': 'Облако',
  'Cloud conversation': 'Облачный разговор',
  'Cloud sandbox backend': 'Облачная песочница',
  'Cluster & Swarm': 'Кластер и Swarm',
  'Cluster run cancelled': 'Запуск кластера отменён',
  'Cluster run complete': 'Запуск кластера завершён',
  'Cluster run complete ({0})': 'Запуск кластера завершён ({0})',
  'Cluster run finished with errors': 'Запуск кластера завершён с ошибками',
  'Cobalt': 'Кобальт',
  'Code font size': 'Размер шрифта кода',
  'Collapse all files': 'Свернуть все файлы',
  'Collapse command': 'Свернуть команду',
  'Collapse and expand this file to reload its diff.':
      'Сверните и разверните этот файл, чтобы перезагрузить diff.',
  'Collapse folder': 'Свернуть папку',
  'Collapse image diff': 'Свернуть сравнение изображений',
  'Collapse sidebar (Ctrl+B)': 'Свернуть сайдбар (Ctrl+B)',
  'Collapse unchanged lines': 'Свернуть неизменённые строки',
  'Command': 'Команда',
  'Command allowlist': 'Разрешённые команды',
  'Command auto-execution': 'Автовыполнение команд',
  'Command denylist': 'Запрещённые команды',
  'Command palette': 'Палитра команд',
  'Commands always blocked from execution.':
      'Команды, выполнение которых всегда заблокировано.',
  'Commands always permitted without confirmation.':
      'Команды, всегда разрешённые без подтверждения.',
  'Comment on line {0}': 'Комментарий к строке {0}',
  'Comment on line {0} for agent…': 'Комментарий агенту к строке {0}…',
  'Comment on original line {0}': 'Комментарий к исходной строке {0}',
  'Comment on original line {0} for agent…':
      'Комментарий агенту к исходной строке {0}…',
  'Commit': 'Коммит',
  'Commit & Git options': 'Коммит и параметры Git',
  'Commit Changes': 'Закоммитить изменения',
  'Commit changes…': 'Закоммитить изменения…',
  'Commit message…': 'Сообщение коммита…',
  'Compact': 'Компактный',
  'Compacted since the last response; counts update after the next one.':
      'Контекст сжат после последнего ответа; счётчики обновятся после следующего.',
  'Compacting': 'Сжатие контекста',
  'Compacting · {0}': 'Сжатие контекста · {0}',
  'Completed': 'Завершено',
  'Component details unavailable from preview.':
      'Подробности о компонентах недоступны из превью.',
  'Components': 'Компоненты',
  'Compose Preview': 'Превью Compose',
  'Compute Nodes': 'Вычислительные узлы',
  'Computing diff…': 'Вычисление diff…',
  'Conduct structured planning and create an implementation plan before editing.':
      'Провести планирование и составить план реализации до правок.',
  'Configure agent execution, queued message delivery, and permissions.':
      'Настройка работы агента, очереди сообщений и разрешений.',
  'Configure when follow-up messages are delivered to the running agent.':
      'Когда доставлять следующие сообщения работающему агенту.',
  'Configured': 'Настроено',
  'Connect': 'Подключить',
  'Connect host…': 'Подключить хост…',
  'Connect over SSH': 'Подключить по SSH',
  'Connect to SSH Host': 'Подключиться к SSH-хосту',
  'Connect to SSH Host…': 'Подключиться к SSH-хосту…',
  'Connect to an SSH host first.': 'Сначала подключитесь к SSH-хосту.',
  'Connect to an SSH host to open a remote folder.':
      'Подключитесь к SSH-хосту, чтобы открыть удалённую папку.',
  'Connect to language_server': 'Подключиться к language_server',
  'Connect {0}': 'Подключить {0}',
  'Connected': 'Подключено',
  'Connected Accounts': 'Подключённые аккаунты',
  'Connecting to Antigravity…': 'Подключение к Antigravity…',
  'Connecting to {0}…': 'Подключение к {0}…',
  'Connect…': 'Подключить…',
  'Context': 'Контекст',
  'Context Window': 'Контекстное окно',
  'Context window: {0} used / {1} max ({2} left)':
      'Контекстное окно: использовано {0} из {1} (осталось {2})',
  'Continue in Chat': 'Продолжить в чате',
  'Controls the actions the agent can take.':
      'Определяет, какие действия разрешены агенту.',
  'Controls whether the agent can make outbound network requests.':
      'Разрешает или запрещает агенту исходящие сетевые запросы.',
  'Conversation actions': 'Действия с разговором',
  'Conversation copied as Markdown': 'Разговор скопирован как Markdown',
  'Conversation only': 'Только разговор',
  'Conversation title…': 'Название разговора…',
  'Conversation width': 'Ширина разговора',
  'Conversations': 'Разговоры',
  'Copied': 'Скопировано',
  'Copy': 'Копировать',
  'Copy LaTeX': 'Копировать LaTeX',
  'Copy Path': 'Копировать путь',
  'Copy all': 'Копировать всё',
  'Copy as Markdown': 'Копировать как Markdown',
  'Copy command': 'Копировать команду',
  'Copy file path': 'Копировать путь к файлу',
  'Copy link': 'Копировать ссылку',
  'Copy message': 'Копировать сообщение',
  'Copy output': 'Копировать вывод',
  'Copy path': 'Копировать путь',
  'Copy response': 'Копировать ответ',
  'Copy result': 'Копировать результат',
  'Could not compute diff for {0}.': 'Не удалось вычислить diff для {0}.',
  'Could not compute diff.': 'Не удалось вычислить diff.',
  'Could not compute this Git diff.': 'Не удалось вычислить этот Git diff.',
  'Could not decode image preview': 'Не удалось декодировать превью изображения',
  'Could not generate commit message: {0}':
      'Не удалось сгенерировать сообщение коммита: {0}',
  'Could not load folder · Retry': 'Не удалось загрузить папку · Повторить',
  'Could not load this Git diff.': 'Не удалось загрузить этот Git diff.',
  'Could not open file picker': 'Не удалось открыть выбор файла',
  'Could not open folder picker': 'Не удалось открыть выбор папки',
  'Could not parse notebook JSON: {0}':
      'Не удалось разобрать JSON ноутбука: {0}',
  'Could not read selected file': 'Не удалось прочитать выбранный файл',
  'Could not read {0} selected files': 'Не удалось прочитать {0} выбранных файлов',
  'Could not start AVD: {0}': 'Не удалось запустить AVD: {0}',
  'Create': 'Создать',
  'Create Branch': 'Создать ветку',
  'Create New Project': 'Создать новый проект',
  'Create Project': 'Создать проект',
  'Create branch {0}': 'Создать ветку {0}',
  'Create via /schedule': 'Создать через /schedule',
  'Create, customize, or apply a UI theme plugin.':
      'Создать, настроить или применить плагин темы интерфейса.',
  'Create, fix, or explain rules, skills, plugins, hooks, and MCP configs.':
      'Создать, исправить или объяснить правила, навыки, плагины, хуки и конфиги MCP.',
  'Creates a remote project in your Antigravity cloud workspace.':
      'Создаёт удалённый проект в облачной рабочей области Antigravity.',
  'Cron schedule (5-field)': 'Расписание cron (5 полей)',
  'Ctrl+Shift+Tab moves focus out of the editor':
      'Ctrl+Shift+Tab выводит фокус из редактора',
  'Custom': 'Свой',
  'Custom Models': 'Пользовательские модели',
  'Add custom model': 'Добавить свою модель',
  'Edit custom model': 'Изменить свою модель',
  'Remove custom model': 'Удалить свою модель',
  'Display name': 'Отображаемое имя',
  'Model name': 'Имя модели',
  'Base model (optional)': 'Базовая модель (необязательно)',
  'A custom model with this name already exists.':
      'Пользовательская модель с таким названием уже существует.',
  'No custom models configured yet.': 'Пользовательские модели пока не добавлены.',
  'Best of N': 'Best of N',
  'Best of N ({0})': 'Best of N ({0})',
  'Compare responses from multiple models':
      'Сравнить ответы нескольких моделей',
  'Custom Subagents': 'Пользовательские субагенты',
  'Custom binary path': 'Свой путь к бинарнику',
  'Custom sherpa-onnx-offline path': 'Свой путь к sherpa-onnx-offline',
  'Customizations': 'Настройки агента',
  'Customizations ({0})': 'Настройки агента ({0})',
  'Customize Sections': 'Настроить разделы',
  'Customize theme mode, dynamic color, and chat presentation.':
      'Тема, динамический цвет и отображение чата.',
  'Dark': 'Тёмная',
  'Default': 'По умолчанию',
  'Default Execution Target': 'Среда выполнения по умолчанию',
  'Delegate web browsing, UI verification, and debugging to the browser subagent.':
      'Делегировать работу в браузере, проверку UI и отладку браузерному субагенту.',
  'Delete': 'Удалить',
  'Delete Project': 'Удалить проект',
  'Delete conversation': 'Удалить разговор',
  'Delete conversation?': 'Удалить разговор?',
  'Delete model': 'Удалить модель',
  'Delete model?': 'Удалить модель?',
  'Delete project?': 'Удалить проект?',
  'Delete untracked file?': 'Удалить неотслеживаемый файл?',
  'Deny': 'Запретить',
  'Deploy a collaborative multi-agent team for large projects.':
      'Запустить команду агентов для крупных проектов.',
  'Design, create, or troubleshoot a scheduled background automation.':
      'Спроектировать, создать или отладить фоновую автоматизацию по расписанию.',
  'Details': 'Подробности',
  'Detected local WSL distributions on this machine.':
      'Обнаруженные локальные дистрибутивы WSL на этом компьютере.',
  'Device Hub': 'Центр устройств',
  'Device Hub & Compose Preview': 'Центр устройств и превью Compose',
  'Device name': 'Имя устройства',
  'Diagram': 'Диаграмма',
  'Dictate messages using an offline speech model or an OpenAI-compatible API.':
      'Диктуйте сообщения с локальной моделью речи или OpenAI-совместимым API.',
  'Diff exceeds the Review size limit. Showing file excerpts.':
      'Diff превышает лимит Review. Показаны фрагменты файлов.',
  'Diff: {0}': 'Diff: {0}',
  'Dirty or unmerged worktrees will stay on disk in Tracked Worktrees until you merge or force clean them.':
      'Изменённые или неслитые worktree останутся на диске в «Отслеживаемых worktree» до слияния или принудительной очистки.',
  'Disable MCP server': 'Отключить MCP-сервер',
  'Disable plugin': 'Отключить плагин',
  'Disabled': 'Отключён',
  'Disabled by policy': 'Отключён политикой',
  'Discard': 'Отменить',
  'Discard changes': 'Отменить изменения',
  'Discard changes in {0}?': 'Отменить изменения в {0}?',
  'Discard editor changes in {0}?': 'Отменить правки редактора в {0}?',
  'Discard worktree?': 'Удалить worktree?',
  'Discard {0}': 'Отменить {0}',
  'Disconnect': 'Отключить',
  'Disconnect SSH host': 'Отключить SSH-хост',
  'Dismiss': 'Скрыть',
  'Dismiss error': 'Скрыть ошибку',
  'Dismiss message': 'Скрыть сообщение',
  'Display collapsible Thought process timers in replies.':
      'Показывать сворачиваемые блоки размышлений в ответах.',
  'Display language': 'Язык интерфейса',
  'Display remaining context window usage in the chat header.':
      'Показывать остаток контекстного окна в заголовке чата.',
  'Docs': 'Документация',
  'Done': 'Готово',
  'Download Logs for Support': 'Скачать логи для поддержки',
  'Download model': 'Скачать модель',
  'Downloading local voice engine…': 'Загрузка локального движка речи…',
  'Downloading local voice model…': 'Загрузка локальной речевой модели…',
  'Duplicate of {0}': 'Дубликат {0}',
  'Eager': 'Агрессивно',
  'Edit': 'Изменить',
  'Edit & Resend Message': 'Изменить и отправить снова',
  'Edit & resend message': 'Изменить и отправить снова',
  'Edit Queued Message': 'Изменить сообщение в очереди',
  'Edit account label': 'Изменить метку аккаунта',
  'Edit queued message': 'Изменить сообщение в очереди',
  'Edit queued message…': 'Измените сообщение в очереди…',
  'Edit your message…': 'Измените сообщение…',
  'Edited': 'Изменён',
  'Editing {0}…': 'Редактирование {0}…',
  'Empty notebook.': 'Пустой ноутбук.',
  'Enable': 'Включить',
  'Enable MCP server': 'Включить MCP-сервер',
  'Enable Remote Control': 'Включить удалённое управление',
  'Enable plugin': 'Включить плагин',
  'Enabled': 'Включён',
  'Endpoint URL': 'URL эндпоинта',
  'English': 'Английский',
  'Enter API key': 'Введите API-ключ',
  'Enter a project name for the remote project.':
      'Введите название удалённого проекта.',
  'Enter a prompt.': 'Введите промпт.',
  'Enter a remote folder path on the SSH host.':
      'Введите путь к удалённой папке на SSH-хосте.',
  'Enter a single-slash absolute POSIX path (starting with /).':
      'Введите абсолютный POSIX-путь с одним ведущим слэшем (начинается с /).',
  'Enter a valid 5-field cron expression (e.g. 0 9 * * 1-5).':
      'Введите корректное 5-польное выражение cron (например, 0 9 * * 1-5).',
  'Enter a valid SSH host (e.g. user@host, host:2222, or an alias from ~/.ssh/config).':
      'Введите корректный SSH-хост (например, user@host, host:2222 или псевдоним из ~/.ssh/config).',
  'Enter an absolute POSIX path (starting with /).':
      'Введите абсолютный POSIX-путь (начинается с /).',
  'Enter commit message…': 'Введите сообщение коммита…',
  'Enter one prompt to run in parallel across all {0} selected accounts…':
      'Введите один промпт для параллельного запуска на всех {0} выбранных аккаунтах…',
  'Enter one request — Repultion splits it across {0} accounts and merges the result…':
      'Введите запрос — Repultion разобьёт его между {0} аккаунтами и объединит результат…',
  'Enter password or passphrase…': 'Введите пароль или кодовую фразу…',
  'Enter remote project name…': 'Введите название удалённого проекта…',
  'Enter response (e.g. yes)…': 'Введите ответ (например, yes)…',
  'Environment': 'Окружение',
  'Environment: {0}': 'Окружение: {0}',
  'Error': 'Ошибка',
  'Error details': 'Подробности ошибки',
  'Execution mode': 'Режим выполнения',
  'Execution targets, Cloud availability, and language_server diagnostics.':
      'Среды выполнения, доступность Cloud и диагностика language_server.',
  'Expand all files': 'Развернуть все файлы',
  'Expand all lines': 'Развернуть все строки',
  'Expand command': 'Развернуть команду',
  'Expand folder': 'Развернуть папку',
  'Expand panel': 'Развернуть панель',
  'Expand sidebar (Ctrl+B)': 'Развернуть сайдбар (Ctrl+B)',
  'Failed': 'Ошибка',
  'Failed to create project.': 'Не удалось создать проект.',
  'Failed to load Marketplace: {0}': 'Не удалось загрузить каталог: {0}',
  'Failed to open folder picker: {0}': 'Не удалось открыть выбор папки: {0}',
  'Failed to save diagnostics: {0}': 'Не удалось сохранить диагностику: {0}',
  'Fast': 'Быстрый',
  'Featured': 'Рекомендуемые',
  'Fetch': 'Fetch',
  'File': 'Файл',
  'File changed on disk': 'Файл изменён на диске',
  'File changed on disk · Compare': 'Файл изменён на диске · Сравнить',
  'Filename search (click for full-text grep)':
      'Поиск по имени файла (нажмите для полнотекстового grep)',
  'Files': 'Файлы',
  'Files & Editor': 'Файлы и редактор',
  'Files changed, artifacts, tools & context summary':
      'Изменённые файлы, артефакты, инструменты и сводка контекста',
  'Fill the endpoint URL and default model for common providers.':
      'Подставить URL эндпоинта и модель по умолчанию для популярных провайдеров.',
  'Filter changes by turn': 'Фильтр изменений по ходу',
  'Filter conversations': 'Фильтр разговоров',
  'Filtered by @{0}': 'Фильтр: @{0}',
  'Find & Replace in file': 'Поиск и замена в файле',
  'Find References': 'Найти ссылки',
  'Find in chat or editor': 'Поиск в чате или редакторе',
  'Find in file…': 'Найти в файле…',
  'Finish sign-in in browser': 'Завершите вход в браузере',
  'Fixes': 'Исправления',
  'Focus': 'Фокус',
  'Folder': 'Папка',
  'Force clean': 'Очистить принудительно',
  'Force clean worktrees?': 'Принудительно очистить worktree?',
  'Fork': 'Форк',
  'Fork conversation': 'Форкнуть разговор',
  'French': 'Французский',
  'From plugin {0}': 'Из плагина {0}',
  'From settings': 'Из настроек',
  'Full': 'Полная',
  'Full interface for coding, developer tools, and managing agents.':
      'Полный интерфейс для разработки, инструментов и управления агентами.',
  'Full-text grep mode (click for filename search)':
      'Полнотекстовый поиск grep (нажмите для поиска по имени файла)',
  'General': 'Основные',
  'Generate commit message': 'Сгенерировать сообщение коммита',
  'Generate message': 'Сгенерировать',
  'German': 'Немецкий',
  'Git cannot restore {0}.': 'Git не может восстановить {0}.',
  'Global': 'Глобальный',
  'Go to Definition': 'Перейти к определению',
  'Goal': 'Цель',
  'Goals': 'Цели',
  'Good response': 'Хороший ответ',
  'Good to see you, {0}. What\'s next?': 'Рад видеть, {0}. Что дальше?',
  'Good to see you. What\'s next?': 'Рад видеть. Что дальше?',
  'Graphite': 'Графит',
  'Grep text across workspace…': 'Искать текст по рабочей области…',
  'Hide Agent Edits sidebar': 'Скрыть панель правок агента',
  'Hide breakdown': 'Скрыть расшифровку',
  'Hide details': 'Скрыть подробности',
  'Hide empty projects': 'Скрыть пустые проекты',
  'Hide secret': 'Скрыть секрет',
  'Home': 'Главная',
  'Homepage': 'Сайт',
  'Hooks': 'Хуки',
  'Hooks (hooks.json)': 'Хуки (hooks.json)',
  'Host or user@hostname': 'Хост или user@hostname',
  'Hosts discovered in ~/.ssh/config or connect directly by user@host.':
      'Хосты из ~/.ssh/config или прямое подключение через user@host.',
  'How aggressively the agent runs terminal commands.':
      'Насколько свободно агент запускает команды в терминале.',
  'Hunk {0}': 'Фрагмент {0}',
  'Hunk {0} is out of date in {1}': 'Фрагмент {0} устарел в {1}',
  'Idle': 'Ожидание',
  'If you just installed or created this plugin, refresh to reload discovery.':
      'Если вы только что установили или создали плагин, обновите список.',
  'Image hosts can see your IP address when images load.':
      'Серверы изображений смогут видеть ваш IP-адрес при загрузке.',
  'Improvements': 'Улучшения',
  'In progress': 'Выполняется',
  'Inactive on disk (0) — applies region fix (1) to {0} before launch.':
      'Неактивен на диске (0) — применит region fix (1) к {0} перед запуском.',
  'Inactive on disk (0) — {0} server to apply region fix (1).':
      'Неактивен на диске (0) — {0} сервер для применения region fix (1).',
  'Include active terminal output': 'Включить вывод активного терминала',
  'Indigo': 'Индиго',
  'Input Box': 'Поле ввода',
  'Input device used when recording voice messages.':
      'Устройство ввода для записи голосовых сообщений.',
  'Insert @git reference': 'Вставить ссылку @git',
  'Insert new line': 'Новая строка',
  'Insert to main conversation': 'Вставить в основной разговор',
  'Inserted into main conversation': 'Вставлено в основной разговор',
  'Inspect': 'Инспектор',
  'Inspect HTML': 'Просмотр HTML',
  'Inspect live quota usage and choose your default model.':
      'Текущий расход квот и выбор модели по умолчанию.',
  'Inspector': 'Инспектор',
  'Inspector panel width': 'Ширина панели инспектора',
  'Install': 'Установить',
  'Install the local speech engine to dictate offline.':
      'Установите локальный движок речи для офлайн-диктовки.',
  'Install v{0}': 'Установить v{0}',
  'Install {0}?': 'Установить {0}?',
  'Installed': 'Установлен',
  'Installed Plugins': 'Установленные плагины',
  'Installed from the Nix store. Upgrade with:':
      'Установлено из Nix store. Обновите командой:',
  'Installed · Manage': 'Установлен · Управление',
  'Installing…': 'Установка…',
  'Interactive MCP App ready ({0}).': 'Интерактивное MCP-приложение готово ({0}).',
  'Interface Layout': 'Режим интерфейса',
  'Internet access policy': 'Доступ в интернет',
  'Interview you step by step to resolve design decisions before starting.':
      'Пошагово уточнить проектные решения перед началом работы.',
  'Invalid SSH host or destination.': 'Некорректный SSH-хост или адрес.',
  'Isolate shell commands executed by the agent (config.json).':
      'Изолировать shell-команды агента в песочнице (config.json).',
  'Japanese': 'Японский',
  'Keyboard shortcuts across Repultion.': 'Горячие клавиши в Repultion.',
  'Knowledge Work': 'Работа с текстами',
  'Label': 'Метка',
  'Language': 'Язык',
  'Language Server': 'Сервер языка',
  'Language Server Logs ({0})': 'Логи language_server ({0})',
  'Language hint passed to speech recognition.':
      'Подсказка языка для распознавания речи.',
  'Last checked {0} · {1}': 'Проверено {0} · {1}',
  'Later': 'Позже',
  'Latest': 'Последняя',
  'Latest Antigravity release: v{0}': 'Последний релиз Antigravity: v{0}',
  'Latvian': 'Латышский',
  'Launch 1 Node': 'Запустить 1 узел',
  'Launch {0} Nodes': 'Запустить {0} узлов',
  'Lead account splitting task with workspace context…':
      'Ведущий аккаунт разбивает задачу с учётом рабочей области…',
  'Leave empty to use the managed runtime':
      'Оставьте пустым для использования встроенного рантайма',
  'Light': 'Светлая',
  'Linux check: format check only (no package hash in feed).':
      'Проверка на Linux: только формат (в ленте нет хэша пакета).',
  'Load image from {0}': 'Загрузить изображение с {0}',
  'Load packages': 'Загрузить пакеты',
  'Loading': 'Загрузка',
  'Loading MCP servers': 'Загрузка MCP-серверов',
  'Loading Marketplace': 'Загрузка каталога',
  'Loading SSH hosts…': 'Загрузка SSH-хостов…',
  'Loading conversation…': 'Загрузка разговора…',
  'Loading models…': 'Загрузка моделей…',
  'Loading plugin details…': 'Загрузка сведений о плагине…',
  'Loading plugins': 'Загрузка плагинов',
  'Loading…': 'Загрузка…',
  'Local (Offline)': 'Локально (офлайн)',
  'Local machine or Cloud sandbox (ACE / Production backend).':
      'Локальный компьютер или облачная песочница (ACE / Production).',
  'Local model': 'Локальная модель',
  'Local server': 'Локальный сервер',
  'Logs': 'Логи',
  'MCP App': 'MCP-приложение',
  'MCP Configuration': 'Конфигурация MCP',
  'MCP Servers': 'MCP-серверы',
  'MCP Servers ({0})': 'MCP-серверы ({0})',
  'MCP servers: {0}': 'MCP-серверы: {0}',
  'Manage': 'Управление',
  'Manage Antigravity app settings.': 'Управление настройками Antigravity.',
  'Manage MCP servers, skills, rules & automations':
      'Управление MCP-серверами, навыками, правилами и автоматизациями',
  'Manage notification preferences in your desktop environment settings.':
      'Настройте уведомления в параметрах вашей операционной системы.',
  'Manage, enable, disable, install, or author Antigravity plugins.':
      'Управлять, включать, отключать, устанавливать и создавать плагины Antigravity.',
  'Managed by a plugin and cannot be toggled individually.':
      'Управляется плагином и не переключается отдельно.',
  'Managed by this plugin. Use the plugin switch above to enable or disable.':
      'Управляется этим плагином. Используйте переключатель плагина выше.',
  'Managed by {0} plugin. Open the plugin to enable or disable it.':
      'Управляется плагином {0}. Откройте плагин, чтобы включить или отключить.',
  'Managed directly by language_server. Use /browser in chat or install the Chrome DevTools plugin under Plugins.':
      'Управляется напрямую через language_server. Используйте /browser в чате или установите плагин Chrome DevTools в разделе «Плагины».',
  'Manual download': 'Скачать вручную',
  'Marketplace': 'Каталог',
  'Marketplace ({0})': 'Каталог ({0})',
  'Match case': 'Учитывать регистр',
  'Match whole word': 'Слово целиком',
  'Match your operating system or force Light / Dark.':
      'Следовать теме системы или задать светлую / тёмную.',
  'Math': 'Формула',
  'Maximize / Restore': 'Развернуть / восстановить',
  'Maximum reading column width for chat messages.':
      'Максимальная ширина колонки сообщений в чате.',
  'Mcp Tools': 'Инструменты MCP',
  'Mention file or folder': 'Упомянуть файл или папку',
  'Mentions': 'Упоминания',
  'Merge': 'Слить',
  'Merged': 'Слито',
  'Microphone': 'Микрофон',
  'Minimize': 'Свернуть',
  'Model': 'Модель',
  'Model: Default': 'Модель: по умолчанию',
  'Models': 'Модели',
  'Models, updates, appearance & accounts':
      'Модели, обновления, внешний вид и аккаунты',
  'Model unavailable, retrying': 'Модель недоступна, повторная попытка',
  'Model unavailable, retrying (attempt {0}/{1})':
      'Модель недоступна, повтор (попытка {0}/{1})',
  'Model unavailable, retrying in {0}s':
      'Модель недоступна, повтор через {0} с',
  'Model unavailable, retrying in {0}s (attempt {1}/{2})':
      'Модель недоступна, повтор через {0} с (попытка {1}/{2})',
  'Modified': 'Изменён',
  'Moss': 'Мох',
  'Most installed': 'Популярные',
  'Name': 'Имя',
  'Needs re-auth': 'Нужен повторный вход',
  'New': 'Новый',
  'New Conversation': 'Новый разговор',
  'New Conversation in Project': 'Новый разговор в проекте',
  'New Git Worktree': 'Новый Git Worktree',
  'New Project': 'Новый проект',
  'New Scheduled Automation': 'Новая автоматизация по расписанию',
  'New Window (Ctrl+Shift+N)': 'Новое окно (Ctrl+Shift+N)',
  'New branch name': 'Имя новой ветки',
  'New branch…': 'Новая ветка…',
  'New conversation': 'Новый разговор',
  'New conversation in {0}': 'Новый разговор в {0}',
  'New conversations run on': 'Запуск новых разговоров',
  'New side question (/btw)': 'Новый побочный вопрос (/btw)',
  'New window': 'Новое окно',
  'Newest': 'Новые',
  'Next file': 'Следующий файл',
  'No Git repo detected': 'Git-репозиторий не обнаружен',
  'No HTML returned for this MCP App resource.':
      'Для этого ресурса MCP-приложения не получен HTML.',
  'No Jetpack Compose @Preview functions found in the active workspace.':
      'В активной рабочей области не найдено функций Jetpack Compose @Preview.',
  'No MCP servers reported by language_server.':
      'language_server не сообщил ни об одном MCP-сервере.',
  'No Project': 'Без проекта',
  'No SSH host connected': 'SSH-хост не подключён',
  'No WSL distributions detected.': 'Дистрибутивы WSL не найдены.',
  'No active sidecars.': 'Нет активных сайдкаров.',
  'No active swarm in this conversation':
      'В этом разговоре нет активного Swarm',
  'No auth providers reported.': 'Провайдеры аутентификации не найдены.',
  'No background tasks recorded yet.': 'Фоновых задач пока нет.',
  'No board messages yet.': 'На доске пока нет сообщений.',
  'No connected Android devices.': 'Нет подключённых Android-устройств.',
  'No conversations': 'Нет разговоров',
  'No conversations yet': 'Разговоров пока нет',
  'No file diffs in the active conversation yet.':
      'В активном разговоре пока нет изменений файлов.',
  'No file diffs match the selected turn.':
      'В выбранном ходе нет изменений файлов.',
  'No files in this folder': 'В этой папке нет файлов',
  'No flagged screenshots in board messages.':
      'В сообщениях доски нет отмеченных скриншотов.',
  'No hosts found in ~/.ssh/config. Type user@host above to connect.':
      'В ~/.ssh/config не найдено хостов. Введите user@host выше для подключения.',
  'No hosts in ~/.ssh/config': 'Нет хостов в ~/.ssh/config',
  'No logs available.': 'Логи недоступны.',
  'No logs recorded yet.': 'Логов пока нет.',
  'No logs yet.': 'Логов пока нет.',
  'No matches': 'Нет совпадений',
  'No matching files': 'Подходящих файлов нет',
  'No matching hosts.': 'Подходящих хостов нет.',
  'No matching items.': 'Ничего не найдено.',
  'No matching projects': 'Подходящих проектов нет',
  'No models loaded from language_server yet.':
      'Модели из language_server ещё не загружены.',
  'No plugin found for "{0}".': 'Плагин «{0}» не найден.',
  'No plugin sidecar panels are currently registered.':
      'Панели сайдкаров плагинов не зарегистрированы.',
  'No plugins installed.': 'Плагины не установлены.',
  'No plugins match the current filter.':
      'Ни один плагин не подходит под фильтр.',
  'No release notes were published for this version.':
      'Для этой версии нет заметок о выпуске.',
  'No scheduled triggers configured. Click "New" to create one via /schedule.':
      'Триггеры по расписанию не настроены. Нажмите «Новый», чтобы создать через /schedule.',
  'No settings found': 'Настройки не найдены',
  'No supported terminal emulator found. Set \$TERMINAL or install gnome-terminal, konsole, or xterm.':
      'Поддерживаемый терминал не найден. Задайте \$TERMINAL или установите gnome-terminal, konsole или xterm.',
  'Non-workspace file access': 'Доступ к файлам вне проекта',
  'None discovered.': 'Ничего не найдено.',
  'Not UTF-8, editing disabled': 'Не UTF-8, редактирование отключено',
  'Not connected': 'Не подключено',
  'Not detected': 'Не обнаружено',
  'Not in Project': 'Вне проекта',
  'Not present': 'Отсутствует',
  'Not set': 'Не задано',
  'Not signed in': 'Вход не выполнен',
  'Not signed in · LS :{0}': 'Не выполнен вход · LS :{0}',
  'Notice details': 'Подробности уведомления',
  'Notification settings': 'Настройки уведомлений',
  'Notification sounds': 'Звуки уведомлений',
  'Notifications': 'Уведомления',
  'Ochre': 'Охра',
  'Off': 'Выкл',
  'Official standalone Antigravity backend':
      'Официальный автономный бэкенд Antigravity',
  'Offline': 'Не в сети',
  'Offline engine': 'Офлайн-движок',
  'On disk': 'На диске',
  'Open': 'Открыть',
  'Open Externally': 'Открыть во внешней программе',
  'Open Folder in Explorer': 'Открыть папку в Проводнике',
  'Open Folder in File Manager': 'Открыть папку в файловом менеджере',
  'Open Git panel': 'Открыть панель Git',
  'Open Overview': 'Открыть обзор',
  'Open Panel': 'Открыть панель',
  'Open System Preferences': 'Открыть системные настройки',
  'Open Terminal': 'Открыть терминал',
  'Open Web UI': 'Открыть веб-интерфейс',
  'Open a folder to browse files': 'Откройте папку для просмотра файлов',
  'Open browser': 'Открыть браузер',
  'Open conversation': 'Открыть разговор',
  'Open conversation {0}': 'Открыть разговор {0}',
  'Open executable file?': 'Открыть исполняемый файл?',
  'Open file': 'Открыть файл',
  'Open folder': 'Открыть папку',
  'Open image': 'Открыть изображение',
  'Open in Files': 'Открыть в файлах',
  'Open in Inspector': 'Открыть в инспекторе',
  'Open in Side Pane': 'Открыть в боковой панели',
  'Open in Split View': 'Открыть в разделённом виде',
  'Open in chat': 'Открыть в чате',
  'Open live panel: {0}': 'Открыть живую панель: {0}',
  'Open on web': 'Открыть в браузере',
  'Open panel: {0}': 'Открыть панель: {0}',
  'Open plugin {0}': 'Открыть плагин {0}',
  'Open release': 'Открыть релиз',
  'Open release page': 'Открыть страницу релиза',
  'Open screenshot: {0}': 'Открыть скриншот: {0}',
  'Open sidecar panel {0}': 'Открыть панель сайдкара {0}',
  'Open worker in Split View': 'Открыть воркер в разделённом виде',
  'Open your operating system\'s notification preferences.':
      'Открыть настройки уведомлений вашей операционной системы.',
  'Open {0}': 'Открыть {0}',
  'Open {0} in Plugins Manager': 'Открыть {0} в менеджере плагинов',
  'Optional override for sherpa-onnx-offline.':
      'Необязательный путь к sherpa-onnx-offline.',
  'Orchestrate parallel and staged agents via a Python workflow script.':
      'Оркестрировать параллельных и поэтапных агентов Python-скриптом.',
  'Other (optional)…': 'Другое (необязательно)…',
  'Other Customizations': 'Прочие настройки',
  'Output': 'Вывод',
  'Overview': 'Обзор',
  'PID {0} • {1} models • {2} chats': 'PID {0} • моделей: {1} • чатов: {2}',
  'Partial': 'Частично',
  'Paste OAuth code…': 'Вставьте код OAuth…',
  'Paste credential': 'Вставить учётные данные',
  'Pasted image is {0} MB, which exceeds the 15 MB attachment limit.':
      'Вставленное изображение весит {0} МБ — превышает лимит 15 МБ.',
  'Patched on disk (1) — {0} server to restore original (0).':
      'Пропатчен на диске (1) — {0} сервер для возврата оригинала (0).',
  'Patches': 'Патчи',
  'Path copied': 'Путь скопирован',
  'Path copied to clipboard': 'Путь скопирован в буфер обмена',
  'Pending': 'Ожидание',
  'Permission & question prompts': 'Запросы разрешений и вопросов',
  'Permissions': 'Разрешения',
  'Permissions ({0})': 'Разрешения ({0})',
  'Pin': 'Закрепить',
  'Pin file in split view': 'Закрепить файл в разделённом виде',
  'Pinned': 'Закреплённые',
  'Pinned only': 'Только закреплённые',
  'Plan ready — edit slices if needed, then launch.':
      'План готов — при необходимости отредактируйте подзадачи и запустите.',
  'Plan review': 'Проверка плана',
  'Planning': 'Планирование',
  'Play a system chime for alerts (synced with config.json).':
      'Проигрывать системный звук при уведомлениях (синхронизируется с config.json).',
  'Plugin': 'Плагин',
  'Plugin MCP Servers': 'MCP-серверы плагинов',
  'Plugin Panels': 'Панели плагинов',
  'Plugin theme active: {0}': 'Активна тема плагина: {0}',
  'Plugins': 'Плагины',
  'Plugins & Tools': 'Плагины и инструменты',
  'Plugins ({0})': 'Плагины ({0})',
  'Policy for reading/writing files outside the active project.':
      'Политика чтения и записи файлов вне активного проекта.',
  'Pop': 'Применить',
  'Power On All': 'Включить все',
  'Pre-flight checking auth & quota across nodes…':
      'Проверка авторизации и квот на узлах…',
  'Prepared follow-up prompt in main chat':
      'Подготовлен следующий запрос в основном чате',
  'Prevent sleep': 'Не давать системе уснуть',
  'Preview': 'Предпросмотр',
  'Preview voice': 'Прослушать голос',
  'Preview {0}': 'Предпросмотр {0}',
  'Previous file': 'Предыдущий файл',
  'Primary · offline': 'Основной · офлайн',
  'Primary · {0}': 'Основной · {0}',
  'Privacy': 'Приватность',
  'Proceed': 'Продолжить',
  'Progress unavailable while reduced motion is enabled.':
      'Прогресс скрыт при включённом уменьшении анимации.',
  'Project': 'Проект',
  'Project Name': 'Название проекта',
  'Project actions': 'Действия с проектом',
  'Project configuration': 'Конфигурация проекта',
  'Project display options': 'Параметры отображения проектов',
  'Project name (optional)…': 'Название проекта (необязательно)…',
  'Projects': 'Проекты',
  'Prompt / instruction': 'Промпт / инструкция',
  'Pull': 'Pull',
  'Pull Requests': 'Pull Requests',
  'Push': 'Push',
  'Question requires response': 'Требуется ответ на вопрос',
  'Queue': 'В очередь',
  'Queue message ({0})': 'В очередь ({0})',
  'Queue message — blocked by failed message ({0})':
      'В очередь — заблокировано ошибкой отправки ({0})',
  'Queued': 'В очереди',
  'Queued messages': 'Очередь сообщений',
  'Quote selection or file in chat': 'Цитировать выделение или файл в чате',
  'Ran': 'Выполнено',
  'Raw': 'Исходник',
  'Raw JSON': 'Исходный JSON',
  'Re-authenticate': 'Войти снова',
  'Re-check': 'Проверить снова',
  'Re-merge': 'Слить снова',
  'Re-run': 'Перезапустить',
  'Re-run failed: {0}': 'Повторный запуск не удался: {0}',
  'Re-run returned an empty MCP result.':
      'Повторный запуск вернул пустой результат MCP.',
  'Re-run returned an unexpected MCP result format.':
      'Повторный запуск вернул неожиданный формат результата MCP.',
  'Re-run returned invalid JSON.': 'Повторный запуск вернул некорректный JSON.',
  'Re-run returned no response.': 'Повторный запуск не вернул ответа.',
  'Read-Only': 'Только чтение',
  'Reading {0}…': 'Чтение {0}…',
  'Ready offline ({0}).': 'Готово офлайн ({0}).',
  'Real standalone backend flags stored in ~/.gemini/config/config.json.':
      'Флаги автономного бэкенда, хранящиеся в ~/.gemini/config/config.json.',
  'Recent Commits ({0})': 'Недавние коммиты ({0})',
  'Recent Runs ({0})': 'Недавние запуски ({0})',
  'Recents': 'Недавние',
  'Refresh': 'Обновить',
  'Refresh ADB & AVDs': 'Обновить ADB и AVD',
  'Refresh account limits': 'Обновить лимиты аккаунта',
  'Refresh diffs': 'Обновить diff',
  'Refresh hosts': 'Обновить хосты',
  'Refresh microphones': 'Обновить список микрофонов',
  'Refresh models & quota': 'Обновить модели и квоты',
  'Refresh plan & quota': 'Обновить тариф и квоты',
  'Refresh plugin details': 'Обновить данные плагина',
  'Refresh sidecars': 'Обновить сайдкары',
  'Refresh swarm state': 'Обновить состояние Swarm',
  'Refresh workspace files': 'Обновить файлы проекта',
  'Refreshing account limits…': 'Обновление лимитов аккаунта…',
  'Refreshing…': 'Обновление…',
  'Region fix (experimental)': 'Region fix (экспериментально)',
  'Region fix pattern not found on current {0}.':
      'Паттерн region fix не найден в текущем {0}.',
  'Reinstall v{0}': 'Переустановить v{0}',
  'Release notes': 'Список изменений',
  'Released {0}. Standalone language_server extraction (no Electron app).':
      'Выпущено {0}. Извлечение только language_server (без Electron).',
  'Reload': 'Перезагрузить',
  'Remote': 'Удалённо',
  'Remote Control': 'Удалённое управление',
  'Remote Control link copied': 'Ссылка удалённого управления скопирована',
  'Remote Folder Path': 'Путь к удалённой папке',
  'Remote image address blocked': 'Адрес внешнего изображения заблокирован',
  'Remote sandbox environment is unavailable.':
      'Удалённая песочница недоступна.',
  'Remove': 'Удалить',
  'Remove folder': 'Удалить папку',
  'Remove profile': 'Удалить профиль',
  'Remove profile?': 'Удалить профиль?',
  'Remove {0}': 'Удалить {0}',
  'Removed lines are from disk. Added lines are from your editor.':
      'Удалённые строки — с диска. Добавленные — из вашего редактора.',
  'Rename': 'Переименовать',
  'Rename Conversation': 'Переименовать разговор',
  'Rename conversation': 'Переименовать разговор',
  'Render interactive HTML widgets, diagrams, and visualizations.':
      'Отображать интерактивные HTML-виджеты, диаграммы и визуализации.',
  'Rendered': 'Просмотр',
  'Rendered {0}': 'Отрендерено {0}',
  'Rendering {0}…': 'Рендеринг {0}…',
  'Replace': 'Заменить',
  'Replace with…': 'Заменить на…',
  'Reply in split view…': 'Ответить в разделённом виде…',
  'Repository': 'Репозиторий',
  'Repultion v{0} is available': 'Доступна Repultion v{0}',
  'Request Review': 'С подтверждением',
  'Rescan @Preview': 'Пересканировать @Preview',
  'Resend': 'Отправить снова',
  'Resending replaces this message and removes all later turns in the conversation.':
      'Повторная отправка заменит это сообщение и удалит все последующие ходы разговора.',
  'Reset': 'Сбросить',
  'Response sent…': 'Ответ отправлен…',
  'Restart': 'Перезапустить',
  'Restart MCP server': 'Перезапустить MCP-сервер',
  'Restart all MCP': 'Перезапустить все MCP',
  'Restart {0}': 'Перезапустить {0}',
  'Restarting': 'Перезапуск',
  'Restore panel width': 'Сбросить ширину панели',
  'Retry': 'Повторить',
  'Retry node': 'Повторить узел',
  'Retry sending': 'Повторить отправку',
  'Reveal': 'Показать в папке',
  'Reveal in Explorer': 'Показать в Проводнике',
  'Reveal in File Manager': 'Показать в файловом менеджере',
  'Reveal in Finder': 'Показать в Finder',
  'Reveal in folder': 'Показать в папке',
  'Revert': 'Откатить',
  'Revert conversation?': 'Откатить разговор?',
  'Revert failed': 'Не удалось откатить',
  'Revert file': 'Откатить файл',
  'Revert file changes': 'Отменить изменения файла',
  'Revert hunk {0} in {1}?': 'Откатить фрагмент {0} в {1}?',
  'Revert image': 'Восстановить изображение',
  'Revert to here': 'Откатить до этого места',
  'Revert to this step': 'Откатить до этого шага',
  'Revert {0}?': 'Откатить {0}?',
  'Reverted hunk {0} in {1}': 'Фрагмент {0} откачен в {1}',
  'Reverted {0}': 'Откачено: {0}',
  'Review': 'Ревью',
  'Review Assigned Slices': 'Проверить назначенные подзадачи',
  'Review plan': 'Проверить план',
  'Revoke': 'Отозвать',
  'Revoke "{0}"{1}?': 'Отозвать «{0}»{1}?',
  'Revoke permission?': 'Отозвать разрешение?',
  'Rule': 'Правило',
  'Rules': 'Правила',
  'Rules ({0})': 'Правила ({0})',
  'Run Cluster ({0}x)': 'Запустить кластер ({0}x)',
  'Run a swarm of parallel agents coordinating on a shared message board.':
      'Запустить параллельных агентов с координацией через общую доску.',
  'Run all commands without restrictions.':
      'Выполнять все команды без ограничений.',
  'Run anyway': 'Всё равно запустить',
  'Run command': 'Выполнить команду',
  'Run command or click terminal above for direct TTY…':
      'Введите команду или нажмите на терминал выше для прямого TTY…',
  'Run commands in sandbox; ask before sensitive operations.':
      'Запускать команды в песочнице; спрашивать перед важными действиями.',
  'Run in a remote sandbox environment.': 'Запуск в удалённой песочнице.',
  'Run locally with your files and tools.':
      'Локальный запуск с вашими файлами и инструментами.',
  'Run on 1 Account': 'Запустить на 1 аккаунте',
  'Run recognition locally on this device or send audio to a configured API.':
      'Распознавать речь локально или отправлять аудио в настроенный API.',
  'Run until the specified goal is completely finished.':
      'Работать до полного достижения указанной цели.',
  'Running': 'Работает',
  'Running on 127.0.0.1:{0}': 'Работает на 127.0.0.1:{0}',
  'Running on {0}': 'Выполняется на {0}',
  'Running tool…': 'Выполняет инструмент…',
  'Running {0} / {1} accounts in parallel…':
      'Параллельно работают {0} из {1} аккаунтов…',
  'Running {0}…': 'Выполнение {0}…',
  'Runtime and selected model are not installed.':
      'Рантайм и выбранная модель не установлены.',
  'Russian': 'Русский',
  'SSH Config & Saved Hosts': 'SSH-конфиг и сохранённые хосты',
  'SSH Hosts': 'SSH-хосты',
  'SSH launch failed ({0}): {1}': 'Ошибка запуска SSH ({0}): {1}',
  'SSH launch failed: {0}': 'Ошибка запуска SSH: {0}',
  'Save': 'Сохранить',
  'Save & Restart MCP': 'Сохранить и перезапустить MCP',
  'Save Redacted Support Diagnostics': 'Сохранить очищенную диагностику',
  'Save in editor': 'Сохранить в редакторе',
  'Saved diagnostics to {0}': 'Диагностика сохранена в {0}',
  'Scheduled Triggers ({0})': 'Триггеры по расписанию ({0})',
  'Scroll to latest message': 'К последнему сообщению',
  'Search': 'Поиск',
  'Search  Ctrl+K': 'Поиск  Ctrl+K',
  'Search (Ctrl+K)': 'Поиск (Ctrl+K)',
  'Search Antigravity Marketplace plugins…':
      'Поиск плагинов в каталоге Antigravity…',
  'Search Projects': 'Поиск проектов',
  'Search chats, projects, files, or commands…':
      'Поиск чатов, проектов, файлов или команд…',
  'Search conversations': 'Поиск разговоров',
  'Search conversations…': 'Поиск разговоров…',
  'Search files…': 'Поиск файлов…',
  'Search in conversation…': 'Поиск в разговоре…',
  'Search installed plugins…': 'Поиск установленных плагинов…',
  'Search settings': 'Поиск настроек',
  'See all': 'Показать все',
  'Select Folder(s)': 'Выбрать папки',
  'Select Project Folder': 'Выберите папку проекта',
  'Select a @Preview function to render.':
      'Выберите функцию @Preview для рендеринга.',
  'Select a host from ~/.ssh/config or enter user@host[:port] to run conversations directly over SSH.':
      'Выберите хост из ~/.ssh/config или введите user@host[:port] для работы напрямую по SSH.',
  'Select a project from the left menu.': 'Выберите проект в меню слева.',
  'Select all ({0})': 'Выбрать все ({0})',
  'Select any text to add review feedback, or proceed.':
      'Выделите текст для замечания или продолжите.',
  'Select any version to extract only language_server, or switch installed binaries.':
      'Выберите версию для извлечения только language_server или переключите установленный бинарник.',
  'Select binary': 'Выбрать бинарник',
  'Select folder': 'Выбрать папку',
  'Select folder for downloaded language_server versions':
      'Выберите папку для скачанных версий language_server',
  'Select language_server binary': 'Выберите бинарник language_server',
  'Select workspace folder': 'Выберите папку рабочей области',
  'Selected model is not installed.': 'Выбранная модель не установлена.',
  'Send (Ctrl+Enter)': 'Отправить (Ctrl+Enter)',
  'Send (Enter)': 'Отправить (Enter)',
  'Send ({0})': 'Отправить ({0})',
  'Send Ctrl+C': 'Отправить Ctrl+C',
  'Send Immediately': 'Отправлять сразу',
  'Send a message to start this conversation.':
      'Отправьте сообщение, чтобы начать разговор.',
  'Send failed': 'Ошибка отправки',
  'Send immediately ({0})': 'Отправить сразу ({0})',
  'Send message': 'Отправка сообщения',
  'Sending response…': 'Отправка ответа…',
  'Sending…': 'Отправка…',
  'Set a one-shot timer or recurring cron schedule within this conversation.':
      'Задать одноразовый таймер или повторяющееся cron-расписание в этом разговоре.',
  'Set default': 'Сделать по умолчанию',
  'Set key': 'Задать ключ',
  'Set path': 'Задать путь',
  'Set up': 'Настроить',
  'Settings': 'Настройки',
  'Settings for conversations outside of projects.':
      'Настройки для разговоров вне проектов.',
  'Setup guide': 'Руководство по настройке',
  'Shared': 'Общий',
  'Shared mode always attaches the workspace':
      'Общий режим всегда подключает рабочую область',
  'Shortcuts': 'Горячие клавиши',
  'Show 10 lines down': 'Показать 10 строк ниже',
  'Show 10 lines up': 'Показать 10 строк выше',
  'Show Agent Edits sidebar': 'Показать панель правок агента',
  'Show All': 'Показать все',
  'Show Less': 'Свернуть',
  'Show all': 'Показать все',
  'Show command runs, file reads, and MCP calls inline.':
      'Показывать запуски команд, чтение файлов и вызовы MCP в ленте.',
  'Show context window indicator': 'Показывать индикатор контекстного окна',
  'Show full': 'Показать полностью',
  'Show less': 'Свернуть',
  'Show model thinking blocks': 'Показывать блоки размышлений модели',
  'Show more': 'Показать ещё',
  'Show secret': 'Показать секрет',
  'Show tool execution steps': 'Показывать шаги инструментов',
  'Show {0} more': 'Показать ещё {0}',
  'Show {0} breakdown': 'Показать расшифровку ({0})',
  'Show {0} breakdowns': 'Показать расшифровку ({0})',
  'Showing 8 of {0} SSH hosts configured':
      'Показано 8 из {0} настроенных SSH-хостов',
  'Showing latest {0} messages': 'Показаны последние {0} сообщений',
  'Side Question': 'Побочный вопрос',
  'Side Question: {0}': 'Побочный вопрос: {0}',
  'Side Question (/btw)': 'Побочный вопрос (/btw)',
  'Side Questions': 'Побочные вопросы',
  'Side questions (/btw) are not supported in Cloud conversations.':
      'Побочные вопросы (/btw) не поддерживаются в облачных чатах.',
  'Side-by-Side': 'Рядом',
  'Sidecar': 'Сайдкар',
  'Sidecars': 'Сайдкары',
  'Sidecars ({0})': 'Сайдкары ({0})',
  'Sidecars: {0}': 'Сайдкары: {0}',
  'Sign in': 'Войти',
  'Sign in ({0})': 'Войти ({0})',
  'Sign in to load models': 'Войдите, чтобы загрузить модели',
  'Sign in with Google': 'Войти через Google',
  'Sign out': 'Выйти',
  'Sign out "{0}" from {1}?': 'Выйти из «{0}» ({1})?',
  'Sign out account?': 'Выйти из аккаунта?',
  'Signed in': 'Вход выполнен',
  'Signing in…': 'Вход…',
  'Signing out…': 'Выход…',
  'Simplified interface for research, writing, and everyday tasks.':
      'Упрощённый интерфейс для исследований, текстов и повседневных задач.',
  'Single terminal': 'Один терминал',
  'Skill': 'Навык',
  'Skills': 'Навыки',
  'Skills ({0})': 'Навыки ({0})',
  'Skip': 'Пропустить',
  'Skip this version': 'Пропустить эту версию',
  'Skipped': 'Пропущено',
  'Skipped duplicate attachment': 'Пропущено дублирующееся вложение',
  'Skipped {0} attachments': 'Пропущены вложения: {0}',
  'Skipped {0} duplicate attachments':
      'Пропущено {0} дублирующихся вложений',
  'Slash commands': 'Slash-команды',
  'Slate teal': 'Бирюзовый сланец',
  'Sleep: After run': 'Сон: после запуска',
  'Sleep: Off': 'Сон: выкл',
  'Sleep: {0}m': 'Сон: {0} мин',
  'Slider': 'Слайдер',
  'Snapshot unavailable': 'Снимок недоступен',
  'Software Engineering': 'Разработка ПО',
  'Solve complex tasks through deep multi-agent reasoning loops.':
      'Решать сложные задачи через глубокие многоагентные циклы рассуждений.',
  'Sort A–Z': 'По алфавиту',
  'Sort by recent': 'По дате',
  'Sort marketplace': 'Сортировка каталога',
  'Source': 'Исходник',
  'Spanish': 'Испанский',
  'Speech engine': 'Движок речи',
  'Speech runtime is missing.': 'Рантайм распознавания речи не найден.',
  'Split View': 'Разделённый вид',
  'Split terminals': 'Разделить терминалы',
  'Split view': 'Разделённый вид',
  'Stage': 'В индекс',
  'Staged ({0})': 'В индексе ({0})',
  'Standalone': 'Автономный',
  'Standalone language_server extraction (no Electron app).':
      'Извлечение только language_server (без Electron).',
  'Standard': 'Стандартная',
  'Start': 'Запустить',
  'Start a fresh chat': 'Начать новый чат',
  'Start a goal with /goal to track it here.':
      'Запустите цель через /goal, чтобы отслеживать её здесь.',
  'Start language server to browse files':
      'Запустите language_server для просмотра файлов',
  'Start language_server': 'Запустить language_server',
  'Start run': 'Запустить',
  'Start server to use voice input':
      'Запустите сервер для использования голосового ввода',
  'Start the local Antigravity backend automatically on launch.':
      'Автоматически запускать локальный бэкенд Antigravity при старте.',
  'Start worker': 'Запустить воркер',
  'Starting AVD {0}…': 'Запуск AVD {0}…',
  'Starting…': 'Запуск…',
  'Stash': 'Stash',
  'Stash pop': 'Применить stash',
  'Status: {0}': 'Статус: {0}',
  'Steps': 'Шаги',
  'Stop': 'Остановить',
  'Stop Cluster': 'Остановить кластер',
  'Stop Workers': 'Остановить воркеры',
  'Stop generation': 'Остановить генерацию',
  'Stop recording and transcribe (Esc to cancel)':
      'Остановить запись и распознать (Esc для отмены)',
  'Stop worker': 'Остановить воркер',
  'Structured view': 'Структурированный вид',
  'Subagent running…': 'Субагент работает…',
  'Subagents': 'Субагенты',
  'Submit': 'Отправить',
  'Submitting…': 'Отправка…',
  'Suggested Prompts': 'Предложенные запросы',
  'Suggested prompts': 'Предложенные запросы',
  'Summarize conversation history into a checkpoint to free up context window.':
      'Сжать историю разговора в контрольную точку, чтобы освободить контекст.',
  'Summarize open PRs and send a brief report.':
      'Собери сводку по открытым PR и отправь краткий отчёт.',
  'Swarm': 'Swarm',
  'Swarm Board': 'Доска Swarm',
  'Swarm metadata exceeds {0} bytes':
      'Метаданные Swarm превышают {0} байт',
  'Switch': 'Переключить',
  'Switch locally between saved Google / Pro accounts in 1 click.':
      'Переключайтесь между сохранёнными аккаунтами Google / Pro в один клик.',
  'Switch or manage branches': 'Переключение и управление ветками',
  'Switch to Pro ({0})': 'Переключиться на Pro ({0})',
  'Switch to This Computer': 'Переключиться на этот компьютер',
  'Switch to v{0}': 'Переключиться на v{0}',
  'Switching profile…': 'Переключение профиля…',
  'Symbol': 'Символ',
  'Symbol name…': 'Имя символа…',
  'Symbols in open file': 'Символы в открытом файле',
  'Synced with language_server and ~/.gemini/config/config.json.':
      'Синхронизируется с language_server и ~/.gemini/config/config.json.',
  'Synthesized Result': 'Итоговый результат',
  'Synthesized result': 'Итоговый результат',
  'Synthesizing combined result on lead account…':
      'Объединение результатов на ведущем аккаунте…',
  'System': 'Системная',
  'System default': 'По умолчанию',
  'THREADS ({0})': 'ТРЕДЫ ({0})',
  'TTY ACTIVE · Ctrl+Shift+Tab to leave':
      'TTY АКТИВЕН · Ctrl+Shift+Tab для выхода',
  'Tap New to open an interactive ANSI PTY terminal':
      'Нажмите «Новый», чтобы открыть интерактивный ANSI PTY терминал',
  'Tap Refresh to capture device screen.':
      'Нажмите «Обновить», чтобы снять экран устройства.',
  'Tap Refresh to detect Android devices and AVDs.':
      'Нажмите «Обновить», чтобы найти Android-устройства и AVD.',
  'Terminal': 'Терминал',
  'Terminal sandbox': 'Песочница терминала',
  'Test': 'Тест',
  'Test alerts & sound': 'Проверить уведомления и звук',
  'The breakdown below shows token usage from customizations like rules, skills, and MCP. If a budget is exceeded, large rules are demoted to path pointers and large customizations are excluded automatically.':
      'Ниже показан расход токенов на правила, навыки и MCP. При превышении бюджета крупные правила заменяются ссылками на файлы, а крупные настройки исключаются автоматически.',
  'The disk version is binary. Your edits are still open.':
      'Версия на диске бинарная. Ваши правки всё ещё открыты.',
  'The disk version is not UTF-8. Your edits are still open.':
      'Версия на диске не в UTF-8. Ваши правки всё ещё открыты.',
  'The file was removed. Your edits are still open.':
      'Файл был удалён. Ваши правки всё ещё открыты.',
  'Theme': 'Тема',
  'Theme mode': 'Режим темы',
  'Themes ({0})': 'Темы ({0})',
  'There {0} from a previous run. They will remain in Tracked Worktrees where you can merge or discard them.':
      'С прошлого запуска {0}. Они останутся в «Отслеживаемых worktree», где их можно слить или удалить.',
  'Thinking for {0}…': 'Думает {0}…',
  'Thinking…': 'Думает…',
  'This Computer': 'Этот компьютер',
  'This cannot be undone.': 'Это действие нельзя отменить.',
  'This computer': 'Этот компьютер',
  'This conversation is open in another app. Sending messages here may cause conflicts.':
      'Этот разговор открыт в другом приложении. Отправка сообщений здесь может вызвать конфликты.',
  'This conversation will be permanently deleted.':
      'Этот разговор будет удалён безвозвратно.',
  'This deletes the newly created file from disk.':
      'Новый файл будет удалён с диска.',
  'This file cannot be displayed in the text editor.':
      'Этот файл нельзя отобразить в текстовом редакторе.',
  'This plugin is disabled by policy.': 'Этот плагин отключён политикой.',
  'This plugin requires authentication.':
      'Для этого плагина требуется вход.',
  'This removes "{0}" and disconnects its bundled skills, MCP servers, rules, and hooks.':
      'Плагин «{0}» будет удалён вместе с его навыками, MCP-серверами, правилами и хуками.',
  'This restores hunk {0} on disk to its state before the agent edited it.':
      'Фрагмент {0} на диске вернётся к состоянию до правок агента.',
  'This restores the file on disk to its state before the agent edited it.':
      'Файл на диске вернётся к состоянию до правок агента.',
  'This reverts the conversation back to this message and also reverts file changes made after this step. Choose "Conversation only" to keep file changes.':
      'Разговор вернётся к этому сообщению, а изменения файлов после него будут отменены. Выберите «Только разговор», чтобы сохранить файлы.',
  'This will permanently remove "{0}" and any uncommitted or unmerged changes inside it.':
      '«{0}» и все незакоммиченные или неслитые изменения в нём будут удалены безвозвратно.',
  'This will permanently remove tracked cluster worktrees and branches, including uncommitted or unmerged changes.':
      'Отслеживаемые worktree и ветки кластера будут удалены безвозвратно вместе с незакоммиченными изменениями.',
  'Thought for {0}': 'Думал {0}',
  'Thought process': 'Ход размышлений',
  'Thread': 'Тред',
  'Timed out': 'Таймаут',
  'Timeline ({0})': 'Лента ({0})',
  'Title': 'Заголовок',
  'Toggle Sidebar': 'Показать/скрыть сайдбар',
  'Toggle inspector': 'Показать/скрыть инспектор',
  'Toggle sidebar': 'Показать/скрыть сайдбар',
  'Total attachments ({0} MB) exceed the 20 MB limit.':
      'Общий размер вложений ({0} МБ) превышает лимит 20 МБ.',
  'Total attachments exceed 20 MB limit':
      'Общий размер вложений превышает 20 МБ',
  'Tracked Worktrees ({0})': 'Отслеживаемые worktree ({0})',
  'Transcribing audio…': 'Распознавание аудио…',
  'Transcribing… (click or Esc to cancel)':
      'Распознавание… (нажмите или Esc для отмены)',
  'Transcription endpoint URL': 'URL эндпоинта транскрибации',
  'Transcription model': 'Модель транскрибации',
  'Trigger': 'Триггер',
  'Turn corrections and fixes from this session into persistent rules and skills.':
      'Превратить исправления из этой сессии в постоянные правила и навыки.',
  'Turn filters only the file list': 'Ход фильтрует только список файлов',
  'Turn selection filters only the file list; diffs remain cumulative.':
      'Выбор хода фильтрует только список файлов; diff остаётся накопительным.',
  'Turn unavailable': 'Ход недоступен',
  'Turn {0}': 'Ход {0}',
  'Turn {0} of {1}': 'Ход {0} из {1}',
  'Turn {0} of {1}: {2}': 'Ход {0} из {1}: {2}',
  'Type directly. Ctrl+Shift+Tab moves focus out.':
      'Вводите текст напрямую. Ctrl+Shift+Tab выводит фокус.',
  'UI Panels & Sidecars': 'UI-панели и сайдкары',
  'UI Plugin Sidecars ({0})': 'Сайдкары UI-плагинов ({0})',
  'Ukrainian': 'Украинский',
  'Unable to decode notebook image.':
      'Не удалось декодировать изображение ноутбука.',
  'Unable to load image from {0}': 'Не удалось загрузить изображение с {0}',
  'Unable to load image.': 'Не удалось загрузить изображение.',
  'Unable to load image: {0}': 'Не удалось загрузить изображение: {0}',
  'Unavailable in this build. Repultion leaves the server executable unchanged.':
      'Недоступно в этой сборке. Repultion не изменяет бинарник сервера.',
  'Unfinished sign-in • {0}': 'Вход не завершён • {0}',
  'Uninstall': 'Удалить',
  'Uninstall {0}?': 'Удалить {0}?',
  'Unmerged worktrees exist': 'Есть неслитые worktree',
  'Unmerged worktrees in current run': 'В текущем запуске есть неслитые worktree',
  'Unpin': 'Открепить',
  'Unstage': 'Убрать из индекса',
  'Unsupported interaction request': 'Неподдерживаемый запрос взаимодействия',
  'Unsupported interaction request ({0})':
      'Неподдерживаемый запрос взаимодействия ({0})',
  'Up to date': 'Актуально',
  'Update': 'Обновить',
  'Update All': 'Обновить все',
  'Update LS': 'Обновить LS',
  'Update available': 'Доступно обновление',
  'Update check failed': 'Ошибка проверки обновлений',
  'Update disabled by policy': 'Обновление отключено политикой',
  'Update to v{0}': 'Обновить до v{0}',
  'Update v{0}': 'Обновить v{0}',
  'Update v{0} available': 'Доступно обновление v{0}',
  'Update {0}?': 'Обновить {0}?',
  'Updating Repultion': 'Обновление Repultion',
  'Updating Repultion…': 'Обновление Repultion…',
  'Updating…': 'Обновление…',
  'Usage': 'Использование',
  'Usage & Quotas': 'Использование и квоты',
  'Upload to Agent': 'Загрузить агенту',
  'Use /swarm in chat to coordinate multiple worker agents on a shared message board.':
      'Используйте /swarm в чате для координации нескольких агентов на общей доске.',
  'Use AI Credits': 'Использовать AI Credits',
  'Use disk version': 'Использовать версию с диска',
  'Use system dynamic color': 'Динамический цвет системы',
  'User MCP Servers': 'Пользовательские MCP-серверы',
  'Uses OS sleep lock (SetThreadExecutionState) while Repultion is running.':
      'Удерживает блокировку сна ОС (SetThreadExecutionState), пока запущен Repultion.',
  'Verifying…': 'Проверка…',
  'Version & Updates': 'Версия и обновления',
  'View': 'Просмотр',
  'View Usage': 'Открыть квоты',
  'View notes': 'Список изменений',
  'Voice API key': 'API-ключ голоса',
  'Voice Input': 'Голосовой ввод',
  'Voice input': 'Голосовой ввод',
  'Voice input is active in another pane':
      'Голосовой ввод активен в другой панели',
  'WORKERS ({0})': 'ВОРКЕРЫ ({0})',
  'Waiting for Google OAuth sign-in…': 'Ожидание входа через Google OAuth…',
  'Waiting for answer: {0}': 'Ожидание ответа: {0}',
  'Waiting for approval: {0}': 'Ожидание подтверждения: {0}',
  'Waiting for browser sign-in…': 'Ожидание входа в браузере…',
  'Waiting for input': 'Ожидает ввода',
  'Waiting for language_server…': 'Ожидание language_server…',
  'Waiting for question details…': 'Ожидание деталей вопроса…',
  'Waiting for response…': 'Ожидание ответа…',
  'Warning: This plugin includes hooks that can run arbitrary commands.':
      'Внимание: этот плагин содержит хуки, которые могут выполнять произвольные команды.',
  'Web UI': 'Веб-интерфейс',
  'Weekly limit': 'Недельный лимит',
  'Wide': 'Широкая',
  'Work with local agents from another device (persisted in config.json).':
      'Работайте с локальными агентами с другого устройства (сохраняется в config.json).',
  'Worked': 'Время работы',
  'Worked for {0}': 'Работал {0}',
  'Worker · {0}': 'Воркер · {0}',
  'Workflows': 'Воркфлоу',
  'Workflows ({0})': 'Воркфлоу ({0})',
  'Working…': 'Работает…',
  'Workspace': 'Рабочая область',
  'Workspace context': 'Контекст рабочей области',
  'Workspace isolation': 'Изоляция рабочей области',
  'Worktrees': 'Worktree',
  'Worktrees ({0})': 'Worktree ({0})',
  'Your unsaved edits will be lost.':
      'Ваши несохранённые правки будут потеряны.',
  'adb exited with code {0}': 'adb завершился с кодом {0}',
  'adb failed to run: {0}': 'Не удалось запустить adb: {0}',
  'adb not found in ANDROID_HOME/ANDROID_SDK_ROOT or PATH. Install Android SDK Platform-Tools.':
      'adb не найден в ANDROID_HOME/ANDROID_SDK_ROOT или PATH. Установите Android SDK Platform-Tools.',
  'adb timed out while listing devices.':
      'Таймаут adb при получении списка устройств.',
  'android CLI exited with code {0}': 'android CLI завершился с кодом {0}',
  'android CLI failed to render Compose @Preview: {0}':
      'android CLI не смог отрендерить Compose @Preview: {0}',
  'android CLI not found in ANDROID_HOME/ANDROID_SDK_ROOT or PATH. Install android-cli to render Compose @Preview.':
      'android CLI не найден в ANDROID_HOME/ANDROID_SDK_ROOT или PATH. Установите android-cli для рендеринга Compose @Preview.',
  'android preview render timed out.':
      'Таймаут рендеринга android preview.',
  'are {0} unmerged worktrees': 'осталось {0} неслитых worktree',
  'by {0}': 'Автор: {0}',
  'e.g. git status, cargo test': 'например, git status, cargo test',
  'e.g. rm -rf, format': 'например, rm -rf, format',
  'e.g. work, personal': 'например, работа, личный',
  'edited {0} file': 'изменён {0} файл',
  'edited {0} files': 'изменено {0} файлов',
  'emulator not found in ANDROID_HOME/ANDROID_SDK_ROOT or PATH.':
      'emulator не найден в ANDROID_HOME/ANDROID_SDK_ROOT или PATH.',
  'exit {0}': 'код {0}',
  'Exit code {0}': 'Код выхода {0}',
  'git worktree failed: {0}': 'Ошибка git worktree: {0}',
  'hooks.json configured': 'hooks.json настроен',
  'is 1 unmerged worktree': 'остался 1 неслитый worktree',
  'just now': 'только что',
  'ran {0} command': 'выполнена {0} команда',
  'ran {0} commands': 'выполнено {0} команд',
  'read {0} file': 'прочитан {0} файл',
  'read {0} files': 'прочитано {0} файлов',
  'restart': 'перезапустите',
  'start': 'запустите',
  'user@host or ~/.ssh/config alias…':
      'user@host или псевдоним из ~/.ssh/config…',
  '{0}  ({1} tokens) {2}%': '{0}  ({1} токенов) {2}%',
  '{0} (click to preview)': '{0} (нажмите для предпросмотра)',
  '{0} (original line {1})': '{0} (исходная строка {1})',
  '{0} ({1}) is in "{2}" state and cannot capture screen.':
      '{0} ({1}) в состоянии «{2}», снимок экрана невозможен.',
  '{0} ({1}) is offline. Reconnect the device or restart ADB.':
      '{0} ({1}) не в сети. Переподключите устройство или перезапустите ADB.',
  '{0} ({1}) is unauthorized. Unlock the device and accept the USB debugging prompt.':
      '{0} ({1}) не авторизовано. Разблокируйте устройство и подтвердите отладку по USB.',
  '{0} / {1} ({2} left)': '{0} / {1} (осталось {2})',
  '{0} / {1} selected nodes online': 'В сети {0} из {1}',
  '{0} Capsule environment(s) + ACE Cloud ready.':
      'Готово: сред Capsule — {0} + ACE Cloud.',
  '{0} SSH host configured': 'Настроен {0} SSH-хост',
  '{0} SSH hosts configured': 'Настроено {0} SSH-хостов',
  '{0} accounts': '{0} аккаунтов',
  '{0} ahead, {1} behind': 'Впереди на {0}, позади на {1}',
  '{0} attachment(s)': '{0} вложений',
  '{0} attachments exceed 15 MB limit': '{0} вложений превышают лимит 15 МБ',
  '{0} conversations': '{0} разговоров',
  '{0} conversations in this project': '{0} разговоров в этом проекте',
  '{0} copied to clipboard': '{0} скопировано в буфер обмена',
  '{0} duplicate': 'дубликатов: {0}',
  '{0} failed': 'Ошибка: {0}',
  '{0} failed: {1}': 'Ошибка ({0}): {1}',
  '{0} file{1}': 'Файл {0}{1}',
  '{0} hits': '{0} совпадений',
  '{0} installs': '{0} установок',
  '{0} left': 'Осталось {0}',
  '{0} logs': 'Логи {0}',
  '{0} nodes': '{0} узлов',
  '{0} over 20 MB total limit': 'превышен общий лимит 20 МБ: {0}',
  '{0} oversized': 'слишком больших: {0}',
  '{0} pixels': '{0} пикселей',
  '{0} plugin update available': 'Доступно {0} обновление плагина',
  '{0} plugin updates available': 'Доступно {0} обновлений плагинов',
  '{0} requires sign-in to connect.': 'Для подключения {0} требуется вход.',
  '{0} succeeded{1}': '{0} выполнено{1}',
  '{0} tokens': '{0} токенов',
  '{0} tools': '{0} инструментов',
  '{0} tools · {1}': '{0} инструментов · {1}',
  '{0} unreadable': 'нечитаемых: {0}',
  '{0} file changed': 'Изменён {0} файл',
  '{0} files changed': 'Изменено {0} файлов',
  '{0} task running': 'Выполняется {0} задача',
  '{0} tasks running': 'Выполняется {0} задач',
  '{0} · No data': '{0} · Нет данных',
  '{0} · {1} left{2}': '{0} · осталось {1}{2}',
  '{0} — click to rename': '{0} — нажмите для переименования',
  '{0}% left': 'Осталось {0}%',
  '{0}% · {1} / {2} · {3} left': '{0}% · {1} / {2} · осталось {3}',
  '{0}. Managed by this plugin.': '{0}. Управляется этим плагином.',
  '{0}d ago': '{0} дн назад',
  '{0}h ago': '{0} ч назад',
  '{0}m ago': '{0} мин назад',
  '{0}m {1}s': '{0} мин {1} с',
  '{0}{1} / {2} tokens ({3}%)': '{0}{1} / {2} токенов ({3}%)',
  '· Exited with code {0}': '· Код выхода {0}',
  'Assistant voice used in two-way Voice mode sessions.':
      'Голос ассистента в двустороннем голосовом режиме.',
  'Creates a remote project in Antigravity Cloud (ACE on-demand).':
      'Создаёт удалённый проект в Antigravity Cloud (ACE по запросу).',
  'Dismiss Voice mode error': 'Скрыть ошибку голосового режима',
  'End': 'Завершить',
  'End Voice mode (Esc)': 'Завершить голосовой режим (Esc)',
  'Hide': 'Скрыть',
  'Listening': 'Слушаю',
  'Live speech dictation and two-way Voice mode streamed through Antigravity language_server.':
      'Потоковая диктовка и двусторонний голосовой режим через Antigravity language_server.',
  'Local machine or Antigravity Cloud sandbox (ACE on-demand).':
      'Локальный компьютер или облачная песочница Antigravity Cloud (ACE по запросу).',
  'Mute microphone': 'Выключить микрофон',
  'Muted': 'Без звука',
  'Playback speed ({0})': 'Скорость речи ({0})',
  'Ready: Antigravity Cloud (ACE on-demand)':
      'Готово: Antigravity Cloud (ACE по запросу)',
  'Ready: {0}': 'Готово: {0}',
  'Show': 'Показать',
  'Speaking': 'Говорит',
  'Speech playback speed during Voice mode responses.':
      'Скорость воспроизведения речи в голосовом режиме.',
  'Start Voice mode': 'Запустить голосовой режим',
  'Start language_server to check Cloud availability.':
      'Запустите language_server, чтобы проверить доступность Cloud.',
  'Start server to use Voice mode':
      'Запустите сервер для использования голосового режима',
  'Started from "{0}"': 'Начато с «{0}»',
  'Started from parent conversation ({0} steps)':
      'Начато из родительского разговора ({0} шагов)',
  'Stop Voice mode': 'Остановить голосовой режим',
  'Tokens': 'Токены',
  'Unmute microphone': 'Включить микрофон',
  'Voice mode': 'Голосовой режим',
  'Find in terminal': 'Найти в терминале',
  'No results': 'Нет совпадений',
  'Previous match': 'Предыдущее совпадение',
  'Next match': 'Следующее совпадение',
  'Clear terminal': 'Очистить терминал',
  'Switch branch': 'Сменить ветку',
  'No branches': 'Нет веток',
  'Could not switch branch': 'Не удалось сменить ветку',
  'Delete all': 'Удалить все',
  'Clean up': 'Очистить',
  'Deleting…': 'Удаление…',
  'Delete v{0}': 'Удалить v{0}',
  'Delete language_server v{0}?': 'Удалить language_server v{0}?',
  'Delete old backend versions': 'Удалить старые версии бэкенда',
  '{0} old standalone version': '{0} старая автономная версия',
  '{0} old standalone versions': 'Старых автономных версий: {0}',
  '{0} old standalone version ({1})': '{0} старая автономная версия ({1})',
  '{0} old standalone versions ({1})': 'Старых автономных версий: {0} ({1})',
  'This removes the standalone files from disk and frees {0}.':
      'Автономные файлы будут удалены с диска, освободится {0}.',
  'This removes the standalone files from disk.':
      'Автономные файлы будут удалены с диска.',
  'This removes {0} unused standalone versions from disk and frees {1}:':
      'Будут удалены неиспользуемые автономные версии ({0}), освободится {1}:',
  'This removes {0} unused standalone versions from disk:':
      'Будут удалены неиспользуемые автономные версии ({0}):',
  'Agent finished': 'Агент завершил работу',
  'Hey {0}, what should we build today?':
      'Здравствуйте, {0}. Что создадим сегодня?',
  'Hey there, what should we build today?':
      'Здравствуйте. Что создадим сегодня?',
  'Welcome back, {0}. Where should we pick up?':
      'С возвращением, {0}. С чего продолжим?',
  'Welcome back. Where should we pick up?':
      'С возвращением. С чего продолжим?',
  'The agent is waiting for your input.': 'Агент ожидает вашего ответа.',
  'Requesting your permission:': 'Требуется ваше разрешение:',
  'Requesting your permission in Terminal:':
      'Требуется ваше разрешение в терминале:',
  'Command: {0}': 'Команда: {0}',
  'Requesting your permission to open URL:':
      'Требуется ваше разрешение на открытие URL:',
  'URL: {0}': 'URL: {0}',
  'Requesting your permission to open site:':
      'Требуется ваше разрешение на открытие сайта:',
  'Requesting your permission to download from:':
      'Требуется ваше разрешение на скачивание с сайта:',
  'The agent has a question for you:': 'У агента есть к вам вопрос:',
  'The agent has questions for you:': 'У агента есть к вам вопросы:',
  'Click to respond to the question.': 'Нажмите, чтобы ответить на вопрос.',
  'Click to respond to the questions.': 'Нажмите, чтобы ответить на вопросы.',
  'Action requires your attention': 'Действие требует вашего внимания',
  'Workflow permission ({0}):': 'Разрешение для рабочего процесса ({0}):',
  'Workflow confirmation ({0})': 'Подтверждение рабочего процесса ({0})',
  'Workflow app access ({0})':
      'Доступ рабочего процесса к приложению ({0})',
  'Confirm sensitive action': 'Подтвердите важное действие',
  'Computer app access': 'Доступ к приложению на компьютере',
  'Open to review and confirm before the agent continues.':
      'Откройте, чтобы проверить и подтвердить действие, прежде чем агент продолжит.',
  'Tool: {0}': 'Инструмент: {0}',
  '{0}: {1}': '{0}: {1}',
  'Voice mode speed': 'Скорость голосового режима',
  'Voice mode voice': 'Голос в голосовом режиме',
  'Worked time': 'Время работы',
  'Play Antigravity notification sounds for alerts (synced with config.json).':
      'Воспроизводить звуки уведомлений Antigravity для оповещений (синхронизировано с config.json).',
  'Agent finished: {0}': 'Агент завершил: {0}',
  'Background Task Output': 'Вывод фоновой задачи',
  'Empty log': 'Пустой журнал',
  'Waiting for output…': 'Ожидание вывода…',
  'Hide task list': 'Скрыть список задач',
  'Show task list': 'Показать список задач',
  'Jump to bottom': 'В конец',
  'Send now': 'Отправить сейчас',
  'Open File (Ctrl+P)': 'Открыть файл (Ctrl+P)',
  'Filter files…': 'Фильтр файлов…',
  'Hide file sidebar': 'Скрыть боковую панель файлов',
  'Show file sidebar': 'Показать боковую панель файлов',
  'Disable line wrap': 'Отключить перенос строк',
  'Wrap long lines': 'Переносить длинные строки',
  'Stop task': 'Остановить задачу',
  'Stop all tasks': 'Остановить все задачи',
  'Total worked ({0} turns): {1}': 'Всего в работе ({0} ходов): {1}',
  'Worked time (input → now): {0}': 'Время работы (запрос → сейчас): {0}',
  'Worked time (input → output): {0}': 'Время работы (запрос → ответ): {0}',
  'Latest turn: {0}': 'Последний ход: {0}',
  'Started: {0}': 'Начато: {0}',
  'Last output: {0}': 'Последний ответ: {0}',
  'Conversation tokens: {0}': 'Токены диалога: {0}',
  'Turn time (input → output): {0}': 'Время хода (запрос → ответ): {0}',
  'Input: {0}': 'Запрос: {0}',
  'Output: {0}': 'Ответ: {0}',
  'Full turn ({0} LLM calls):': 'Полный ход ({0} вызовов LLM):',
  'LLM call:': 'Вызов LLM:',
  'Input (new): {0} ({1})': 'Вход (новые): {0} ({1})',
  'Input (cached): {0} ({1})': 'Вход (из кэша): {0} ({1})',
  'Cache write: {0} ({1})': 'Запись в кэш: {0} ({1})',
  'Output: {0} ({1})': 'Выход: {0} ({1})',
  'Thinking: {0} ({1})': 'Размышления: {0} ({1})',
  'Response: {0} ({1})': 'Ответ: {0} ({1})',
  'Tool calls: {0} ({1})': 'Вызовы инструментов: {0} ({1})',
  'Total (in + cached + out): {0} ({1})': 'Всего (вх + кэш + исх): {0} ({1})',
  'Task elapsed time {0}': 'Время работы задачи {0}',
  'UI preferences file could not be read. Saving custom models is disabled until preferences are reset (a backup copy is kept).':
      'Не удалось прочитать файл настроек интерфейса. Сохранение пользовательских моделей отключено до сброса настроек (создаётся резервная копия).',
  'Reset preferences': 'Сбросить настройки',
  'Failed to save custom model.': 'Не удалось сохранить пользовательскую модель.',
  'Describe the task — Swarm splits it across {0} accounts in isolated auto-copies…':
      'Опишите задачу — Swarm распределит её между {0} аккаунтами в тихих автокопиях…',
  'Describe the task for the selected account…':
      'Опишите задачу для выбранного аккаунта…',
  'Stop Swarm': 'Остановить Swarm',
  'Run Swarm ({0}x)': 'Запустить Swarm ({0}x)',
  'Swarm Nodes ({0})': 'Узлы Swarm ({0})',
  'Pending Changes ({0})': 'Неслитые правки ({0})',
  'Message @node-1 or @all on the board…':
      'Написать @node-1 или @all на доску…',
  'Send to Swarm Board': 'Отправить на доску Swarm',
  'You': 'Вы',
  'Maximize Width': 'Развернуть по ширине',
  'Decline': 'Отклонить',
  'Review plan and proceed': 'Просмотрите план и подтвердите запуск',
  'Proceeding…': 'Продолжаю…',
  'Recent': 'Недавние',
  'Active now': 'Сейчас активны',
  'Empty projects ({0})': 'Пустые проекты ({0})',
  'Today': 'Сегодня',
  'Yesterday': 'Вчера',
  'Previous 7 days': 'За 7 дней',
  'Older': 'Ранее',
  'Select Memrova CLI entry point': 'Выберите файл запуска Memrova CLI',
  'Select Memrova home directory': 'Выберите домашнюю папку Memrova',
  'Connected · protocol v{0} · {1}': 'Подключено · протокол v{0} · {1}',
  'Server reachable · not paired': 'Сервер доступен · устройство не привязано',
  'Unreachable': 'Недоступен',
  'Paired · not checked yet': 'Привязано · ещё не проверено',
  'Self-hosted shared project memory, handoffs, and cross-agent sync.':
      'Локальная общая память проекта, handoff-сводки и синхронизация между агентами.',
  'Enable Memrova integration': 'Включить интеграцию Memrova',
  'Show the Memrova inspector tab and enable context, handoff, and sync tools.':
      'Показать вкладку Memrova в инспекторе и включить инструменты контекста, handoff и синхронизации.',
  'Server URL': 'Адрес сервера',
  'HTTPS or loopback HTTP (127.0.0.1 / [::1]).':
      'HTTPS или локальный HTTP (127.0.0.1 / [::1]).',
  'Test connection': 'Проверить соединение',
  'Device Pairing': 'Привязка устройства',
  'Claim a one-time pairing code generated by your Memrova server.':
      'Активируйте одноразовый код привязки, созданный на сервере Memrova.',
  'Device paired': 'Устройство привязано',
  'Bearer token stored locally': 'Bearer-токен сохранён локально',
  'Pairing code': 'Код привязки',
  'Pair device': 'Привязать устройство',
  'Hide manual token': 'Скрыть ручной токен',
  'Use existing Bearer token': 'Использовать готовый Bearer-токен',
  'Bearer token': 'Bearer-токен',
  'Save token': 'Сохранить токен',
  'Project Binding': 'Привязка проекта',
  'Bind the current workspace to a Memrova project stream.':
      'Привяжите текущую рабочую область к потоку проекта Memrova.',
  'Active stream': 'Активный поток',
  'Refresh projects': 'Обновить список проектов',
  'Memrova project ID': 'ID проекта Memrova',
  'Bind project': 'Привязать проект',
  'Sync & Swarm Automation': 'Синхронизация и автоматизация Swarm',
  'Automatically push normalized messages and Swarm handoffs to Memrova.':
      'Автоматически отправлять нормализованные сообщения и handoff-сводки Swarm в Memrova.',
  'Auto-sync completed turns': 'Автосинхронизация завершённых ходов',
  'Push redacted user and assistant messages to /v1/sync/push when a turn finishes.':
      'Отправлять отредактированные сообщения пользователя и агента в /v1/sync/push после каждого хода.',
  'Auto-save Swarm handoffs': 'Автосохранение handoff после Swarm',
  'Record a structured handoff checkpoint after each Swarm cluster run.':
      'Записывать структурированную handoff-сводку после каждого запуска Swarm-кластера.',
  'Manual sync': 'Ручная синхронизация',
  'Last sync: {0} messages': 'Последняя синхронизация: {0} сообщений',
  'Push active conversation messages now':
      'Отправить сообщения активной беседы сейчас',
  'Sync now': 'Синхронизировать',
  'Agent MCP & Skill': 'MCP-сервер и навык агента',
  'Register the local Memrova stdio MCP server in mcp_config.json and install SKILL.md.':
      'Зарегистрировать локальный stdio MCP-сервер Memrova в mcp_config.json и установить SKILL.md.',
  'Memrova CLI path': 'Путь к Memrova CLI',
  'Browse': 'Обзор',
  'Memrova home directory (optional)': 'Домашняя папка Memrova (необязательно)',
  'Checking local MCP & skill status…':
      'Проверка локального статуса MCP и навыка…',
  'MCP server and SKILL.md registered': 'MCP-сервер и SKILL.md зарегистрированы',
  'MCP server registered · SKILL.md missing':
      'MCP-сервер зарегистрирован · SKILL.md отсутствует',
  'Not registered in mcp_config.json': 'Не зарегистрирован в mcp_config.json',
  'Register MCP & Skill': 'Зарегистрировать MCP и навык',
  'Memrova is not paired yet': 'Memrova ещё не настроена',
  'Open Settings → Memrova to enter your server URL and claim a pairing code.':
      'Откройте Настройки → Memrova, укажите адрес сервера и введите код привязки.',
  'Handoffs': 'Передача задач',
  'Load branch context': 'Загрузить контекст ветки',
  'State': 'Состояние',
  'Mode': 'Режим',
  'Copy context': 'Копировать контекст',
  'Insert into chat': 'Вставить в чат',
  'No saved context for this branch yet.':
      'Для этой ветки пока нет сохранённого контекста.',
  'Included sources ({0})': 'Включённые источники ({0})',
  'Branch handoffs ({0})': 'Передачи по ветке ({0})',
  'Save handoff': 'Сохранить handoff',
  'Next step': 'Следующий шаг',
  'Completed items (one per line)': 'Выполнено (по пункту на строку)',
  'Pending items (one per line)': 'Осталось сделать (по пункту на строку)',
  'No handoffs recorded for this branch yet.':
      'Для этой ветки пока нет сохранённых handoff-сводок.',
  'Modified files': 'Изменённые файлы',
  'Search project memory and chats…': 'Поиск по памяти проекта и чатам…',
  'Remember decision / fact': 'Запомнить решение или факт',
  'Memory note': 'Заметка для памяти',

  // Quota usage statistics
  'Reset time unavailable': 'Время сброса недоступно',
  'Hourly usage (24h)': 'Использование по часам (24 ч)',
  'Daily usage': 'Использование за день',
  'Weekly usage': 'Использование за неделю',
  'This hour': 'За этот час',
  'This week': 'Эта неделя',
  'Quota balance and limit burn statistics by hours, days, and weeks.':
      'Остаток квоты и статистика расхода лимитов по часам, дням и неделям.',
  '5h': '5 ч',
  '7d': '7 д',
  'Refresh quota': 'Обновить квоту',
  'Full quota available · no reset needed':
      'Доступна полная квота · сброс не требуется',
  'Quota balance not loaded yet': 'Остаток квоты ещё не загружен',
  'Hours': 'Часы',
  'Days': 'Дни',
  'Weeks': 'Недели',
  'Average': 'В среднем',
  '{0}% by {1}': '{0}% к {1}',
  '{0}% to same weekday': '{0}% к этому дню недели',
  'Quota groups': 'Группы квот',
  'Select a model group to filter the burn chart above.':
      'Выберите группу моделей, чтобы отфильтровать график расхода выше.',
  'Tracking hourly quota burn as limits refresh ({0}% used this hour).':
      'Отслеживаем почасовой расход лимитов по мере обновления ({0}% за этот час).',
  'Collecting daily baseline — {0}% burned so far today by {1}.':
      'Собираем дневную базу — сегодня израсходовано {0}% к {1}.',
  'Collecting weekly baseline — {0}% burned so far this week.':
      'Собираем недельную базу — на этой неделе израсходовано {0}%.',
  'Today you are using less quota than usual by {0}.':
      'Сегодня вы расходуете меньше квоты, чем обычно к {0}.',
  'Today you are using more quota than usual by {0}.':
      'Сегодня вы расходуете больше квоты, чем обычно к {0}.',
  'Your quota usage today is close to your usual pace by {0}.':
      'Сегодня расход квоты близок к вашему обычному темпу к {0}.',
  'This hour your quota burn is lower than your 24h average.':
      'За этот час расход квоты ниже вашего среднего за 24 часа.',
  'This hour your quota burn is higher than your 24h average.':
      'За этот час расход квоты выше вашего среднего за 24 часа.',
  'This hour your quota burn matches your 24h average.':
      'За этот час расход квоты соответствует вашему среднему за 24 часа.',
  'This week you are burning less quota than your recent weekly average.':
      'На этой неделе вы расходуете меньше квоты, чем в среднем за прошлые недели.',
  'This week you are burning more quota than your recent weekly average.':
      'На этой неделе вы расходуете больше квоты, чем в среднем за прошлые недели.',
  'This week your quota burn is close to your recent weekly average.':
      'На этой неделе расход квоты близок к вашему среднему за прошлые недели.',
  'Previous hours': 'Прошлые часы',
  'Current hour': 'Текущий час',
  'Full day': 'Весь день',
  'Total by {0}': 'Всего за день к {0}',
  'Full week': 'Вся неделя',
  'To same weekday': 'К этому дню недели',

  // About settings
  'About': 'О приложении',
  'Repultion desktop client for Antigravity.':
      'Десктопный клиент Repultion для Antigravity.',
  'This project wouldn\'t be possible without these people':
      'Этот проект не был бы возможен без этих людей',
  'Special thanks': 'Особая благодарность',
  'Organization': 'Организация',

  // Active goals & account verification
  '{0} active goal': '{0} активная цель',
  '{0} active goals': '{0} активных целей',
  'Verification required': 'Требуется проверка',
  'Complete verification': 'Пройти проверку',
  'Please verify your account to continue using Antigravity.':
      'Чтобы продолжить работу в Antigravity, пройдите проверку аккаунта.',
  'Learn more': 'Подробнее',

  // Updater UI & prompt intervals
  'App version': 'Версия приложения',
  'New version available': 'Доступна новая версия',
  'Check failed': 'Ошибка проверки',
  'You are using the latest version': 'Установлена последняя версия',
  'Update prompts': 'Напоминания об обновлениях',
  'How often to prompt automatically when a new Repultion release is available.':
      'Как часто автоматически предлагать установку новой версии Repultion.',
  'Daily': 'Ежедневно',
  'Every 3 days': 'Раз в 3 дня',
  'Weekly': 'Еженедельно',
  'macOS App': 'Приложение macOS',
  'Linux AppImage': 'Linux AppImage',

  // SSH key picker
  'Select SSH private key': 'Выберите приватный SSH-ключ',
  'SSH key (optional)': 'SSH-ключ (необязательно)',
  'Choose key…': 'Выбрать ключ…',
  'Clear SSH key': 'Убрать SSH-ключ',
  'Save host': 'Сохранить хост',
  'Could not save SSH host.': 'Не удалось сохранить SSH-хост.',
  'Invalid SSH key path.': 'Некорректный путь к SSH-ключу.',
  'Invalid SSH host or key path.': 'Некорректный SSH-хост или путь к ключу.',
  'Key: {0}': 'Ключ: {0}',

  // Family / shared quota tracking
  'Tracking accuracy': 'Точность учёта',
  'Filter out quota spent on other devices or by family group members.':
      'Отфильтровывать расход лимита на других устройствах или участниками семейной группы.',
  'Shared / family subscription': 'Семейная / общая подписка',
  'Count limit burn only during local activity and skip initial cold-start seeding.':
      'Учитывать расход лимита только во время локальной активности и не записывать остаток при запуске.',
  'External': 'Внешний',
  'Active conversation tokens': 'Токены активного диалога',
  'Exact local token count (unaffected by shared quota).':
      'Точный локальный подсчёт токенов (не зависит от общего лимита).',
  'Remote environment is stopped.': 'Удалённая среда остановлена.',
  'Forking is not supported in Cloud conversations.':
      'Ответвление разговора не поддерживается в облачных диалогах.',
  'Cloud environment is starting up. Please try again in a moment.':
      'Облачная среда запускается. Повторите попытку через несколько секунд.',
  'Download': 'Скачать',
  'Save file as': 'Сохранить файл как',
  'Saved {0}': 'Сохранено: {0}',
  'Download failed: {0}': 'Ошибка скачивания: {0}',
  'Files affected ({0})': 'Затронутые файлы ({0})',
  'Load earlier messages ({0})': 'Загрузить ранние сообщения ({0})',
  'Worktree diff: {0}': 'Дифф worktree: {0}',
  'No worktree file changes yet.': 'В worktree пока нет изменений файлов.',
  'Variant {0}': 'Вариант {0}',
  'Compare worktree diff': 'Сравнить дифф worktree',
  'Pick winner': 'Выбрать победителем',
  'Eliminate variant': 'Исключить вариант',
  'Cancel battle': 'Отменить сравнение',
  'Pairing code: {0}': 'Код привязки: {0}',
  'Pair a companion device': 'Привязать мобильное устройство',
  'Pairing code copied': 'Код привязки скопирован',
  'Generate pairing code': 'Создать код привязки',
  'Connected devices ({0})': 'Подключённые устройства ({0})',
  'Unpair': 'Отвязать',
  'Sources': 'Источники',
  'Custom marketplaces': 'Кастомные маркетплейсы',
  'Git URL or path': 'Git URL или путь',
  'Git ref (optional)': 'Ветка или тег (необязательно)',
  'No custom marketplaces configured.': 'Кастомные маркетплейсы не добавлены.',
  'Sync': 'Синхронизировать',
  'Delete skill': 'Удалить навык',
  'Delete skill "{0}"?': 'Удалить навык «{0}»?',
  'Resources': 'Ресурсы',
  'MCP resources: {0}': 'Ресурсы MCP: {0}',
  'No resources reported by this MCP server.': 'Этот MCP-сервер не вернул ресурсов.',
  'MCP prompt: {0}': 'Промпт MCP: {0}',
  'Empty prompt response.': 'Пустой ответ промпта.',
  'No changed files reported for this commit.': 'Для этого коммита не найдено изменённых файлов.',
  '{0} files (+{1} / -{2})': 'Файлов: {0} (+{1} / -{2})',
  'Share conversation': 'Поделиться разговором',
  'Share link copied': 'Ссылка на разговор скопирована',
  'Create Debug Bundle': 'Создать Debug Bundle',
  'Debug bundle created: {0}': 'Debug Bundle создан: {0}',
  'Import external agents': 'Импорт внешних агентов',
  'No external agent settings found to import.': 'Настройки внешних агентов для импорта не найдены.',
  'Import': 'Импортировать',
  'Window header': 'Заголовок окна',
  'Choose between the custom Flutter titlebar and the OS-native window bar (recommended Flutter on Hyprland/Wayland).': 'Выбор между встроенным Flutter-заголовком и системным заголовком ОС (на Hyprland/Wayland рекомендуется Flutter).',
  'Flutter': 'Flutter',
  'Native': 'Нативный',
  'Gemini API Key (BYOK)': 'Gemini API Key (BYOK)',
  'Use your own Gemini API key for model requests.': 'Используйте собственный ключ Gemini API для запросов к моделям.',
  'API key active': 'API-ключ активен',
  'Saved key ({0})': 'Сохранённый ключ ({0})',
  'No Gemini API key configured': 'Ключ Gemini API не задан',
  'Not supported by current server': 'Не поддерживается текущим сервером',
  'Configure key': 'Настроить ключ',
  'Update key': 'Обновить ключ',
  'Clear key': 'Удалить ключ',
  'Enter Gemini API key…': 'Введите Gemini API-ключ…',
  'Save key': 'Сохранить ключ',
  'Gemini API key updated.': 'Ключ Gemini API обновлён.',
  'Gemini API key cleared.': 'Ключ Gemini API удалён.',
  'Hover info': 'Справка по символу (Hover)',
  'No hover information available at cursor.': 'Нет LSP-информации в позиции курсора.',
  'Suggested next prompt': 'Предложенный следующий запрос',
  'Tab to accept': 'Tab — принять',
  'Message agent': 'Написать агенту',
  'Message to {0}': 'Сообщение для {0}',
  'Enter message for agent…': 'Введите сообщение для агента…',
  'Message sent to agent.': 'Сообщение отправлено агенту.',
  'Open in extra pane': 'Открыть в дополнительной панели',
  'Additional conversations ({0})': 'Дополнительные разговоры ({0})',
  'Focus in Split View': 'Открыть в Split View',
  'Checkout commit': 'Переключиться на коммит',
  'Checked out commit {0}': 'Выполнен checkout коммита {0}',
  'Checkout failed': 'Не удалось выполнить checkout',
  'Delete worktree': 'Удалить worktree',
  'Delete worktree?': 'Удалить worktree?',
  'Workspace trust': 'Доверие к рабочей папке',
  'Mark the active workspace ({0}) as trusted for agent tools and MCP servers.': 'Пометить активную папку ({0}) как доверенную для инструментов агента и MCP-серверов.',
  'Native memories': 'Нативная память',
  'No native memories saved.': 'Сохранённых записей нативной памяти нет.',
  'Memory is managed by an installed plugin.': 'Памятью управляет установленный плагин.',
  'Enter OAuth code': 'Ввести OAuth-код',
  'Complete MCP OAuth: {0}': 'Завершить OAuth для MCP: {0}',
  'Paste authorization code…': 'Вставьте код авторизации…',
  'Disconnect OAuth': 'Отключить OAuth',
  'MCP OAuth disconnected.': 'OAuth для MCP отключён.',
  'Customization paths': 'Пути кастомизаций',
  'No custom path entries configured.': 'Дополнительные пути кастомизаций не настроены.',
  'Add path…': 'Добавить путь…',
  'Onboarding personas': 'Онбординг-персоны',
  'Browse starter personas and suggested workflows from the server.': 'Просмотр стартовых персон и готовых сценариев от сервера.',
  'No onboarding personas available.': 'Онбординг-персоны не найдены.',
  'Save as artifact': 'Сохранить как артефакт',
  'Media saved as artifact: {0}': 'Медиа сохранено как артефакт: {0}',
  'Failed to save media artifact.': 'Не удалось сохранить медиа-артефакт.',
  'Voice call debug': 'Диагностика голосовых вызовов',
  'Inspect recent voice call diagnostics for the active conversation.': 'Просмотр диагностических сессий голосовых вызовов активного разговора.',
  'View debug': 'Открыть диагностику',
  'No voice call sessions recorded for this conversation.': 'Для этого разговора нет записанных голосовых сессий.',
  'Trusted': 'Доверена',
  'Untrusted': 'Не доверена',
};
