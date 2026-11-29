import 'package:cloudcine/core/utils/filename_parser.dart';
import 'package:cloudcine/data/registry/adapter_registry.dart';
import 'package:cloudcine/domain/adapters/media_repository.dart';
import 'package:cloudcine/domain/entities/capabilities.dart';
import 'package:cloudcine/domain/entities/cloud_account.dart';
import 'package:cloudcine/domain/entities/drive_provider.dart';
import 'package:cloudcine/domain/entities/media_item.dart';
import 'package:cloudcine/domain/services/library_presence.dart';
import 'package:cloudcine/ui/pages/presence_check_page.dart';
import 'package:cloudcine/ui/providers/app_providers.dart';
import 'package:cloudcine/ui/providers/auth_providers.dart';
import 'package:cloudcine/ui/providers/library_presence_providers.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_drive.dart';

/// 「检查失效文件」页的两条主路径。
///
/// 这一页最容易错的地方**不在布局**，而在「说了什么」：它会把用户库里
/// 的文件清掉，所以文案必须同时说清三件事 —— 这些文件确实没了、
/// 只动本地索引、以及这次检查有没有查全。下面两条断言钉的正是这些句子。
class _FakeAuth extends AuthController {
  @override
  Future<AuthState> build() async => AuthState(
        accounts: {
          DriveProvider.quark: CloudAccount(
            provider: DriveProvider.quark,
            authMode: AuthMode.browserCookie,
            authorizedAt: DateTime(2026, 11, 20),
          ),
        },
      );
}

class _FakePresence extends LibraryPresenceController {
  _FakePresence(this._initial);

  final LibraryPresenceState _initial;

  @override
  LibraryPresenceState build() => _initial;

  @override
  Future<int> removeMissing() async {
    final removed = state.outcome?.missing.length ?? 0;
    state = LibraryPresenceState(
      outcome: state.outcome?.copyWith(missing: const []),
      removed: removed,
    );
    return removed;
  }

  @override
  Future<void> start({required DriveProvider provider}) async {}
}

void main() {
  final ts = DateTime(2026, 11, 20);

  MediaItem item(String fileId) => MediaItem(
        provider: DriveProvider.quark,
        fileId: fileId,
        name: '剧集.S01E07.mkv',
        dirId: 'd1',
        dirPath: '/剧集/剧集/',
        groupKey: 'show',
        kind: MediaKind.episode,
        title: '剧集',
        episode: 7,
        sizeBytes: 1024 * 1024,
        firstSeenAt: ts,
        updatedAt: ts,
      );

  Future<void> pumpPage(
    WidgetTester tester,
    LibraryPresenceState state,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          adapterRegistryProvider.overrideWithValue(
            AdapterRegistry([FakeDriveAdapter(const {})]),
          ),
          mediaRepositoryProvider.overrideWithValue(InMemoryMediaRepository()),
          authControllerProvider.overrideWith(_FakeAuth.new),
          libraryPresenceControllerProvider
              .overrideWith(() => _FakePresence(state)),
        ],
        child: const MaterialApp(home: Scaffold(body: PresenceCheckPage())),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('查到失效文件：列出文件、说明只删本地索引，确认后移除', (tester) async {
    await pumpPage(
      tester,
      LibraryPresenceState(
        outcome: PresenceCheckOutcome(
          missing: [item('f1')],
          checkedFiles: 12,
          checkedDirs: 3,
          skippedDirs: 0,
          unknownFiles: 0,
          wasCancelled: false,
        ),
      ),
    );

    expect(find.text('找到 1 个失效文件'), findsOneWidget);
    expect(find.text('/剧集/剧集/剧集.S01E07.mkv'), findsOneWidget,
        reason: '要摊开具体是哪个文件，用户才敢确认 —— 只写一句「文件不存在」'
            '时他无法判断是不是程序认错了行');
    expect(find.textContaining('只删本地索引'), findsOneWidget,
        reason: '用户看到「移除」会担心删网盘上的东西，这句话必须写出来');

    await tester.tap(find.text('从媒体库移除这 1 个'));
    await tester.pumpAndSettle();

    // 二次确认框：再写一次代价与范围。
    expect(find.text('从媒体库移除？'), findsOneWidget);
    expect(find.textContaining('不会动网盘上的任何文件'), findsOneWidget);

    await tester.tap(find.text('移除 1 个'));
    await tester.pumpAndSettle();

    expect(find.text('已从媒体库移除 1 个文件'), findsOneWidget);
    expect(find.text('已移除 1 个失效文件'), findsOneWidget,
        reason: '移除完清单要消失，否则按钮还挂在「移除 1 个」上，'
            '用户会再点一次');
  });

  testWidgets('没查到失效文件：说清「都还在」，并且不出现移除按钮', (tester) async {
    await pumpPage(
      tester,
      LibraryPresenceState(
        outcome: const PresenceCheckOutcome(
          missing: [],
          checkedFiles: 42,
          checkedDirs: 5,
          skippedDirs: 0,
          unknownFiles: 0,
          wasCancelled: false,
        ),
      ),
    );

    expect(find.text('媒体库和网盘一致'), findsOneWidget);
    expect(find.textContaining('42 个文件都还在网盘上'), findsOneWidget);
    expect(find.textContaining('从媒体库移除'), findsNothing);
  });

  testWidgets('电视尺寸下不溢出', (tester) async {
    // ⚠️ 溢出在 Debug 下是黄黑斜纹，Release 下溢出部分直接被裁掉 ——
    // 后者看起来就像「那个按钮本来就没有」。
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(tester.view.reset);
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1.0;
    try {
      await pumpPage(
        tester,
        LibraryPresenceState(
          outcome: PresenceCheckOutcome(
            missing: [item('f1')],
            checkedFiles: 12,
            checkedDirs: 3,
            skippedDirs: 1,
            unknownFiles: 2,
            wasCancelled: false,
          ),
        ),
      );
      expect(tester.takeException(), isNull, reason: '检查页在电视宽度下溢出了');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
