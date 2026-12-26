/// Compares two semantic version strings (e.g. "2.39.0" vs "2.41.1")
/// following SemVer 2.0 precedence (core, stable > pre-release, identifiers;
/// `+build` metadata is ignored), matching Rust `parse_semver_key`.
/// Returns negative if [a] < [b], 0 if equal, positive if [a] > [b].
int compareSemver(String a, String b) {
  final pa = _parseSemver(a);
  final pb = _parseSemver(b);
  final coreLen = pa.core.length > pb.core.length
      ? pa.core.length
      : pb.core.length;
  for (var i = 0; i < coreLen; i++) {
    final va = i < pa.core.length ? pa.core[i] : 0;
    final vb = i < pb.core.length ? pb.core[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  if (pa.isStable != pb.isStable) {
    return pa.isStable ? 1 : -1;
  }
  final preLen = pa.prerelease.length < pb.prerelease.length
      ? pa.prerelease.length
      : pb.prerelease.length;
  for (var i = 0; i < preLen; i++) {
    final cmp = _comparePrereleaseId(pa.prerelease[i], pb.prerelease[i]);
    if (cmp != 0) return cmp;
  }
  return pa.prerelease.length.compareTo(pb.prerelease.length);
}

/// Returns true when [a] and [b] share the same major.minor release series
/// (e.g. "0.2.0+abc1234" and "0.2.4").
bool isSameMajorMinorVersion(String a, String b) {
  final pa = _parseSemver(a).core;
  final pb = _parseSemver(b).core;
  if (pa.length < 2 || pb.length < 2) return false;
  return pa[0] == pb[0] && pa[1] == pb[1];
}

typedef _ParsedSemver = ({
  List<int> core,
  bool isStable,
  List<Object> prerelease,
});

_ParsedSemver _parseSemver(String raw) {
  var cleaned = raw.trim();
  while (cleaned.startsWith('v') || cleaned.startsWith('V')) {
    cleaned = cleaned.substring(1);
  }
  final plus = cleaned.indexOf('+');
  if (plus >= 0) cleaned = cleaned.substring(0, plus);
  final dash = cleaned.indexOf('-');
  final coreStr = dash >= 0 ? cleaned.substring(0, dash) : cleaned;
  final preStr = dash >= 0 ? cleaned.substring(dash + 1) : null;
  final core = coreStr.isEmpty
      ? const [0]
      : coreStr
            .split('.')
            .map((part) => int.tryParse(part.trim()) ?? 0)
            .toList(growable: false);
  final prerelease = preStr == null
      ? const <Object>[]
      : preStr.split('.').map<Object>(_parsePrereleaseId).toList(growable: false);
  return (core: core, isStable: preStr == null, prerelease: prerelease);
}

Object _parsePrereleaseId(String part) {
  if (part.isNotEmpty && _isAsciiDigits(part)) {
    final numeric = int.tryParse(part);
    if (numeric != null && numeric >= 0) return numeric;
  }
  return part;
}

bool _isAsciiDigits(String value) {
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 48 || code > 57) return false;
  }
  return true;
}

int _comparePrereleaseId(Object a, Object b) {
  if (a is int && b is int) return a.compareTo(b);
  if (a is int) return -1;
  if (b is int) return 1;
  return (a as String).compareTo(b as String);
}
