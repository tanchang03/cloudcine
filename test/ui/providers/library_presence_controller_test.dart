import 'package:cloudcine/core/error/drive_error.dart';
import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:cloudcine/data/db/app_database.dart';
import 'package:cloudcine/data/db/media_repository_impl.dart';
import 'package:cloudcine/data/db/settings_store.dart';
import 'package:cloudcine/data/registry/adapter_registry.dart';
import 'package:cloudcine/domain/entities/drive_entry.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:cloudcine/domain/entities/media_item.dart';
import 'package:cloudcine/domain/entities/media_work.dart';
import 'package:cloudcine/domain/entities/stream_ticket.dart';
import 'package:cloudcine/ui/providers/app_providers.dart';
import 'package:cloudcine/ui/providers/library_presence_providers.dart';
import 'package:cloudcine/ui/providers/scan_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_drive.dart';

/// 「检查失效文件」控制器的接线。
///
/// 判定规则本身由 `test/domain/library_presence_test.dart` 覆盖；这里只钉
/// 两件**接线**上的事，它们出错时同样不报错：
///
///   1. 用户点「移除」之后，库里那些行**真的**没了，名下一条不剩的作品行
///      也一起走了（留着就是一张点进去什么都没有的空卡片）；
///   2. 扫描正在跑时不发起检查 —— 两边各有一个节流器，并发跑等于把实际
///      QPS 翻倍。
class _StreamDrive extends FakeDriveAdapter {
  _StreamDrive(super.tree, {this.missingIds = const {}});

  final Set<String> missingIds;

  @override
  Future<StreamTicket> resolveStream(String fileId, {String? qualityId}) async {
    if (missingIds.contains(fileId)) {
      throw const DriveException(
        type: DriveErrorType.notFound,
        message: 'file not exist',
      );
    }
    return StreamTicket(url: Uri.parse('https://example.test/$fileId'));
  }
}

/// 一个「扫描正在跑」的替身。
class _Scanning extends ScanController {
  @override
  ScanState build() => const ScanState(running: true);
}

void main() {
  late AppDatabase db;
  late DriftMediaRepository repo;

  setUp(() async {
    db = AppDatabase.memory();
    repo = DriftMediaRepository(db);
    // 单测里不要对网盘限速（默认 350ms 会让每个目录多等 350ms）。
    await SettingsStore(db).write(SettingKeys.scanIntervalMs, '0');
  });

  tearDown(() => db.close());

  ProviderContainer containerWith(
    FakeDriveAdapter drive, {
    List<Override> extra = const [],
  }) {
    final c = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        mediaRepositoryProvider.overrideWithValue(repo),
        adapterRegistryProvider.overrideWithValue(AdapterRegistry([drive])),
        ...extra,
      ],
    );
    addTearDown(c.dispose);
    return c;
  }

  DriveEntry file(String id, String name) =>
      DriveEntry(id: id, name: name, isDirectory: false);

  test('检查出失效文件后移除：库里的行没了，空作品也一起走', () async {
    // 库里 3 集，网盘上只剩第 2、3 集 —— 第 1 集被删了。
    final drive = _StreamDrive(
      {
        'd1': [file('e2', 'e2.mkv'), file('e3', 'e3.mkv')],
      },
      missingIds: {'e1'},
    );
    final c = containerWith(drive);

    await repo.upsertItems(
      [
        for (final id in ['e1', 'e2', 'e3'])
          _item(id, dirId: 'd1', groupKey: 'show'),
      ],
    );
    await repo.upsertWorks([_work('show', itemCount: 3)]);

    await c.read(libraryPresenceControllerProvider.notifier).start(
          provider: DriveProvider.quark,
        );

    final state = c.read(libraryPresenceControllerProvider);
    expect(state.error, isNull);
    expect(state.outcome?.missing.map((i) => i.fileId), ['e1']);

    final removed = await c
        .read(libraryPresenceControllerProvider.notifier)
        .removeMissing();

    expect(removed, 1);
    expect(await repo.itemById('quark:e1'), isNull);
    expect(await repo.itemById('quark:e2'), isNotNull);
    expect(c.read(libraryPresenceControllerProvider).outcome?.missing, isEmpty,
        reason: '移除之后清单要清掉，否则按钮还挂在「移除 1 个」上');
  });

  test('作品下一条不剩时，作品行也一起删掉（不留空卡片）', () async {
    final drive = _StreamDrive(
      {'d1': const <DriveEntry>[]},
      missingIds: {'e1'},
    );
    final c = containerWith(drive);

    await repo.upsertItems([_item('e1', dirId: 'd1', groupKey: 'solo')]);
    await repo.upsertWorks([_work('solo', itemCount: 1)]);

    await c.read(libraryPresenceControllerProvider.notifier).start(
          provider: DriveProvider.quark,
        );
    await c.read(libraryPresenceControllerProvider.notifier).removeMissing();

    expect(await repo.workByKey('solo'), isNull,
        reason: '只剩作品行的话，用户会看到一张点进去什么都没有的卡片，'
            '而它还占着分类栏的角标');
  });

  test('扫描正在跑时不发起检查', () async {
    final drive = _StreamDrive({'d1': const <DriveEntry>[]});
    final c = containerWith(
      drive,
      extra: [scanControllerProvider.overrideWith(_Scanning.new)],
    );

    await c.read(libraryPresenceControllerProvider.notifier).start(
          provider: DriveProvider.quark,
        );

    final state = c.read(libraryPresenceControllerProvider);
    expect(state.running, isFalse);
    expect(state.error, contains('正在扫描'));
    expect(drive.listedDirs, isEmpty,
        reason: '两边各有一个节流器，并发跑等于把实际 QPS 翻倍');
  });
}

MediaItem _item(String fileId, {required String dirId, required String groupKey}) =>
    MediaItem(
      provider: DriveProvider.quark,
      fileId: fileId,
      name: '$fileId.mkv',
      dirId: dirId,
      dirPath: '/剧/',
      groupKey: groupKey,
      kind: MediaKind.episode,
      firstSeenAt: DateTime(2026, 11, 20),
      updatedAt: DateTime(2026, 11, 20),
    );

MediaWork _work(String key, {required int itemCount}) => MediaWork(
      key: key,
      provider: DriveProvider.quark,
      kind: MediaKind.episode,
      title: key,
      itemCount: itemCount,
      updatedAt: DateTime(2026, 11, 20),
    );
