/// 版本号比较（纯函数）。
///
/// 在线升级要回答的唯一问题是「线上那个版本是不是比我现在的新」。
/// 版本号在仓库里统一是 `x.y.z`（见 `pubspec.yaml` 与 `tool/version.dart`），
/// 所以这里不做 SemVer 的预发布/构建元数据排序 —— 只把 `v` 前缀、`+build`
/// 后缀和 `-xxx` 后缀剥掉，再逐段按数字比。
///
/// ## 为什么不用字符串比大小
///
/// `'0.10.0' < '0.9.0'` 在字符串序里成立，而它会让 0.10.0 的用户永远收不到
/// 升级提示 —— 而且**没有任何报错**。这类 bug 只会在发到第 10 个 minor 时
/// 才露头，那时已经晚了。
library;

/// 把版本串归一成可比较的数字段。
///
/// `v0.1.20` → `[0, 1, 20]`；`0.1.20+120` → `[0, 1, 20]`；
/// `0.1.20-beta.1` → `[0, 1, 20]`。无法解析的段按 0 处理（升级检查宁可
/// 把「看不懂的版本」当成「不更新」，也不能因此崩掉整个设置页）。
List<int> versionParts(String raw) {
  var s = raw.trim();
  if (s.startsWith('v') || s.startsWith('V')) s = s.substring(1);
  final cut = s.indexOf(RegExp(r'[+-]'));
  if (cut >= 0) s = s.substring(0, cut);
  if (s.isEmpty) return const [0];
  return s
      .split('.')
      .map((p) => int.tryParse(p.trim()) ?? 0)
      .toList(growable: false);
}

/// 比较两个版本号。`a > b` 返回正数，`a < b` 返回负数，相等返回 0。
///
/// 段数不同时短的那边补 0：`0.2` 与 `0.2.0` 相等。
int compareVersions(String a, String b) {
  final pa = versionParts(a);
  final pb = versionParts(b);
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final x = i < pa.length ? pa[i] : 0;
    final y = i < pb.length ? pb[i] : 0;
    if (x != y) return x.compareTo(y);
  }
  return 0;
}

/// [candidate] 是否比 [current] 新。
bool isNewerVersion(String candidate, String current) =>
    compareVersions(candidate, current) > 0;
