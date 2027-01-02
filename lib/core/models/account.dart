import '../../l10n/messages.dart';

String _resolvePlanBadge(
  String planName, {
  required bool isPro,
  bool fallbackToPlanName = false,
}) {
  final lower = planName.toLowerCase();
  if (lower.contains('ultra')) return 'ULTRA';
  if (lower.contains('free') ||
      lower.contains('standard') ||
      lower.contains('starter')) {
    return '';
  }
  if (lower.contains('pro')) return 'PRO';
  if (lower.contains('plus')) return 'PLUS';
  if (lower.contains('enterprise')) return 'ENT';
  if (lower.contains('team')) return 'TEAM';
  if (isPro) return 'PRO';
  if (fallbackToPlanName && planName.isNotEmpty) return planName;
  return '';
}

class AccountProfile {
  const AccountProfile({
    required this.id,
    required this.appDataDir,
    this.email = '',
    this.userName = '',
    this.planName = '',
    this.isPro = false,
    this.label = '',
    this.isolated = false,
    this.sharedQuotaSubscription = false,
  });

  final String id;
  final String appDataDir;
  final String email;
  final String userName;
  final String planName;
  final bool isPro;
  final String label;
  final bool isolated;
  final bool sharedQuotaSubscription;

  String get displayTitle => displayTitleFor('en');

  String displayTitleFor(String language) {
    if (email.isNotEmpty) return email;
    if (userName.isNotEmpty) return userName;
    if (label.isNotEmpty) return label;
    return id == 'default' ? translate(language, 'Default account') : id;
  }

  String get planBadge =>
      _resolvePlanBadge(planName, isPro: isPro, fallbackToPlanName: true);

  AccountProfile copyWith({
    String? email,
    String? userName,
    String? planName,
    bool? isPro,
    String? label,
    bool? isolated,
    bool? sharedQuotaSubscription,
  }) =>
      AccountProfile(
        id: id,
        appDataDir: appDataDir,
        email: email ?? this.email,
        userName: userName ?? this.userName,
        planName: planName ?? this.planName,
        isPro: isPro ?? this.isPro,
        label: label ?? this.label,
        isolated: isolated ?? this.isolated,
        sharedQuotaSubscription:
            sharedQuotaSubscription ?? this.sharedQuotaSubscription,
      );

  factory AccountProfile.fromJson(Map<String, dynamic> json) => AccountProfile(
        id: json['id'] as String? ?? 'default',
        appDataDir: json['appDataDir'] as String? ?? 'antigravity',
        email: json['email'] as String? ?? '',
        userName: json['userName'] as String? ?? '',
        planName: json['planName'] as String? ?? '',
        isPro: json['isPro'] as bool? ?? false,
        label: json['label'] as String? ?? '',
        isolated: json['isolated'] as bool? ?? false,
        sharedQuotaSubscription: json['sharedQuotaSubscription'] == true,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'appDataDir': appDataDir,
        'email': email,
        'userName': userName,
        'planName': planName,
        'isPro': isPro,
        'label': label,
        'isolated': isolated,
        'sharedQuotaSubscription': sharedQuotaSubscription,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AccountProfile &&
          id == other.id &&
          appDataDir == other.appDataDir &&
          email == other.email &&
          userName == other.userName &&
          planName == other.planName &&
          isPro == other.isPro &&
          label == other.label &&
          isolated == other.isolated &&
          sharedQuotaSubscription == other.sharedQuotaSubscription;

  @override
  int get hashCode => Object.hash(
        id,
        appDataDir,
        email,
        userName,
        planName,
        isPro,
        label,
        isolated,
        sharedQuotaSubscription,
      );
}

class AuthStatus {
  const AuthStatus({
    this.hasValidAuth = false,
    this.uiMessage = '',
    this.projectId = '',
    this.organizationName = '',
    this.userEmail = '',
    this.userName = '',
    this.planName = '',
    this.isPro = false,
    this.failureSummary,
  });

  final bool hasValidAuth;
  final String uiMessage;
  final String projectId;
  final String organizationName;
  final String userEmail;
  final String userName;
  final String planName;
  final bool isPro;
  final String? failureSummary;

  String get planBadge => _resolvePlanBadge(planName, isPro: isPro);

  factory AuthStatus.fromAuthResult(
    Map<String, dynamic> raw, {
    String userEmail = '',
    String userName = '',
    String planName = '',
    bool isPro = false,
  }) {
    final ar = (raw['authResult'] as Map<String, dynamic>?) ?? raw;
    final valid = ar['hasValidAuth'] == true;
    String? failure;
    if (!valid) {
      if (ar['generalError'] is Map && (ar['generalError'] as Map).isNotEmpty) {
        failure = (ar['generalError']['message'] ?? ar['generalError']).toString();
      } else if (ar['ineligible'] is Map && (ar['ineligible'] as Map).isNotEmpty) {
        failure = (ar['ineligible']['message'] ?? 'Account ineligible').toString();
      } else if (ar['tosViolation'] is Map && (ar['tosViolation'] as Map).isNotEmpty) {
        failure = (ar['tosViolation']['message'] ?? 'Terms of Service required').toString();
      } else if (ar['verificationRequired'] is Map &&
          (ar['verificationRequired'] as Map).isNotEmpty) {
        failure = 'Account verification required';
      } else if (ar['licenseRequired'] is Map) {
        final msg = (ar['licenseRequired'] as Map)['message']?.toString().trim() ?? '';
        failure = msg.isNotEmpty ? msg : 'License required for this account';
      }
    }
    return AuthStatus(
      hasValidAuth: valid,
      uiMessage: ar['uiMessage']?.toString() ?? '',
      projectId: ar['projectId']?.toString() ?? '',
      organizationName: ar['organizationName']?.toString() ?? '',
      userEmail: userEmail,
      userName: userName,
      planName: planName,
      isPro: isPro,
      failureSummary: failure,
    );
  }
}

class GeminiApiKeyStatus {
  const GeminiApiKeyStatus({
    this.hasSavedKey = false,
    this.supported = false,
    this.active = false,
    this.errorMessage = '',
    this.restartMessage = '',
    this.savedKeyLength = 0,
    this.savedKeySuffix = '',
  });

  final bool hasSavedKey;
  final bool supported;
  final bool active;
  final String errorMessage;
  final String restartMessage;
  final int savedKeyLength;
  final String savedKeySuffix;

  String get maskedPreview {
    if (!hasSavedKey) return '';
    if (savedKeySuffix.isNotEmpty) return '••••$savedKeySuffix';
    if (savedKeyLength > 0) return '•••• ($savedKeyLength)';
    return '••••';
  }

  factory GeminiApiKeyStatus.fromJson(Map<String, dynamic> json) =>
      GeminiApiKeyStatus(
        hasSavedKey: json['hasSavedKey'] == true,
        supported: json['supported'] == true,
        active: json['active'] == true,
        errorMessage: json['errorMessage']?.toString().trim() ?? '',
        restartMessage: json['restartMessage']?.toString().trim() ?? '',
        savedKeyLength: (json['savedKeyLength'] as num?)?.toInt() ?? 0,
        savedKeySuffix: json['savedKeySuffix']?.toString().trim() ?? '',
      );
}

class AvailableModelInfo {
  const AvailableModelInfo({
    required this.id,
    this.displayName = '',
    this.provider = '',
    this.description = '',
    this.recommended = false,
    this.disabled = false,
  });

  final String id;
  final String displayName;
  final String provider;
  final String description;
  final bool recommended;
  final bool disabled;

  String get label => displayName.isNotEmpty ? displayName : id;

  factory AvailableModelInfo.fromJson(Map<String, dynamic> json) {
    final nested = json['modelOrAlias'];
    final id = (json['modelId'] ??
            json['id'] ??
            json['model'] ??
            (nested is Map ? (nested['model'] ?? nested['alias']) : null))
        ?.toString()
        .trim() ??
        '';
    final displayName = (json['displayName'] ?? json['label'] ?? json['name'])
            ?.toString()
            .trim() ??
        '';
    return AvailableModelInfo(
      id: id,
      displayName: displayName,
      provider: json['provider']?.toString().trim() ?? '',
      description: json['description']?.toString().trim() ?? '',
      recommended: json['recommended'] == true || json['isRecommended'] == true,
      disabled: json['disabled'] == true,
    );
  }
}
