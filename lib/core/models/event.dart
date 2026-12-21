class CoreEvent {
  const CoreEvent({required this.type, required this.raw});

  final String type;
  final Map<String, dynamic> raw;

  factory CoreEvent.fromJson(Map<String, dynamic> json) => CoreEvent(
        type: json['type']?.toString() ?? 'unknown',
        raw: json,
      );
}
