import 'dart:convert';
import 'dart:io';

import 'package:url_launcher/url_launcher.dart';

import '../../core/diagnostics/diag_log.dart';
import '../../domain/entities/app_update.dart';
import 'update_client.dart';

/// 安装动作的结果。
class InstallOutcome {
  const InstallOutcome({required this.message, this.requiresExit = false});

  /// 给用户看的一句话（下载完成之后该做什么）。
  final String message;

  /// 是否要立刻退出应用。
  ///
  /// Windows 的 MSI 必须先让旧进程退出才能覆盖文件；macOS 不需要（沙箱下
  /// 也做不到静默替换，见 [PlatformUpdateInstaller] 的说明）。
  final bool requiresExit;
}

/// 把下载好的安装包交给系统。
abstract class UpdateInstaller {
  Future<InstallOutcome> install(
    AppUpdate update,
    UpdateAsset asset,
    File file,
  );
}

/// 各平台真实的安装方式。
///
/// ## macOS 为什么不是「静默替换」
///
/// 本应用开了 **App Sandbox**，且安装包是 **ad-hoc 签名、未公证**（见
/// `release.yml` 的 macOS job）。这两条叠在一起意味着：
///
///   * 沙箱不允许写 `/Applications`（那是容器外的路径），所以应用**无法**
///     自己覆盖自己的 bundle；
///   * 引入 Sparkle 之类的自动更新框架需要 Developer ID 签名 + 额外的 XPC
///     授权，短期不具备条件。
///
/// 因此 macOS 走「下载 → 打开安装包 → 用户拖入 Applications」这条标准路径：
/// 已经做到「检查、下载、打开」全自动，只剩最后一步系统要求的拖拽。
///
/// ## Windows
///
/// MSI 是 per-user 安装、带 `MajorUpgrade`（见 `windows/packaging/cloudcine.wxs`），
/// 用 `/passive` 可以在不弹 UAC 的情况下覆盖旧版。旧进程必须先退出，所以
/// 起一个**分离的 PowerShell**：等 3 秒 → 跑 msiexec → 重新启动应用，
/// 然后本进程立即退出。
class PlatformUpdateInstaller implements UpdateInstaller {
  const PlatformUpdateInstaller();

  @override
  Future<InstallOutcome> install(
    AppUpdate update,
    UpdateAsset asset,
    File file,
  ) async {
    if (Platform.isMacOS) return _installMacOS(asset, file);
    if (Platform.isWindows) return _installWindows(asset, file);
    throw UpdateException('当前平台不支持自动安装（${Platform.operatingSystem}）');
  }

  Future<InstallOutcome> _installMacOS(UpdateAsset asset, File file) async {
    diag.info('升级', '打开 macOS 安装包：${file.path}');
    var opened = false;
    try {
      opened = await launchUrl(
        Uri.file(file.path),
        mode: LaunchMode.externalApplication,
      );
    } catch (e) {
      diag.warn('升级', 'launchUrl 打开安装包失败：$e');
    }
    if (!opened) {
      // 沙箱下 `open` 子进程仍能通过 LaunchServices 打开文件；作为兜底。
      try {
        final r = await Process.run('open', [file.path]);
        opened = r.exitCode == 0;
        if (!opened) {
          diag.warn('升级', 'open 打开安装包失败：${r.stderr}');
        }
      } catch (e) {
        diag.warn('升级', 'open 子进程起不来：$e');
      }
    }
    if (!opened) {
      throw UpdateException(
        '无法自动打开安装包，请到 ${file.parent.path} 手动打开 ${asset.name}',
      );
    }

    final isDmg = asset.extension == 'dmg';
    return InstallOutcome(
      message:
          isDmg
              ? '已打开安装镜像。把「云影 CloudCine」拖进 Applications 覆盖旧版，'
                  '然后重新打开应用即可完成升级。'
              : '已打开安装包。解压后把「云影 CloudCine」拖进 Applications 覆盖旧版，'
                  '然后重新打开应用即可完成升级。',
    );
  }

  Future<InstallOutcome> _installWindows(UpdateAsset asset, File file) async {
    if (asset.extension != 'msi') {
      // zip 免安装包没法静默覆盖正在运行的 exe：打开所在文件夹让用户手动解压。
      diag.info('升级', 'Windows 非 MSI 包，定位到文件：${file.path}');
      await Process.run('explorer.exe', ['/select,', file.path]);
      return const InstallOutcome(
        message: '已下载免安装包并在资源管理器中定位。解压后覆盖旧目录，再重新打开应用。',
      );
    }

    final script = File(
      '${file.parent.path}${Platform.pathSeparator}cloudcine-update.ps1',
    );
    // ⛔ 用 PowerShell 而不是 .bat：临时目录可能带中文用户名，cmd 的代码页
    //    与 UTF-8 脚本很容易对不上；PowerShell 5.1 认 UTF-8 BOM。
    //    单引号字符串里路径里的单引号要写成两个。
    String ps(String s) => "'${s.replaceAll("'", "''")}'";
    final content = '''
\$ErrorActionPreference = 'Stop'
Start-Sleep -Seconds 3
\$msi = ${ps(file.path)}
\$oldExe = ${ps(Platform.resolvedExecutable)}
\$installedExe = Join-Path \$env:LOCALAPPDATA 'Programs\\CloudCine\\cloudcine.exe'
\$p = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', \$msi, '/passive', '/norestart') -Wait -PassThru
if (\$p.ExitCode -eq 0 -or \$p.ExitCode -eq 3010) {
  if (Test-Path \$installedExe) { Start-Process -FilePath \$installedExe }
  elseif (Test-Path \$oldExe) { Start-Process -FilePath \$oldExe }
}
''';
    // ⛔ 必须显式 `utf8` + BOM：`SystemEncoding` 在 Windows 上是系统代码页
    //    （中文系统是 GBK），用它写 UTF-8 BOM 会直接写坏；而 PowerShell 5.1
    //    在没有 BOM 时按 ANSI 代码页读脚本，中文路径会乱码。
    await script.writeAsString('\uFEFF$content', encoding: utf8);

    diag.info('升级', '启动 Windows 静默升级：${script.path}');
    await Process.start('powershell.exe', [
      '-NoProfile',
      '-ExecutionPolicy',
      'Bypass',
      '-WindowStyle',
      'Hidden',
      '-File',
      script.path,
    ], mode: ProcessStartMode.detached);

    return const InstallOutcome(
      message: '正在安装新版本，应用即将退出；安装完成后会自动重新打开。',
      requiresExit: true,
    );
  }
}
