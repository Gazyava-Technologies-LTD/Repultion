/// Compares two semantic version strings (e.g. "2.39.0" vs "2.41.1").
/// Returns negative if [a] < [b], 0 if equal, positive if [a] > [b].
int compareSemver(String a, String b) {
  final pa = _parseSemverParts(a);
  final pb = _parseSemverParts(b);
  final len = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < len; i++) {
    final va = i < pa.length ? pa[i] : 0;
    final vb = i < pb.length ? pb[i] : 0;
    if (va != vb) return va.compareTo(vb);
  }
  return 0;
}

/// Returns true when [a] and [b] share the same major.minor release series
/// (e.g. "0.2.0+abc1234" and "0.2.4").
bool isSameMajorMinorVersion(String a, String b) {
  final pa = _parseSemverParts(a);
  final pb = _parseSemverParts(b);
  if (pa.length < 2 || pb.length < 2) return false;
  return pa[0] == pb[0] && pa[1] == pb[1];
}

List<int> _parseSemverParts(String raw) {
  var cleaned = raw.trim();
  if (cleaned.startsWith('v') || cleaned.startsWith('V')) {
    cleaned = cleaned.substring(1);
  }
  final dash = cleaned.indexOf('-');
  if (dash >= 0) cleaned = cleaned.substring(0, dash);
  final plus = cleaned.indexOf('+');
  if (plus >= 0) cleaned = cleaned.substring(0, plus);
  if (cleaned.isEmpty) return const [0];
  return cleaned
      .split('.')
      .map((part) => int.tryParse(part.trim()) ?? 0)
      .toList(growable: false);
}
