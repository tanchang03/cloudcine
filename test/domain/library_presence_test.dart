import 'package:cloudcine/core/error/drive_error.dart';
import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:cloudcine/domain/adapters/cloud_drive_adapter.dart';
import 'package:cloudcine/domain/adapters/media_repository.dart';
import 'package:cloudcine/domain/entities/drive_entry.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:cloudcine/domain/entities/media_item.dart';
import 'package:cloudcine/domain/entities/scan_policy.dart';
import 'package:cloudcine/domain/entities/stream_ticket.dart';
import 'package:cloudcine/domain/services/library_presence.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_drive.dart';

/// 「库里的文件还在不在网盘上」的判定规则。
///
/// ## 为什么值得一个文件
///
/// 这套规则的每一种错法都**不会报错**，只会安静地产生坏结果：
///
///   - 把「没在原目录里找到」当成已删除 → 文件只是被移动了，用户好好的
///     片子被从库里清掉（要回来得重扫）；
///   - 把「列目录失败」当成已删除 → 一次超时清空一整个目录；
///   - 把限流 / 断网当成已删除 → 最糟的一类误报，用户一点确认就丢片；
///   - 反过来太保守（只信列目录）→ 用户删掉的片子在库里永远留着。
///
/// 所以下面每条断言都盯着一种具体后果。
class _PresenceDrive extends FakeDriveAdapter {
  _PresenceDrive(
    super.tree, {
    this.goneDirs = const {},
    this.missingIds = const {},
    this.streamFails = const {},
    super.failFor,
  });

  /// 这些目录在网盘上已经不存在了（整个目录被删）。
  final Set<String> goneDirs;

  /// 取链时回 `notFound` 的 fid —— 「服务端明确说没有这个文件」。
  final Set<String> missingIds;

  /// 取链时抛指定错误的 fid（模拟限流 / 网络 / 取链路由不给）。
  final Map<String, DriveException> streamFails;

  /// 被逐个确认过的 fid（按顺序）。
  final List<String> resolved = [];

  @override
  Future<DrivePage> listDirectory({
    required String dirId,
    String? pageToken,
    int? pageSize,
  }) async {
    if (goneDirs.contains(dirId)) {
      throw const DriveException(
        type: DriveErrorType.notFound,
        message: 'dir not exist',
      );
    }
    return super.listDirectory(
      dirId: dirId,
      pageToken: pageToken,
      pageSize: pageSize,
    );
  }

  @override
  Future<StreamTicket> resolveStream(String fileId, {String? qualityId}) async {
    resolved.add(fileId);
    final failure = streamFails[fileId];
    if (failure != null) throw failure;
    if (missingIds.contains(fileId)) {
      throw const DriveException(
        type: DriveErrorType.notFound,
        message: 'file not exist',
      );
    }
    return StreamTicket(url: Uri.parse('https://example.test/$fileId'));
  }
}

void main() {
  final ts = DateTime(2026, 11, 20);

  MediaItem item(String fileId, String dirId, {String dirPath = '/剧/'}) =>
      MediaItem(
        provider: DriveProvider.quark,
        fileId: fileId,
        name: '$fileId.mkv',
        dirId: dirId,
        dirPath: dirPath,
        groupKey: 'show',
        kind: MediaKind.episode,
        firstSeenAt: ts,
        updatedAt: ts,
      );

  DriveEntry file(String id, String name) =>
      DriveEntry(id: id, name: name, isDirectory: false);

  /// 一份**零延迟**的策略：单测不该为了节流真的睡 350ms。
  Future<
      ({
        LibraryPresenceChecker checker,
        _PresenceDrive drive,
        InMemoryMediaRepository repo,
      })> setup(
    List<MediaItem> items, {
    Map<String, List<DriveEntry>> tree = const {},
    Set<String> goneDirs = const {},
    Set<String> missingIds = const {},
    Map<String, DriveException> streamFails = const {},
  }) async {
    final drive = _PresenceDrive(
      tree,
      goneDirs: goneDirs,
      missingIds: missingIds,
      streamFails: streamFails,
    );
    final repo = InMemoryMediaRepository();
    await repo.upsertItems(items);
    final checker = LibraryPresenceChecker(
      registry: _Registry(drive),
      library: repo,
      policy: const ScanPolicy(minRequestInterval: Duration.zero),
    );
    return (checker: checker, drive: drive, repo: repo);
  }

  test('原目录里还在的文件：不算失效，也不用逐个确认', () async {
    final s = await setup(
      [item('f1', 'd1')],
      tree: {
        'd1': [file('f1', 'f1.mkv')],
      },
    );

    final out = await s.checker.check(DriveProvider.quark);

    expect(out.missing, isEmpty);
    expect(out.checkedFiles, 1);
    expect(out.skippedDirs, 0);
    expect(s.drive.resolved, isEmpty,
        reason: '列目录已经能证明它还在 —— 再取一次链是白花一次请求');
    expect(out.isExhaustive, isTrue);
  });

  test('原目录里找不到、但取链成功（被挪走了）：不算失效', () async {
    final s = await setup(
      [item('f1', 'd1')],
      tree: {
        'd1': const <DriveEntry>[],
      },
    );

    final out = await s.checker.check(DriveProvider.quark);

    expect(s.drive.resolved, ['f1'], reason: '候选必须逐个确认');
    expect(out.missing, isEmpty,
        reason: '文件只是被移动到别的目录，fid 不变、照样能播 —— '
            '拿「不在原目录」当已删除会误删用户好好的片子');
    expect(out.checkedFiles, 1);
  });

  test('原目录里找不到、取链回 notFound：确认失效', () async {
    final s = await setup(
      [item('f1', 'd1'), item('f2', 'd1')],
      tree: {
        'd1': [file('f2', 'f2.mkv')],
      },
      missingIds: {'f1'},
    );

    final out = await s.checker.check(DriveProvider.quark);

    expect(out.missing.map((i) => i.fileId), ['f1']);
    expect(out.checkedFiles, 2);
    expect(out.isExhaustive, isTrue);
  });

  test('限流 / 断网 / 取链路由不给：不下结论，算「无法确认」', () async {
    final s = await setup(
      [item('f1', 'd1'), item('f2', 'd1')],
      tree: {
        'd1': const <DriveEntry>[],
      },
      streamFails: {
        'f1': const DriveException(
          type: DriveErrorType.rateLimited,
          message: 'busy',
        ),
        'f2': const DriveException(
          type: DriveErrorType.fileTooLarge,
          message: '这条路由不给',
        ),
      },
    );

    final out = await s.checker.check(DriveProvider.quark);

    expect(out.missing, isEmpty,
        reason: '这些错误都只说明「这次没问成」，文件本身可能好好的');
    expect(out.unknownFiles, 2);
    expect(out.isExhaustive, isFalse,
        reason: '有两个文件没拿到结论，界面不能说成「都还在网盘上」');
  });

  test('目录列失败（超时）：整个目录的文件都不判断', () async {
    // 让 d1 列目录超时。
    final drive = _PresenceDrive(
      {
        'd1': const <DriveEntry>[],
      },
      failFor: {'d1'},
    );
    final repo = InMemoryMediaRepository();
    await repo.upsertItems([item('f1', 'd1'), item('f2', 'd1')]);
    final checker = LibraryPresenceChecker(
      registry: _Registry(drive),
      library: repo,
      policy: const ScanPolicy(minRequestInterval: Duration.zero),
    );

    final out = await checker.check(DriveProvider.quark);

    expect(out.missing, isEmpty,
        reason: '拿一份不完整的白名单去下结论，会把一整个目录的片子清空，'
            '而原因只是一次超时');
    expect(out.skippedDirs, 1);
    expect(out.checkedFiles, 0);
    expect(out.isExhaustive, isFalse,
        reason: '界面不能把这次说成「媒体库里没有失效文件」');
    expect(drive.resolved, isEmpty, reason: '连确认都不该发');
  });

  test('目录本身 notFound（整个目录被删）：里面的文件走确认流程', () async {
    final s = await setup(
      [item('f1', 'd1')],
      goneDirs: {'d1'},
      missingIds: {'f1'},
    );

    final out = await s.checker.check(DriveProvider.quark);

    expect(s.drive.resolved, ['f1'],
        reason: '目录没了是最典型的「用户删了整个文件夹」，'
            '这时跳过等于什么都没查到');
    expect(out.missing.map((i) => i.fileId), ['f1']);
    expect(out.skippedDirs, 0);
  });

  test('库里没有文件：一个请求都不发', () async {
    final s = await setup(const []);

    final out = await s.checker.check(DriveProvider.quark);

    expect(out.checkedFiles, 0);
    expect(out.missing, isEmpty);
    expect(s.drive.listedDirs, isEmpty);
    expect(s.drive.resolved, isEmpty);
  });

  test('中途取消：已确认的照报，没轮到的保持原样', () async {
    final s = await setup(
      [item('f1', 'd1'), item('f2', 'd2')],
      tree: {
        'd1': const <DriveEntry>[],
        'd2': const <DriveEntry>[],
      },
      missingIds: {'f1', 'f2'},
    );

    final token = PresenceCheckCancellation()..cancel();
    final out = await s.checker.check(DriveProvider.quark, cancel: token);

    expect(out.wasCancelled, isTrue);
    expect(out.missing, isEmpty);
    expect(s.drive.listedDirs, isEmpty, reason: '取消要在请求边界立刻生效');
  });

  test('候选数量超过上限：中止并说明原因，而不是打上千次请求', () async {
    final items = [for (var i = 0; i < 400; i++) item('f$i', 'd1')];
    final s = await setup(items, tree: {'d1': const <DriveEntry>[]});

    final out = await s.checker.check(DriveProvider.quark);

    expect(out.error, isNotNull);
    expect(out.missing, isEmpty);
    expect(s.drive.resolved, isEmpty,
        reason: '超过上限说明更像列目录异常，继续逐个问只会把限流线顶穿');
  });
}

/// 只有一家网盘的注册表（`AdapterRegistry` 的真实实现就够，这里避免
/// 在单测里构造整个组合根）。
class _Registry implements DriveAdapterRegistry {
  _Registry(this._adapter);

  final _PresenceDrive _adapter;

  @override
  _PresenceDrive? adapterFor(DriveProvider provider) =>
      provider == DriveProvider.quark ? _adapter : null;

  @override
  _PresenceDrive requireAdapter(DriveProvider provider) {
    final a = adapterFor(provider);
    if (a == null) throw StateError('没有适配器');
    return a;
  }

  @override
  List<_PresenceDrive> get all => [_adapter];

  @override
  List<DriveProvider> get providers => [DriveProvider.quark];
}
