import 'package:clock/clock.dart';

import 'parsing.dart';

class ModelOption {
  const ModelOption({
    required this.label,
    required this.id,
    this.modelEnum,
    this.alias,
    this.provider = '',
    this.description = '',
    this.tagTitle = '',
    this.isRecommended = false,
    this.isBeta = false,
    this.isPremium = false,
    this.disabled = false,
    this.supportsImages = false,
    this.quotaRemainingFraction,
    this.quotaResetTime,
    this.isCustom = false,
    this.customModelInfoOverride,
  });

  final String label;
  final String id;
  final Object? modelEnum;
  final Object? alias;
  final String provider;
  final String description;
  final String tagTitle;
  final bool isRecommended;
  final bool isBeta;
  final bool isPremium;
  final bool disabled;
  final bool supportsImages;
  final double? quotaRemainingFraction;
  final String? quotaResetTime;
  final bool isCustom;
  final Map<String, dynamic>? customModelInfoOverride;

  DateTime? get parsedQuotaResetTime => parseTimestamp(quotaResetTime);

  /// Splits e.g. `"Gemini 4 Neon (High)"` into `("Gemini 4 Neon", "High")`.
  (String family, String variant) get familyAndVariant {
    final m = RegExp(r'^(.+?)\s*\(([^)]+)\)\s*$').firstMatch(label.trim());
    if (m != null) {
      return (m.group(1)!.trim(), m.group(2)!.trim());
    }
    return (label.trim(), '');
  }

  String get familyName => familyAndVariant.$1;
  String get variantLabel => familyAndVariant.$2;

  /// True when this option represents an Antigravity Orchestrator model
  /// capable of delegating execution via `planExecuteConfig.executionModel`.
  bool get isOrchestrator {
    final lowerLabel = label.toLowerCase();
    final lowerId = id.toLowerCase();
    return lowerLabel.contains('orchestrator') ||
        lowerId.contains('orchestrator');
  }

  /// Valid proto `Model` enum value for `CascadePlannerConfig.planModel`, or
  /// `null` when unspecified/absent.
  Object? get validPlanModelEnum {
    final v = modelEnum;
    if (v == null) return null;
    if (v is num) return v != 0 ? v : null;
    final s = v.toString().trim();
    if (s.isEmpty) return null;
    final upper = s.toUpperCase();
    if (upper == 'MODEL_UNSPECIFIED' || upper == '0' || upper == 'UNSPECIFIED') {
      return null;
    }
    return v;
  }

  /// True when this model can produce a valid protocol `ModelOrAlias` specifier
  /// (non-disabled, and for custom models backed by a real server `modelEnum`
  /// or `alias` rather than the synthetic `custom:<label>` UI ID).
  bool get hasValidProtocolModel {
    if (disabled) return false;
    if (validPlanModelEnum != null) return true;
    if (alias != null && alias.toString().trim().isNotEmpty) return true;
    return !isCustom && id.trim().isNotEmpty;
  }

  Map<String, dynamic>? toRequestedModelOrAliasJson() {
    final validEnum = validPlanModelEnum;
    if (validEnum != null) {
      return {'model': validEnum};
    }
    if (alias != null && alias.toString().trim().isNotEmpty) {
      return {'alias': alias};
    }
    if (!isCustom && id.trim().isNotEmpty) {
      return {'model': id};
    }
    return null;
  }

  Map<String, dynamic> toModelOrAliasJson() {
    final requested = toRequestedModelOrAliasJson();
    if (requested != null) return requested;
    return {'model': id};
  }

  factory ModelOption.fromJson(Map<String, dynamic> json, {DateTime? now}) {
    final moa = json['modelOrAlias'] as Map<String, dynamic>?;
    final modelEnum = moa?['model'] ?? json['model'];
    final alias = moa?['alias'] ?? json['alias'];
    final modelId = (json['modelId'] as String?)?.isNotEmpty == true
        ? json['modelId'] as String
        : (modelEnum?.toString() ?? alias?.toString() ?? json['label']?.toString() ?? '');
    final quota = switch (json['quotaInfo']) {
      final Map<String, dynamic> m => m,
      _ => null,
    };
    final rawFraction = quota?['remainingFraction'];
    final double? parsedFraction = switch (rawFraction) {
      final num n when n.isFinite => n.toDouble(),
      final String s => switch (double.tryParse(s.trim())) {
        final double d when d.isFinite => d,
        _ => null,
      },
      _ => null,
    };
    final rawResetTime = quota?['resetTime'];
    final resetTime = parseTimestamp(rawResetTime);
    final isActiveResetWindow =
        resetTime != null && resetTime.isAfter(now ?? clock.now());
    final resetTimeStr = rawResetTime is String
        ? rawResetTime
        : resetTime?.toUtc().toIso8601String();
    final double? quotaRemainingFraction = quota == null
        ? null
        : (parsedFraction ??
              (rawFraction == null && isActiveResetWindow ? 0.0 : null));
    return ModelOption(
      label: json['label']?.toString() ?? modelId,
      id: modelId,
      modelEnum: modelEnum,
      alias: alias,
      provider: json['provider']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      tagTitle: json['tagTitle']?.toString() ?? '',
      isRecommended: json['isRecommended'] == true,
      isBeta: json['isBeta'] == true,
      isPremium: json['isPremium'] == true,
      disabled: json['disabled'] == true,
      supportsImages: json['supportsImages'] == true,
      quotaRemainingFraction: quotaRemainingFraction,
      quotaResetTime: resetTimeStr,
    );
  }
}

class ModelFamilyGroup {
  const ModelFamilyGroup({
    required this.familyName,
    required this.provider,
    required this.variants,
    this.tagTitle = '',
    this.description = '',
    this.quotaRemainingFraction,
    this.quotaResetTime,
  });

  final String familyName;
  final String provider;
  final List<ModelOption> variants;
  final String tagTitle;
  final String description;
  final double? quotaRemainingFraction;
  final String? quotaResetTime;

  DateTime? get parsedQuotaResetTime => parseTimestamp(quotaResetTime);

  ModelOption get defaultVariant {
    for (final v in variants) {
      if (v.isRecommended && !v.disabled) return v;
    }
    for (final v in variants) {
      if (v.variantLabel.toLowerCase() == 'medium' && !v.disabled) return v;
    }
    for (final v in variants) {
      if (v.variantLabel.toLowerCase() == 'high' && !v.disabled) return v;
    }
    return variants.firstWhere(
      (v) => !v.disabled,
      orElse: () => variants.first,
    );
  }

  static List<ModelFamilyGroup> fromModels(List<ModelOption> models) {
    final map = <String, List<ModelOption>>{};
    final order = <String>[];
    for (final m in models) {
      final fam = m.familyName;
      if (!map.containsKey(fam)) {
        order.add(fam);
        map[fam] = [];
      }
      map[fam]!.add(m);
    }

    const tierRank = {'low': 0, 'medium': 1, 'high': 2, 'xhigh': 3};
    return [
      for (final fam in order)
        () {
          final list = List<ModelOption>.from(map[fam]!);
          list.sort((a, b) {
            final ra = tierRank[a.variantLabel.toLowerCase()] ?? 99;
            final rb = tierRank[b.variantLabel.toLowerCase()] ?? 99;
            return ra.compareTo(rb);
          });
          final first = list.first;
          final tag = list
              .map((v) => v.tagTitle)
              .firstWhere((t) => t.isNotEmpty, orElse: () => '');
          final desc = list
              .map((v) => v.description)
              .firstWhere((d) => d.isNotEmpty, orElse: () => '');
          final quotaSource =
              list
                  .where(
                    (v) =>
                        v.quotaRemainingFraction != null &&
                        v.quotaResetTime != null &&
                        v.quotaResetTime!.isNotEmpty,
                  )
                  .firstOrNull ??
              list
                  .where((v) => v.quotaRemainingFraction != null)
                  .firstOrNull ??
              list
                  .where(
                    (v) =>
                        v.quotaResetTime != null &&
                        v.quotaResetTime!.isNotEmpty,
                  )
                  .firstOrNull;
          final quota = quotaSource?.quotaRemainingFraction;
          final reset = quotaSource?.quotaResetTime;
          return ModelFamilyGroup(
            familyName: fam,
            provider: first.provider,
            variants: list,
            tagTitle: tag,
            description: desc,
            quotaRemainingFraction: quota,
            quotaResetTime: reset,
          );
        }(),
    ];
  }
}

class ModelModeOption {
  const ModelModeOption({
    required this.id,
    required this.displayName,
    this.description = '',
    this.defaultModelId = '',
  });

  final String id;
  final String displayName;
  final String description;
  final String defaultModelId;

  factory ModelModeOption.fromJson(Map<String, dynamic> json) => ModelModeOption(
        id: json['id']?.toString() ?? '',
        displayName: json['displayName']?.toString() ?? json['id']?.toString() ?? '',
        description: json['description']?.toString() ?? '',
        defaultModelId: json['defaultModelId']?.toString() ?? '',
      );
}

/// User-defined custom model entry persisted in `ui_preferences.json` and sent
/// via `CascadePlannerConfig.customModelInfoOverride` (mirrors Antigravity 2.0
/// `customModels` slice).
class CustomModelConfig {
  const CustomModelConfig({
    required this.label,
    required this.modelName,
    this.baseModelId = '',
    this.thinkingLevel = '',
  });

  final String label;
  final String modelName;
  final String baseModelId;
  final String thinkingLevel;

  String get optionId => 'custom:$label';

  Map<String, dynamic> toJson() => {
    'label': label,
    'modelName': modelName,
    if (baseModelId.isNotEmpty) 'baseModelId': baseModelId,
    if (thinkingLevel.isNotEmpty) 'thinkingLevel': thinkingLevel,
  };

  factory CustomModelConfig.fromJson(Map<String, dynamic> json) =>
      CustomModelConfig(
        label: json['label']?.toString().trim() ?? '',
        modelName: json['modelName']?.toString().trim() ?? '',
        baseModelId: json['baseModelId']?.toString().trim() ?? '',
        thinkingLevel: json['thinkingLevel']?.toString().trim() ?? '',
      );

  ModelOption toModelOption({List<ModelOption> baseModels = const []}) {
    final serverModels = baseModels.where((m) => !m.isCustom).toList();
    ModelOption? base;
    if (baseModelId.isNotEmpty) {
      for (final m in serverModels) {
        if (m.id == baseModelId ||
            m.modelEnum?.toString() == baseModelId ||
            m.alias?.toString() == baseModelId ||
            m.label == baseModelId) {
          base = m;
          break;
        }
      }
    } else if (serverModels.isNotEmpty) {
      for (final m in serverModels) {
        if (m.isRecommended && !m.disabled) {
          base = m;
          break;
        }
      }
      base ??= serverModels.firstWhere(
        (m) => !m.disabled,
        orElse: () => serverModels.first,
      );
    }
    final resolvedEnum = base?.validPlanModelEnum;
    final resolvedAlias = resolvedEnum == null ? base?.alias : null;
    final override = <String, dynamic>{
      'displayName': label,
      'chatModelName': modelName,
      'modelName': modelName,
      'modelId': ?resolvedEnum,
      if (thinkingLevel.isNotEmpty) 'thinkingLevel': thinkingLevel,
    };
    return ModelOption(
      label: label,
      id: optionId,
      modelEnum: resolvedEnum,
      alias: resolvedAlias,
      provider: 'custom',
      description: modelName,
      tagTitle: 'Custom',
      supportsImages: base?.supportsImages ?? true,
      isCustom: true,
      customModelInfoOverride: override,
    );
  }
}
