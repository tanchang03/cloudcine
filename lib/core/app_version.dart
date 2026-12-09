/// 应用版本号的**唯一 Dart 落点**。
///
/// ⛔⛔ **不要手改这个字面量** —— 它是 `pubspec.yaml` 的 `version:` 的派生值，
/// 由 `tool/version.dart` 写入（`dart tool/version.dart` 同步 /
/// `--check` 校验）。CI 的 `version-guard` job 与
/// `test/core/version_consistency_test.dart` 都会在漂移时直接失败。
///
/// ## 为什么单独一个文件，而不是留在设置页
///
/// 这个值现在有两个使用方：
///   1. 设置页「关于」里显示给用户看；
///   2. **在线升级**（`lib/data/update/update_client.dart`）拿它和最新版本比大小。
///
/// 留在 `settings_page.dart` 里的话，升级模块就得 import 一个页面文件 ——
/// 领域层依赖 UI 层，方向反了，而且页面文件还会把一整棵 widget 树拖进单测。
///
/// ## 历史教训（2026-10-11）
///
/// tag 是 v0.1.6 时设置页还写着 0.1.0，pubspec 是 0.1.1、Android 是 0.1.1
/// —— 同一个版本在三个地方三个样。现在四个落点（本文件、pubspec、
/// Android versionName/versionCode）由同一个脚本守。
const String kAppVersion = '0.1.20';
