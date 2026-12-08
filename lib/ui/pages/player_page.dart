import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart';

import '../../core/diagnostics/diag_log.dart';
import '../../core/diagnostics/player_diag.dart';
import '../../core/diagnostics/resource_probe.dart';
import '../../core/utils/player_audio_effect.dart';
import '../../core/utils/seek_acceleration.dart';
import '../../core/utils/track_labels.dart';
import '../../data/db/settings_store.dart';
import '../../domain/entities/media_item.dart';
import '../../domain/entities/media_work.dart';
import '../../domain/entities/playback_preference.dart';
import '../../domain/entities/quality_option.dart';
import '../../domain/entities/subtitle_track.dart';
import '../../domain/services/episode_queue.dart';
import '../../domain/services/intro_marker.dart';
import '../../domain/services/playback_controller.dart';
import '../../domain/services/playback_exit_policy.dart';
import '../../domain/services/skip_learning.dart';
import '../../domain/services/work_skip_format.dart';
import '../platform/tv_osd_channel.dart';
import '../providers/app_providers.dart';
import '../providers/library_providers.dart';
import '../theme/app_theme.dart';
import '../widgets/anchored_menu.dart';
import '../widgets/buffered_slider.dart';
import '../widgets/common_widgets.dart';
import '../widgets/missing_media_dialog.dart';
import '../widgets/player_keys.dart';
import '../widgets/playback_surface.dart';
import '../widgets/player_tv_overlay.dart';
// `kPlayerTvSheetHeight` —— 字幕要抬到菜单上方，靠的就是这个高度。
import '../widgets/player_tv_panel.dart';

/// 遥控器 / 键盘上某个键，在当前上下文里该触发什么。
///
/// 抽成**纯函数**是为了可单测 —— 这套路由最典型的故障是「键名写错」：
/// Android TV 遥控器的中心 OK 键键码是 23，映射到
/// `LogicalKeyboardKey.select`，**不是 `enter`、也不是 `space`**。
/// 写错的后果是「按了没反应」，既不报错也不崩溃，只有断言能钉住它。
enum RemoteKeyAction {
  playPause,
  seekBack,
  seekForward,

  /// 沉浸模式下：把控制栏叫回来。
  ///
  /// TV 上**没有 Esc**，不补这条的话沉浸模式就是一间单向门。
  showControls,

  /// 非沉浸模式下按 Esc：退出播放页。
  pop,

  /// 数字键：跳到片子的 N%。
  ///
  /// 「是哪个数字」不在这里定 —— 这个枚举只回答「该干什么」，
  /// 具体百分比由 `player_keys.dart` 的 `seekFractionForKey` 从键本身读。
  /// 把比例塞进枚举会让它变成带载荷的密封类，而**两个播放器都要用它**
  /// （那个文件在 `ui/widgets/` 下，独立播放窗口也够得着）。
  seekPercent,

  /// 放行给焦点系统（移动焦点、激活按钮）。
  ignored,
}

/// 遥控器上「我们认识的」键。
///
/// ⚠️ 只能是 `final` 不能是 `const`：`LogicalKeyboardKey` 重写了 `==`，
/// 而常量集合的元素要求原生相等（`const_set_element_not_primitive_equality`）。
final Set<LogicalKeyboardKey> _remoteKeys = {
  // 数字键也要认。沉浸模式「第一下先把控制栏叫回来」的判据是「认不认得这个
  // 键」—— 漏掉数字键的话，用户按 5 只会换回控制栏，得按第二下才跳。
  ...seekDigitKeys.keys,
  LogicalKeyboardKey.select,
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.space,
  LogicalKeyboardKey.escape,
  LogicalKeyboardKey.arrowLeft,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.mediaPlayPause,
  LogicalKeyboardKey.mediaRewind,
  LogicalKeyboardKey.mediaFastForward,
};

/// 决定一个按键该干什么。
///
/// [stageFocused] = 焦点是否**真的落在画面上**（而不是某个按钮 / 菜单 / 遮罩上）。
/// 这个参数是整套 TV 交互的关键：
///   * 焦点在画面上 → OK = 播放/暂停、←/→ = 快退/快进；
///   * 焦点在按钮上 → 这三个键必须 `ignored`，交回焦点系统去「激活按钮 / 换焦点」。
/// 不区分的话，OK 会**既暂停又点按钮**，而 ←/→ 会**既快退又不换焦点**。
RemoteKeyAction resolveRemoteKey({
  required LogicalKeyboardKey key,
  required bool immersive,
  required bool stageFocused,
}) {
  // 沉浸模式优先：任何认识的键，第一下都用来把控制栏叫回来。
  //
  // ⚠️ 但**只在焦点真的落在画面上时**才算「第一下」。沉浸模式下控制栏根本
  // 没渲染，焦点照理只可能在画面上 —— 直到播放失败：那一层报错浮层是**独立
  // 的按钮**，它拿到焦点之后，用户按 OK 想点的是「重新取链」。
  // 不判 [stageFocused] 的话，那一下只会把控制栏叫回来（用户的原话就是
  // 「为啥一按遥控器就弹出 osd 菜单，而且我点不到报错按钮」），
  // 报错浮层上的三个按钮**永远按不到** —— 而它看起来完全正常。
  if (immersive && stageFocused && _remoteKeys.contains(key)) {
    return RemoteKeyAction.showControls;
  }

  // 数字键不挑焦点：它是**明确的意图**（「跳到 50%」），不像 OK / ←→ 那样
  // 在按钮上有别的含义。焦点停在控制栏里时按 5，用户要的仍然是跳转。
  if (isSeekDigit(key)) return RemoteKeyAction.seekPercent;

  // 这几个不挑焦点在哪：遥控器 / 键盘上的专用键，在任何位置都该生效。
  switch (key) {
    case LogicalKeyboardKey.mediaPlayPause || LogicalKeyboardKey.space:
      return RemoteKeyAction.playPause;
    case LogicalKeyboardKey.mediaRewind:
      return RemoteKeyAction.seekBack;
    case LogicalKeyboardKey.mediaFastForward:
      return RemoteKeyAction.seekForward;
    case LogicalKeyboardKey.escape:
      return RemoteKeyAction.pop;
  }

  // 焦点不在画面上时，OK 与方向键都属于焦点系统。
  if (!stageFocused) return RemoteKeyAction.ignored;

  switch (key) {
    case LogicalKeyboardKey.select || LogicalKeyboardKey.enter:
      return RemoteKeyAction.playPause;
    case LogicalKeyboardKey.arrowLeft:
      return RemoteKeyAction.seekBack;
    case LogicalKeyboardKey.arrowRight:
      return RemoteKeyAction.seekForward;
  }

  // ↑/↓ 一律放行：「从画面往下走到控制栏」靠的就是焦点遍历本身。
  return RemoteKeyAction.ignored;
}

/// TV 设置面板相关的按键该干什么。
///
/// ## 为什么要跟 [RemoteKeyAction] 分开，而且必须先判
///
/// 面板的开关**不是播放动作**，并且它必须在 [resolveRemoteKey] **之前**判：
/// 那里面「沉浸模式下任何认识的键 → `showControls`」这一条会把菜单键吃掉，
/// 于是沉浸状态下按菜单键只会把控制栏叫回来、面板永远打不开 ——
/// 而菜单键恰恰是这条需求点名要用的键。
enum TvPanelKeyAction {
  /// 与面板无关，交给 [resolveRemoteKey] 继续判。
  none,

  /// 唤出面板。
  open,

  /// 收起面板（菜单键再按一次）。
  close,
}

/// 决定一个按键要不要动 TV 设置面板。
///
/// ## 为什么 ↑ 只在「焦点真在画面上」时才接管
///
/// 电视的通行约定是画面里按 ↑ 唤出设置（YouTube / Netflix 都这样），而 ↑ 在
/// 画面上本来就是**空闲**的 —— 顶栏整块 `ExcludeFocus`，焦点挪不上去。
/// 但焦点一旦进了控制栏，↑ 就属于焦点遍历（用户要从下面走回去），
/// 这时接管会把「走回上一行」变成「弹出面板」。
///
/// ⚠️ 反过来说 **↓ 必须继续放行**：从画面往下走到控制栏（去够「设置」按钮）
/// 靠的就是它。所以这里只认 ↑，绝不认 ↓。
TvPanelKeyAction resolveTvPanelKey({
  required LogicalKeyboardKey key,
  required bool panelOpen,
  required bool stageFocused,
}) {
  // 菜单键（Android `KEYCODE_MENU` = 82 → `contextMenu`）。同一个键开 / 关。
  // 不挑焦点：它上面没有别的含义，任何位置按下去都该是「开设置」。
  if (key == LogicalKeyboardKey.contextMenu) {
    return panelOpen ? TvPanelKeyAction.close : TvPanelKeyAction.open;
  }
  if (key == LogicalKeyboardKey.arrowUp && !panelOpen && stageFocused) {
    return TvPanelKeyAction.open;
  }
  return TvPanelKeyAction.none;
}

/// 控制栏是否该在无操作超时后自动收起（进入沉浸）。
///
/// 抽成**纯函数**是为了可单测 —— 「什么时候藏」一旦散在定时器回调里，
/// 就会随按钮越来越多而漂移，且无法断言。判据（TV 遥控器通行约定）：
///   * 已经沉浸（控制栏已藏）→ 不用再藏；
///   * **暂停**时用户多半是停下来读字幕 / 调设置 → 藏了等于把正看的东西
///     盖掉，宁可不藏；
///   * 焦点不在画面上（进了控制栏按钮 / 字幕菜单）→ 用户正在操作，藏了
///     等于把控件从手底下抽走。
///
/// 注意它只看「能不能藏」，不看「过了多少秒」—— 超时由调用方的定时器负责。
/// 画面上该不该自动收起控制栏（进入沉浸）。
///
/// ## 判据只有两条
///
///   * **已经沉浸**（控制栏已藏）→ 不用再藏；
///   * **暂停**时用户多半是停下来读字幕 / 调设置 → 藏了等于把正看的东西
///     盖掉，宁可不藏。
///
/// ⚠️ 原来的判据还有一条 `stageFocused`（焦点必须在画面上）—— 但遥控器
/// 用 OK 暂停 / 恢复播放时，焦点**停留在控制栏按钮上**而不是画面，于是
/// 「暂停 → 恢复播放」之后 `stageFocused` 恒为 false，控制栏**永远不自动
/// 收起**（用户看到的「暂停再播放后控制栏一直挂着」）。去掉它之后，只要
/// 在播放且非沉浸，30 秒无操作就收起 —— 焦点在按钮上时 30 秒无操作也
/// 算「没在操作」，收起来是合理的。
bool shouldAutoHideControls({
  required bool immersive,
  required bool playing,
  required bool stageFocused,
}) =>
    !immersive && playing;

/// 画面上该不该显示「正在加载…」这一层。
///
/// 抽成**纯函数**是为了可单测（与 [shouldAutoHideControls] 同理）——
/// 「什么时候算加载」一旦散在 `build` 里，就会随状态字段增减而漂移。
///
/// ## 判据
///
/// 只有一条：`isLoading`。它同时被 `open()`（首次开播 / 换集 / 重试）与
/// `switchQuality`（切画质）置位 —— 这几件事用户都该看到「加载中 + 下载
/// 速率」的过渡（选完集 / 切完画质后 OSD 已收起，过渡层是唯一的反馈）。
/// `switchQuality` 的 `try/finally` 保证它一定会落回 false。
bool shouldShowSwitchVeil({
  required bool isLoading,
  required Duration duration,
}) =>
    isLoading;

/// 进播放页要播的那一条：**调用方直接给的优先**，没给才按 id 查库。
///
/// ## 为什么这条规则要单独抽出来
///
/// 写反了（永远查库）的表现是：目录视图里点一个**还没入库**的视频，弹出来
/// 一句「找不到这个媒体项。可能它已被重新扫描移除」—— 而用户点的那部片子
/// 就在网盘上，只是还没进库。播放页本身太重（media_kit + 跨引擎通道），
/// 整页测不划算，所以判据抽成这个函数、由用例钉死。
///
/// [lookup] 由调用方传进来（而不是在这里 `ref.read`）：这样用例能验
/// 「给了对象时**一次都没查库**」，而那正是这条规则的要害 —— 库里没有
/// 那一行，查一次只会白跑一趟并拿到 `null`。
@visibleForTesting
Future<MediaItem?> resolvePlayItem({
  required String itemId,
  required MediaItem? item,
  required Future<MediaItem?> Function(String itemId) lookup,
}) async =>
    item ?? await lookup(itemId);

/// 播放页。
///
/// ## 为什么**默认**只收 itemId，而 [PlayerPage.item] 是例外
///
/// 常规路径传的是 **itemId 而不是 `MediaItem` 对象**。看起来多绕一步，
/// 换来两件事：
///   1. 深链接 / 热重载后页面能自己恢复（对象传参会丢）；
///   2. 「播放」这件事的**全部前置条件**（字幕引用、默认清晰度、音量倍速、
///      是否自动加载字幕）都从库里现读，不会因为调用方忘了传某个参数
///      而静默用默认值。
///
/// 唯一的例外是 [PlayerPage.item]：目录视图允许**不先入库就直接播**，那一条
/// 库里根本没有，按 id 查必然查不到 —— 所以那种情况下调用方把对象一起带
/// 过来（见 [resolvePlayItem] 的规则），而**只有**那种情况才会用到它。
///
/// ## 控制栏为什么是自绘的
///
/// `media_kit_video` 自带一套 `AdaptiveVideoControls`，但它**不认识清晰度** ——
/// 网盘的清晰度是服务端转码梯度，mpv 侧只是换了一条 URL，对播放器来说
/// 就是「同一个文件」。清晰度菜单、字幕来源标注（网盘/内嵌）、
/// 音轨语言名这些都必须我们自己画。
class PlayerPage extends ConsumerStatefulWidget {
  const PlayerPage({super.key, required this.itemId, this.qualityId, this.item});

  final String itemId;

  /// 指定要播的清晰度档位（从详情页点某一档进来时用）。`null` = 用设置里的默认。
  final String? qualityId;

  /// 要播的媒体项**对象**。`null` = 去库里按 [itemId] 查。
  ///
  /// ## 为什么除了 id 还要能直接给对象
  ///
  /// 目录视图允许**不先入库就直接播**（`playDriveEntry`）：那条路手里有一个
  /// 现造的 `MediaItem`，而库里**没有这一行** —— 只给 id 的话，[PlayerPage]
  /// 查库查不到，只能报「找不到这个媒体项」，而用户点的那部片子就在网盘上。
  ///
  /// 走导航参数（go_router 的 `extra`）而不是在这里查一个旁路缓存：谁导航
  /// 过来、带的是哪一条，在调用点上一眼看得到。已经入库的条目也会带上它
  /// （同一个对象，省一次点查），所以这里**不区分**两种来源。
  final MediaItem? item;

  @override
  ConsumerState<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends ConsumerState<PlayerPage> {
  MediaItem? _item;
  String? _loadError;
  bool _ready = false;

  /// 在 `initState` 就抓住控制器，而不是等到 `dispose` 再 `ref.read`。
  ///
  /// 页面销毁时再去读 provider 属于「已经要走的人还回头翻抽屉」：
  /// provider 可能已经被销毁，行为不确定。
  late final PlaybackController _controller;

  /// 进度静默同步的触发器。与 [_controller] 同一个理由在 `initState` 抓住 ——
  /// 它只在 `dispose` 里用一次，而那一刻 `ref` 已经不该再被读。
  ///
  /// 「退出播放器」是进度同步的三个时机之一（另两个是启动与每 30 分钟）：
  /// 用户看完一集、退回列表，这一趟正好把刚才的进度推上云 ——
  /// 另一台设备下一秒打开就能接着看。
  late final ProgressSyncTrigger _progressSync;

  /// 是否**收起 OSD**（顶栏 + 控制栏）。
  ///
  /// ⚠️ 这个名字容易误导，它**与「全屏」无关** —— 画面在任何情况下都铺满整屏
  /// （两者是 `Stack` 里的覆盖关系，见 `build` 里那段注释）。
  /// 这个字段现在只回答一件事：OSD 露不露出来。
  ///
  /// TV 上进来就是 `true`（见 [didChangeDependencies]）——「点开一部片子」
  /// 就是「开始看」，干净的画面才是默认。桌面 / 手机保持 `false`：那边有鼠标，
  /// OSD 常驻更让人安心，也留着一个看得见的「怎么退出去」的出口。
  bool _immersive = false;

  /// 这一页是不是**已经**把 TV 的全屏打开过（沉浸 + 系统 UI 让位）。
  ///
  /// `dispose` 要据此还原，而那一刻再读 `AppTheme.isTvLayout(context)` 是不
  /// 安全的（`dependOnInheritedWidgetOfExactType` 在 dispose 里已经不允许），
  /// 所以把判据在这里存下来。
  bool _tvFullscreen = false;

  /// 画面区的焦点节点 —— 遥控器适配的核心判据。
  ///
  /// `hasPrimaryFocus` 回答的是「遥控器现在指的是画面，还是指某个按钮」。
  /// 只有焦点真的落在画面上时，OK 键才该是「播放/暂停」、←/→ 才该是「快退/快进」；
  /// 焦点一旦进到控制栏的按钮上，这两个键必须**放行**给焦点系统 ——
  /// 否则 OK 会既暂停又点按钮，←/→ 会既快退又不换焦点。
  final FocusNode _stageNode = FocusNode(debugLabel: 'player-stage');

  /// TV 右侧设置面板的焦点节点。**必须由页面持有**，理由见 [_openTvPanel]。
  final FocusNode _tvPanelNode = FocusNode(debugLabel: 'player-tv-panel');

  /// 报错浮层里**第一个动作按钮**的焦点节点（「返回」或空态的「返回」）。
  ///
  /// ## 为什么非要有它 —— 方向键**走不进**画面节点内部的按钮
  ///
  /// 报错浮层挂在 `Focus(focusNode: _stageNode)` **里面**，而 `_stageNode`
  /// 的矩形铺满整个画面区。方向键遍历的规则是「候选节点的矩形要完全在
  /// 当前节点之外」（`DirectionalFocusTraversalPolicy`），于是从画面往下按
  /// 只会**跳过浮层内部的按钮**、直接落到下面的控制栏 ——
  /// 用户的原话是「我无法将焦点切换到报错按钮中」。
  ///
  /// 所以只能由页面在错误出现时显式 `requestFocus` 过去，与 TV 面板
  /// （[_openTvPanel]）是同一套办法、同一个原因。
  final FocusNode _errorActionNode = FocusNode(debugLabel: 'player-error-action');

  /// 报错浮层当前**是否已经拿到焦点**（防止每帧重复 `requestFocus`）。
  bool _errorFocusGiven = false;

  /// 无操作收起控制栏（进入沉浸）的定时器。
  ///
  /// TV 通行约定是「遥控器静置一会儿就只剩画面」；但**每次按键都重置它** ——
  /// 用户正找按钮时把控件藏起来是最糟的时机。真机上这条行为肉眼可见，所以
  /// 它的判据抽成了 [shouldAutoHideControls]，定时器只负责倒计时。
  Timer? _idleHideTimer;

  /// 控制栏无操作后收起的时间。30 秒是 TV 的主流约定（足够读完一行字幕，
  /// 又不会让用户觉得「按了没反应」—— 因为唤回只要任意一键）。
  static const Duration _controlsIdleTimeout = Duration(seconds: 30);

  /// 长按 / 连按 ←→ 的步长累加（10 秒 → 30 → 60 → 5 分钟）。
  ///
  /// 状态放在页面里而不是全局：它描述的是「用户手上这一串按键」，
  /// 退出播放页就该忘掉。独立播放窗口另有一份（不同引擎，共享不了）。
  final SeekRepeatTracker _seekRepeat = SeekRepeatTracker();

  /// 「再按一次返回才退出」的双层确认。
  ///
  /// `PopScope` 的 `onPopInvoked` 在 TV 上只被系统返回键触发一次，而
  /// 用户按一次返回时我们只想关 OSD 面板 / 控制栏—— 只有第二次才真正退出。
  /// 这里用「距离上次按键过去了多久」作窗口，避免用户只是误触了一下就把
  /// 半集片子退掉了。
  int _backTapCount = 0;
  Timer? _backTapTimer;
  String? _backHint;



  /// 拖动进度条时的临时值。拖动过程中不能让 `position` 流把滑块拽回去。
  double? _dragFraction;

  /// 当前音轨 id。页面自己记：mpv 的 `tracks` 流只给列表，不给「当前选中」。
  String? _audioId;

  /// 当前作品（作品级数据：手标的片头区间在这里）。
  ///
  /// `_item` 是「这一集」，`_work` 是「这部剧」—— 片头区间是**作品级**的
  /// （见 `MediaWork.introStartMs` 的类文档：各集片头时长基本一致，
  /// 而逐集标记的代价高得没人会去标）。
  MediaWork? _work;

  /// 这一条**当前生效的播放偏好**（画质 / 音轨 / 字幕 / 字幕开关 / 音效）。
  ///
  /// ## 为什么在页面里留一份，而不是每次写库时现读
  ///
  /// 用户改一项时要写回去的是**完整的偏好**（仓储是整条覆盖写）。现读一次
  /// 当然也行，但那会多一次数据库往返 + 一次 JSON 解析，而这一份本来就
  /// 已经读出来过（`_openItem` 里），只是原先没地方放。
  ///
  /// ⚠️ 它必须**跟着当前这一集走**：`_openItem` 每次都会用新一集读到的值
  /// 覆盖它。漏了覆盖的话，「切到下一集 → 改字幕」会把上一集的偏好写进
  /// 下一集的行里 —— 而用户只看到「设置记住了错的」。
  PlaybackPreference _pref = const PlaybackPreference();

  /// 音效是否已经应用过。**进播放页后只应用一次**（切集不重来）。
  ///
  /// 与连播 / 跳片头同一待遇：音效描述的是**这台设备怎么接音箱**，与播
  /// 哪一集无关。切集时重下发会让 mpv 重配音频输出 —— 听感上是一次极短的
  /// 断音，而用户什么都没改。
  bool _audioEffectApplied = false;

  /// 设置：一集播完是否自动接下一集。
  bool _autoPlayNext = true;

  /// 设置：有片头标识时是否自动跳过。
  bool _skipIntro = true;

  /// 设置：全屏播放时右上角是否显示当前时间。**默认开**（`!= 'false'`）。
  ///
  /// 与 `_autoPlayNext` / `_skipIntro` 一样在 `_bootstrap` 里读一次、存进 State：
  /// 播放页不 watch `settingsProvider`（开关走 OSD 直接写库 + `setState`）。
  bool _showClock = true;

  /// 「低置信候选」已经提示到哪个样本数了。
  ///
  /// 每采到一条新样本都会重聚合一次，不拦的话第 1、2 集会反复弹同一条
  /// 提示。键是 `workKey#kind`，值是**上次提示时的样本数**：样本数变了
  /// （候选更可信了）才值得再问一次，否则就安静地继续攒。
  final Map<String, int> _skipSuggestionShown = {};

  /// TV 右侧设置面板是否打开。
  ///
  /// 它**不是**路由、也不是 `showModalBottomSheet` —— 面板只是画面 `Stack`
  /// 里的一层。走路由的话，「返回键是先关面板还是先退出播放」会变成两个地方
  /// 各自的决定，而电视上返回键是唯一的退出手段，分错一次就是「按了没反应」。
  bool _tvPanelOpen = false;

  /// 当前这块菜单是**原生 View** 画的那块，而不是 [PlayerTvOverlay]。
  ///
  /// 决定 `build` 里要不要跳过 Flutter 版菜单（两个都画就会重叠）。
  /// Android TV 上它恒为 `true`；只有原生侧没接住时才会退回 Flutter 版。
  bool _tvPanelIsNative = false;

  /// 同一部作品下的全部条目（「选集」用）。
  ///
  /// 与 `_playNextEpisode` 取的是**同一份**（`itemsForWork` 的并集）——
  /// 在这里缓存是为了让面板一开就能列出集数，而不是让用户盯着「—」等一次
  /// 数据库往返。空列表表示这一条不在库里（从「文件夹」直接播了没入库的
  /// 文件），那时面板里「选集」那一行不可调。
  List<MediaItem> _siblings = const [];

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // ⚠️ 这件事只能在这里做，不能放 `initState`：判据
    // `AppTheme.isTvLayout` 读的是 `MediaQuery.sizeOf(context)`，而
    // `initState` 阶段调 `dependOnInheritedWidgetOfExactType` 是禁止的。
    if (_tvFullscreen || !AppTheme.isTvLayout(context)) return;
    _tvFullscreen = true;

    // ## TV 上进来就收起 OSD
    //
    // 原来 `_immersive` 默认 `false`，于是顶栏 48 + 控制栏 64 一共 112px
    // 永远压在画面上 —— 而 16:9 的片子塞进剩下那一段里，上下再留两条黑边。
    // 用户的原话是「播放器并没有默认全屏」。
    //
    // 现在这两条已经改成**覆盖层**（画面尺寸恒定，见 `build`），但默认仍然
    // 收起：TV 上「点开一部片子 = 开始看」，干净的画面才是常态。
    //
    // 这里**直接改字段而不 `setState`**：`didChangeDependencies` 之后紧接着
    // 就是本帧的 `build`，再标一次脏没有意义。
    _immersive = true;

    // 系统层也一起让开（状态栏 / 导航栏）。电视盒子大多没有这两条，但有
    // 导航栏的机型上画面会被顶掉一条，而那是**应用管不到的地方**。
    // 退出播放页时在 `dispose` 里还原。
    unawaited(
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky),
    );
  }

  @override
  void initState() {
    super.initState();
    _controller = ref.read(playbackControllerProvider);
    _progressSync = ref.read(progressSyncTriggerProvider.notifier);
    // 播放状态一变就重算收起倒计时（见 [_onPlayStateChanged]）。
    _controller.addListener(_onPlayStateChanged);
    // 自动连播。**在这里挂、在 dispose 摘**：控制器是 Provider 级的单例，
    // 不摘的话它会在页面销毁之后继续持有这个 State 的闭包（`_onCompleted`
    // 里要 `setState` / 读 provider），下一次播完会打到已销毁的页面上。
    _controller.onCompleted = _onCompleted;
    // 片头 / 片尾的**自动学习**。与 `onCompleted` 同理：**在这里挂、在
    // `dispose` 摘** —— 控制器是 Provider 级单例，不摘的话它会在页面销毁
    // 之后继续持有这个 State 的闭包，而 `_onSkipAnchor` 要写库 + `setState`。
    _controller.onSkipAnchor = _onSkipAnchor;
    _controller.onOutroReached = _onOutroReached;
    // 原生 TV 菜单（`android/.../TvOsdView.kt`）的两个事件。与 `onCompleted`
    // 同理：**在这里挂、在 `dispose` 摘** —— 不摘的话原生侧一次 `onClose`
    // 会打到已经销毁的这个 State 上。
    TvOsdChannel.attach(
      onActivate: _onTvOsdActivate,
      onClose: _closeTvPanel,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  /// 一集播完。自动接下一集（设置里关掉时什么都不做）。
  void _onCompleted() {
    if (!_autoPlayNext) return;
    unawaited(_playNextEpisode());
  }

  /// 找同一部作品里的下一集并打开它。
  ///
  /// 「下一集是哪一条」的规则本体在 [EpisodeQueue]（两个播放器共用）——
  /// 这里只负责取列表、把当前项交出去、然后把结果播起来。
  ///
  /// [reportSwitch] 见 [_openEpisode]：**自动跳过片尾引起的切集必须传
  /// `false`**，否则那条切集会变成一条样本，而它恰恰是我们自己跳的。
  Future<void> _playNextEpisode({bool reportSwitch = true}) async {
    final current = _item;
    if (current == null) return;

    final repo = ref.read(mediaRepositoryProvider);
    // `itemsForWork` 取的是**并集**（含折叠过来的那些目录），与详情页
    // 剧集列表同一口径 —— 否则跨目录归一的剧集会「播到第 3 集就断了」。
    final siblings = await repo.itemsForWork(current.groupKey);
    final next = EpisodeQueue.nextAfter<MediaItem>(
      entries: siblings,
      idOf: (i) => i.id,
      currentId: current.id,
      isExtra: (i) => i.isSampleOrExtra,
    );

    if (next == null) {
      // 不是错误：最后一集播完就该停（见 `EpisodeQueue` 第 3 条 ——
      // 循环重播会让睡着的用户被整夜播放）。
      diag.info('播放', '没有下一集了：${current.displayTitle}');
      return;
    }
    if (!mounted) return;

    diag.info('播放', '自动连播 → ${next.displayTitle}');
    await _openEpisode(next, reportSwitch: reportSwitch);
  }

  /// 切到某一集。**自动连播与面板「选集」都走这里**，[_bootstrap] 不走。
  ///
  /// ⛔ 与 [_openItem] 的唯一区别：切之前把「这一集看到哪儿了」报给学习器。
  ///    那是**片尾唯一的信号来源**（见 `SkipAnchorCollector.noteEpisodeSwitch`），
  ///    漏了它整套学习就只能学出片头。
  ///
  /// ## ⛔ [reportSwitch] 为什么必须存在
  ///
  /// 「自动跳过片尾」也会切集，但那次切集**不能**被记成样本 —— 采样点就是
  /// 我们按学习结论跳过去的那个位置，它会变成一条「用户在这儿不想看了」的
  /// 正样本，把结论自己喂大：下一轮中位数更靠前，再下一轮更靠前……
  /// 几次之后片尾会爬到正片中间。这是**自我实现**，而它看起来完全像
  /// 「越学越准」。
  Future<void> _openEpisode(MediaItem item, {bool reportSwitch = true}) async {
    if (reportSwitch) _controller.noteEpisodeSwitch();
    await _openItem(item);
  }

  /// 改一项偏好并**立刻写库**。
  ///
  /// 顺序是「先更新本地、再写库」：本地那份是 UI 立刻要用的（菜单打勾、
  /// 按钮状态），而写库只决定「下次还记不记得」。反过来等一次数据库往返，
  /// 用户会觉得点了没反应。
  ///
  /// 写库失败**不影响本次播放**，只留一条 warn —— 但必须留痕，否则用户
  /// 下次打开发现设置又变回去了，而日志里一条线索都没有。
  Future<void> _savePref(
    PlaybackPreference Function(PlaybackPreference current) update,
  ) async {
    final next = update(_pref);
    // 值没变就不写：菜单里点中当前那一项是常事，白跑一次写库（以及一次
    // `setState`）没有意义。
    if (next == _pref) return;
    setState(() => _pref = next);

    final item = _item;
    if (item == null) return;
    try {
      await ref
          .read(mediaRepositoryProvider)
          .savePlaybackPreference(item.id, item.groupKey, next);
    } catch (e) {
      diag.warn('播放', '播放偏好没能存下来（本次播放已生效）：$e');
    }
  }

  /// 切换「显示时间」：**先改本地、再落库**（与 [_savePref] 同一个顺序）。
  ///
  /// 本地那份是右上角那一小块文字立刻要用的，写库只决定下次进播放页还记不
  /// 记得。关掉时连 widget 都不创建，定时器自然也不跑。
  Future<void> _setShowClock(bool on) async {
    if (on == _showClock) return;
    setState(() => _showClock = on);
    try {
      await ref
          .read(settingsStoreProvider)
          .writeBool(SettingKeys.showClock, on);
    } catch (e) {
      diag.warn('播放', '显示时间设置没能存下来（本次播放已生效）：$e');
    }
  }

  /// 切换「音效」预设：**先应用、再落库**。
  ///
  /// 顺序是有意的：应用是用户按下菜单那一刻要听到的结果，落库是「下次还记得」。
  /// 反过来先等一次数据库写，用户会觉得点了没反应。
  ///
  /// 落库**写两处**，它们语义不同：
  ///   - 全局设置 = 「这台设备怎么接音箱」，其它片子跟着用；
  ///   - 这条偏好 = 「这部片上的覆盖」，下次播它时优先。
  ///
  /// 只写全局的话，「这部片要直通、别的片立体声」就做不到；只写偏好则会让
  /// 用户在设置页看到的音效永远停在旧值。
  Future<void> _setAudioEffect(AudioEffectPreset preset) async {
    await _controller.setAudioEffect(preset);
    await _savePref((p) => p.withAudioEffect(preset.value));
    try {
      await ref
          .read(settingsStoreProvider)
          .write(SettingKeys.playerAudioEffect, preset.value);
    } catch (e) {
      diag.warn('音效', '音效设置没能存下来（本次播放已生效）：$e');
    }
  }

  /// 换清晰度：切档 + 记住。
  ///
  /// ⚠️ **失败时不记**：`switchQuality` 在「这一档服务端没给地址」时只设一条
  /// `_notice` 就返回，`activeQualityId` 不会变。记下来的话，下次打开会去选
  /// 一个取不到地址的档位 —— 表现是「一进播放页就报错」，而用户上次只是
  /// 随手点了一下。
  Future<void> _changeQuality(String id) async {
    // ⚠️ 切换画质时**不关 OSD**：用户需要看到切换结果（成功 / 失败提示）。
    // 原来不加处理的话，`switchQuality` 异步期间 `isLoading=true` 触发 rebuild，
    // 但 OSD 本身不会被关掉 —— 除非用户在切换过程中按了返回/菜单键。
    await _controller.switchQuality(id);
    if (_controller.activeQualityId != id) return;
    await _savePref((p) => p.withQuality(id));
  }

  /// 换字幕（`null` = 关闭字幕）：加载 + 记住。
  ///
  /// ⚠️ 同样**只在真的挂上了之后才记**。`selectSubtitle` 失败时（网盘字幕
  /// 取不下来、内嵌轨没有轨道号）只设 `_notice`，`activeSubtitleId` 不变 ——
  /// 那时若已经写成「选中这一条」，下次打开会**再失败一次**，而用户完全
  /// 不知道为什么这部片的字幕总是加载不上。
  Future<void> _changeSubtitle(SubtitleTrack? track) async {
    await _controller.selectSubtitle(track);
    if (track != null && _controller.activeSubtitleId != track.id) return;

    // ⛔ 本地字幕**不记**：它的 id 是 `local#<微秒时间戳>`（见
    // `PlaybackController.addLocalSubtitle`），每挑一次文件都会变，记下来
    // 永远匹配不回去；而只剩「序号兜底」那一级时，它会把偏好记成**另一条
    // 完全不相干的轨**。何况本地字幕本来就是「只对本次播放有效」的临时选择
    // （见那个方法的文档），记进库等于偷偷改变了它的语义。
    //
    // 不记的代价是「下次打开回到上一条记住的字幕」，这是刻意接受的取舍 ——
    // 与独立播放窗口那边同一条规则。
    if (track != null && track.origin == SubtitleOrigin.localFile) return;

    // 序号取「在**当前字幕列表**里的位置」—— 与 `_autoLoadSubtitle` 的匹配
    // 口径一致（那边也是按 `allSubtitles` 的下标比的）。
    var index = 0;
    if (track != null) {
      final all = _controller.allSubtitles;
      for (var i = 0; i < all.length; i++) {
        if (all[i].id == track.id) {
          index = i;
          break;
        }
      }
    }
    await _savePref(
      (p) => p.withSubtitle(
        track == null ? null : TrackPreference.ofSubtitle(track, index: index),
      ),
    );
  }

  /// 记住用户选的音轨。**切轨本身由菜单自己做**（它手里就有 `AudioTrack`）。
  ///
  /// [index] 是这条轨在**真实音轨列表**里的位置，由菜单一并给出 —— 在
  /// 「语言标记一个都没写」的片源里，它是唯一可用的匹配依据
  /// （见 `TrackPreference`）。
  Future<void> _rememberAudio(mk.AudioTrack track, int index) => _savePref(
        (p) => p.withAudio(
          TrackPreference(
            trackId: track.id,
            language: track.language,
            title: track.title,
            index: index,
          ),
        ),
      );

  /// 当前这一条**在网盘上已经没了** → 问用户要不要把它的索引删掉。
  ///
  /// 删掉之后顺手退出播放页：留在一个「索引已经不存在」的页面上没有
  /// 任何可做的事（重试必然再失败一次），而返回之后他能立刻看到已经
  /// 更新过的媒体库 —— 那正是他刚做的那件事的结果。
  Future<void> _removeCurrent() async {
    final item = _item;
    if (item == null) return;
    final removed = await removeMissingMedia(context, ref, item);
    if (!mounted || !removed) return;
    context.pop();
  }

  /// 播放状态一变就重算收起倒计时：开始播 → 挂上；暂停 / 停止 → 撤掉
  /// （暂停时用户多半在读数 / 调设置，藏控制栏会把正看的东西盖掉）。
  ///
  /// 顺带同步一次报错浮层的焦点（见 [_syncErrorFocus]）：`_error` 的每一次
  /// 变化后面都跟着 `notifyListeners()`（见 `PlaybackController`），
  /// 所以「播放失败 / 重试成功」这两件事都会走到这里。
  void _onPlayStateChanged() {
    if (_controller.isPlaying) {
      _scheduleControlsHide();
    } else {
      _cancelIdleHide();
    }
    _syncErrorFocus();
  }

  /// 报错浮层是不是正占着屏幕。两种都算：**取链失败**（`controller.error`，
  /// 铺满画面的那一层）与**这一条根本不在库里**（`_loadError`，空态）。
  bool get _errorShowing => _loadError != null || _controller.error != null;

  /// 把焦点在「画面」与「报错浮层的第一个按钮」之间搬一次。
  ///
  /// 只在**状态真的翻转**时动，所以可以随便调 —— 不会每帧抢一次焦点。
  /// 两头的理由：
  ///   * 出现 → 交给浮层：不然方向键走不进去（理由见 [_errorActionNode]）；
  ///   * 消失（重试成功 / 用户返回后又回来）→ 交回画面：不还回去的话，
  ///     `stageFocused` 一直是 false，OK 不再是播放/暂停、←/→ 也不再快退 ——
  ///     而画面上没有任何东西提示「焦点在别处」，用户只会以为播放器卡了。
  void _syncErrorFocus() {
    final showing = _errorShowing;
    if (showing == _errorFocusGiven) return;
    _errorFocusGiven = showing;

    // 下一帧再要焦点：错误状态是在这一帧的 `build` 之前设的，浮层里的按钮
    // 还没建出来，`requestFocus` 会落到一个还没有 `context` 的节点上。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (showing) {
        _errorActionNode.requestFocus();
      } else if (!_tvPanelOpen) {
        _stageNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    // 原生菜单是挂在 Activity 上的**独立图层**，页面走了它不会自己消失 ——
    // 不显式收掉的话，退回媒体库之后菜单还浮在那儿。
    unawaited(TvOsdChannel.hide());
    TvOsdChannel.detach();
    _controller.removeListener(_onPlayStateChanged);

    // 「退出播放器」= 进度同步的一个时机（见 [_progressSync] 的文档）。
    // ⛔ 放在这里而不是「返回按钮」上，理由与下面那段 `stopAndRelease`
    //    一样：返回按钮、系统返回键、手势返回、跳别的路由全都经过 `dispose`。
    //    ⛔ 用**同步**的 `request()`（只自增一个计数器），不能在这里
    //    `await` 任何东西 —— `dispose` 里挂起的异步会让 State 多活一会儿。
    _progressSync.request();
    // 摘掉自动连播回调：它是**全局唯一**的那个（控制器是单例），
    // 留着会让下一次播完打到这个已经销毁的 State 上。
    if (_controller.onCompleted == _onCompleted) {
      _controller.onCompleted = null;
    }
    // ⚠️ 「退出播放」也要先当成一次**片尾信号**发出去，而且必须在**摘回调
    //    之前** —— 看到最后一集看完按返回，与看到最后切下一集，是同一件事。
    //    顺序反了的话这个信号会打到空处（回调已经摘了），而它是片尾唯一的
    //    信号来源，丢了就等于片尾永远学不出来。
    //
    //    采集器自己会把「没看到片尾就退出」滤掉（落点距末尾太远 ⇒
    //    `SkipLearning.classify` 返回 `null`），所以这里可以无条件调。
    _controller.noteEpisodeSwitch();
    // 摘掉学习回调。与 `onCompleted` 同一条理由：控制器是单例，留着它会在
    // 页面销毁之后继续持有这个 State 的闭包，而 `_onSkipAnchor` 要读 `_item`
    // / `_work` / `ref`。
    if (_controller.onSkipAnchor == _onSkipAnchor) {
      _controller.onSkipAnchor = null;
    }
    if (_controller.onOutroReached == _onOutroReached) {
      _controller.onOutroReached = null;
    }
    //   - 桌面：保留播放（可以一边浏览一边听）；
    //   - Android / Android TV：停止并释放解码器 —— 页面都走了，不该还占着
    //     4K 解码器与网络连接，而那边也没有通知栏控件能停它。
    //
    // 挂在 `dispose` 而不是「返回按钮」上：返回按钮、系统返回键、手势返回、
    // 以及从播放页跳到别的路由，全都经过这里 —— 只有一个入口，
    // 不会漏掉某条退出路径。
    if (PlaybackExitBehavior.forPlatform(defaultTargetPlatform) ==
        PlaybackExitBehavior.stopAndRelease) {
      unawaited(_controller.stop());
    }
    _cancelIdleHide();
    // 还原系统 UI。不回退的话，退回媒体库之后状态栏 / 导航栏仍然是藏着的 ——
    // 而那里要靠返回键与底部导航，藏着的表现是「按钮不见了」。
    if (_tvFullscreen) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    _stageNode.dispose();
    _tvPanelNode.dispose();
    _errorActionNode.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    final repo = ref.read(mediaRepositoryProvider);

    final item = await resolvePlayItem(
      itemId: widget.itemId,
      item: widget.item,
      lookup: repo.itemById,
    );
    if (!mounted) return;
    if (item == null) {
      setState(() => _loadError = '找不到这个媒体项。可能它已被重新扫描移除，'
          '或链接是从旧版本的应用里带过来的。');
      // 空态那个「返回」按钮同样够不着（理由见 [_errorActionNode]）。
      _syncErrorFocus();
      return;
    }

    // 设置一次性读齐：清晰度 / 字幕 / 音量 / 倍速 / **连播 / 跳片头 / 显示时间**。
    // 这几项在切集时不会重读 —— 它们描述的是「这一轮观看」的偏好，中途去
    // 设置页改的极端情况不值得为它每次切集多打一次库。
    final settings = ref.read(settingsStoreProvider);
    final values = await settings.readAll(const [
      SettingKeys.playerVolume,
      SettingKeys.playerRate,
      SettingKeys.autoPlayNext,
      SettingKeys.skipIntro,
      SettingKeys.showClock,
    ]);
    if (!mounted) return;

    final volume = double.tryParse(values[SettingKeys.playerVolume] ?? '') ?? 100;
    final rate = double.tryParse(values[SettingKeys.playerRate] ?? '') ?? 1.0;

    setState(() {
      _autoPlayNext = values[SettingKeys.autoPlayNext] != 'false';
      _skipIntro = values[SettingKeys.skipIntro] != 'false';
      // 缺失即开：与上面两项同族，判据必须也是 `!= 'false'`。
      _showClock = values[SettingKeys.showClock] != 'false';
    });

    final controller = _controller;
    // 音量与倍速是**全局**的（不按片记）：它们描述的是这台设备 / 这个人的
    // 观看习惯，与播哪一部片无关 —— 半夜把音量调小，不该只对一部片生效。
    await controller.setVolume(volume);
    await controller.setRate(rate);
    // 音效**不在这里**应用：它现在也按片记（见 `PlaybackPreference`），而
    // 偏好是 `_openItem` 里读的。挪过去统一处理，省得同一个值读两遍、
    // 也省得「先按全局设一次、再按偏好设一次」白跑一次音频输出重配。
    await _openItem(item);
  }

  /// 打开一集（首次进入与自动连播走的是**同一条路**）。
  ///
  /// 抽出来而不是让自动连播另写一份：两份必然会漂移，而漂移的表现是
  /// 「自动切过去的那一集字幕没加载 / 清晰度不对 / 不跳片头」——
  /// 用户完全不会想到这与「第一集」走的是不同代码。
  Future<void> _openItem(MediaItem item) async {
    final repo = ref.read(mediaRepositoryProvider);

    // 字幕引用（扫描期建的，不含正文）、作品级数据、这一条的播放偏好
    // 一起读 —— 三样合起来才是「打开这一集需要的全部前置条件」。
    final subtitles = await repo.subtitlesForItem(item.id);
    final work = await repo.workByKey(item.groupKey);
    // 兄弟集（TV 面板的「选集」用）。与自动连播取的是**同一份**并集，
    // 口径必须一致 —— 否则跨目录归一的剧集会出现「面板里 24 集、播完第 3
    // 集就断」，而两处都看不出错。
    final siblings = await repo.itemsForWork(item.groupKey);
    final pref = await repo.playbackPreferenceFor(
      item.id,
      groupKey: item.groupKey,
    );
    final settings = ref.read(settingsStoreProvider);
    final values = await settings.readAll(const [
      SettingKeys.defaultQuality,
      SettingKeys.autoLoadSubtitles,
      SettingKeys.playerAudioEffect,
    ]);
    if (!mounted) return;

    // 选档优先级：**进页面时指定的那一档 > 这部片上次选的 > 全局默认**。
    // 第一项是「从详情页点了某一档进来」，那是比偏好更明确的意图。
    final preferred = widget.qualityId ??
        _nonEmpty(pref?.qualityId) ??
        _nonEmpty(values[SettingKeys.defaultQuality]);
    // 字幕开关：偏好优先（用户上次在这部片上开着 / 关着），没记过才用全局
    // 设置。默认 **true**：绝大多数片子都有中文字幕，默认加载省一次点击；
    // 没有字幕时 `_autoLoadSubtitle` 会安静地什么都不做。
    final autoSub = pref?.subtitlesEnabled ??
        (values[SettingKeys.autoLoadSubtitles] != 'false');

    setState(() {
      _item = item;
      _work = work;
      // ⚠️ 偏好**必须跟着这一集换掉**：留着上一集的，用户在新一集上改任何
      // 一项，写回去的都是上一集的值（见 [_pref] 的文档）。
      _pref = pref ?? const PlaybackPreference();
      _ready = true;
      // 音轨选中态是**逐文件**的：上一集的音轨号在新文件里可能根本不存在，
      // 留着会让音轨菜单高亮一个不存在的轨。
      _audioId = null;
      // 兄弟集跟着这一部走。不清的话，切到下一集后面板里列的还是上一部
      // 的集数，而「选集」那一格看起来完全正常。
      _siblings = siblings;
      // 拖拽预览值同理：它属于上一集的进度条。
      _dragFraction = null;
    });

    // 音效只应用**一次**（进播放页时），切集不重来：它描述的是这台设备怎么
    // 接音箱，重下发会让 mpv 重配音频输出（听感上是一次极短的断音），
    // 而用户什么都没改。
    //
    // 这一项也按片记（用户可能给某部片单独选了直通），所以取值优先级是
    // 「这条偏好 > 全局默认」。
    if (!_audioEffectApplied) {
      _audioEffectApplied = true;
      await _controller.setAudioEffect(
        PlayerAudioEffect.parse(
          _pref.audioEffect ?? values[SettingKeys.playerAudioEffect],
        ),
      );
    }

    await _controller.open(
      item,
      subtitles: subtitles,
      preferredQualityId: preferred,
      autoLoadSubtitles: autoSub,
      // 手标区间（兜底）。文件章节那份由控制器自己探测，且优先级更高。
      introMarker: work?.introRange,
      // 自动学习出来的区间 / 片尾偏移。⛔ 与手标**分开传**：控制器里的取值
      // 链是 章节 > 手标 > 学习（见 `IntroSession.marker`），合成一个参数
      // 就没了优先级 —— 而「你亲手标的被机器学出来的盖掉」是最不能忍的
      // 一种回归。片尾同理：手标 > 学习。
      learnedIntroMarker: work?.learnedIntroRange,
      manualOutroOffset: _manualOutroOffsetOf(work),
      learnedOutroOffset: _outroOffsetOf(work),
      skipIntro: _skipIntro,
      // 音轨 / 字幕的还原。控制器按**特征**匹配（内嵌轨号逐文件不同），
      // 匹配不上就退回默认 —— 见 `TrackPreference`。
      preference: _pref,
    );
  }

  // -------------------------------------------------------------------
  // 片头标记（手标那一半）
  // -------------------------------------------------------------------

  /// 给进度条加一层**右键菜单**：在进度条任意位置右键，直接在该位置标
  /// 片头起点 / 终点。
  ///
  /// TV 上没有右键，直接返回原组件 —— 那边继续走 OSD 里的「片头」入口。
  Widget _buildSeekBarSurface({
    required Duration total,
    required Widget child,
  }) {
    if (_isTv) return child;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onSecondaryTapDown: total <= Duration.zero
              ? null
              : (details) {
                  const pad = 12.0;
                  final usable = (width - pad * 2).clamp(1.0, double.infinity);
                  final fraction =
                      ((details.localPosition.dx - pad) / usable)
                          .clamp(0.0, 1.0);
                  final at = Duration(
                    milliseconds: (fraction * total.inMilliseconds).round(),
                  );
                  unawaited(
                    _showSeekBarIntroMenu(details.globalPosition, at),
                  );
                },
          child: child,
        );
      },
    );
  }

  /// 进度条右键菜单：把点击处的时间标成片头起点 / 终点。
  ///
  /// 复用 [_markIntro] 的落库路径 —— 只是把「当前位置」换成「点中的位置」。
  Future<void> _showSeekBarIntroMenu(Offset global, Duration at) async {
    final work = _work;
    if (work == null) return;

    final navigator = Navigator.of(context);
    final anchor = Rect.fromCenter(center: global, width: 1, height: 1);
    final marker = _controller.introMarker;
    final atLabel = _fmtClock(at);

    final picked = await showAnchoredMenu<_IntroAction>(
      navigator: navigator,
      anchor: anchor,
      builder: (context) => AnchoredMenuPanel(
        title: '片头标记',
        maxWidth: 280,
        children: [
          _MenuTile(
            child: _MenuRow(
              label: '当前片头',
              detail: marker == null
                  ? '还没有（用下面两项标一次）'
                  : '${_fmtClock(marker.start)} → ${_fmtClock(marker.end)}',
              dim: marker == null,
            ),
          ),
          _MenuTile(
            onTap: () => Navigator.of(context).pop(_IntroAction.setStart),
            child: _MenuRow(
              label: '把这里设为片头起点',
              detail: '$atLabel · 对整部作品生效',
            ),
          ),
          _MenuTile(
            onTap: () => Navigator.of(context).pop(_IntroAction.setEnd),
            child: _MenuRow(
              label: '把这里设为片头终点',
              detail: '$atLabel · 对整部作品生效',
            ),
          ),
          if (marker != null)
            _MenuTile(
              onTap: () => Navigator.of(context).pop(_IntroAction.jump),
              child: _MenuRow(
                label: '跳到片头',
                detail: '回到 ${_fmtClock(marker.start)}',
              ),
            ),
          if (work.hasManualSkip)
            _MenuTile(
              onTap: () => Navigator.of(context).pop(_IntroAction.clear),
              child: const _MenuRow(
                label: '清除手动标记',
                detail: '自动学习的结果不动',
              ),
            ),
        ],
      ),
    );
    if (!mounted || picked == null) return;
    await _markIntro(picked, at: at);
  }

  /// 把「当前位置」记成片头起点 / 片头终点 / **片尾起点**，或清除整个标记。
  ///
  /// ## 为什么几个动作都写库、且写完**从库里重读**
  ///
  /// 仓储那几个方法是**分开的**（`setWorkIntroStart` / `setWorkIntroEnd` /
  /// `setWorkOutroOffset` / `clearWorkIntroRange`），而不是一个带可空参数的
  /// —— 因为 `copyWith` 的 `??` 把 `null` 当成「不改」，用一个方法表达不了
  /// 「清除」。
  ///
  /// 本地这份同样不能用 `copyWith` 造：`copyWith(introStartMs: null)` 清不掉
  /// 字段。重读一次既绕开了它，又保证界面显示的就是库里真正存着的东西 ——
  /// 代价是一次 `SELECT`，而标片头是极低频动作。
  ///
  /// ## ⛔ 片尾存的是**距末尾的偏移**
  ///
  /// 用户在第 1 集把播放头停在 41:30 说「这儿是片尾」，而第 1 集片长 43:00
  /// —— 落库的是 `90 秒`，不是 `41:30`。各集片长不同，绝对时间搬到第 2 集
  /// 就错位了。所以这里要**现算 `片长 - 当前位置`**，也就必须先知道片长。
  Future<void> _markIntro(_IntroAction action, {Duration? at}) async {
    final work = _work;
    if (work == null) return;

    // 「跳到片头」不写库，先单独处理掉。
    if (action == _IntroAction.jump) {
      final marker = _controller.introMarker;
      if (marker != null) await _controller.seek(marker.start);
      return;
    }

    final repo = ref.read(mediaRepositoryProvider);
    // [at] = 进度条右键点中的时间；普通菜单走当前播放头。
    final ms = (at ?? _controller.position).inMilliseconds;
    final String message;

    switch (action) {
      case _IntroAction.setStart:
        if (ms <= 0) {
          _toast('现在的位置是 0，先让画面播起来再标起点');
          return;
        }
        await repo.setWorkIntroStart(work.key, ms);
        message = '片头起点已记为 ${_fmt(Duration(milliseconds: ms))}';

      case _IntroAction.setEnd:
        if (ms <= 0) {
          _toast('现在的位置是 0，先让画面播起来再标终点');
          return;
        }
        await repo.setWorkIntroEnd(work.key, ms);
        message = '片头终点已记为 ${_fmt(Duration(milliseconds: ms))}';

      case _IntroAction.setOutro:
        // ⛔ 片长未知时**给提示、不记 0**：记 0 的后果是「这部作品从此不再
        //    提示片尾」（`outroStart` 会算成片长本身），而用户看到的是
        //    「标了但没反应」，且没有任何办法自己发现。
        final duration = _controller.duration;
        if (duration <= Duration.zero) {
          _toast('还不知道这一集有多长，等画面出片长之后再标片尾');
          return;
        }
        final offsetMs = duration.inMilliseconds - ms;
        if (offsetMs <= 0) {
          _toast('现在已经是最后一帧了，往前退一点再标片尾');
          return;
        }
        await repo.setWorkOutroOffset(work.key, offsetMs);
        message = '片尾起点已记为 ${_fmt(Duration(milliseconds: ms))}'
            '（距末尾 ${_fmt(Duration(milliseconds: offsetMs))}）';

      case _IntroAction.clear:
        await repo.clearWorkIntroRange(work.key);
        message = '已清除手动标记';

      case _IntroAction.jump:
        return; // 上面已经处理过。
    }

    final fresh = await repo.workByKey(work.key);
    if (!mounted) return;
    if (fresh != null) _applyWork(fresh);

    // 标完之后区间还不成立（只标了一半 / 起终点反了）必须**说一声**：
    // 否则用户看到的是「两个点都标了，可是还是不跳」。
    //
    // ⛔ 片尾不受这条影响 —— 它只有一个点，不存在「半条」。
    final incomplete = action != _IntroAction.clear &&
        action != _IntroAction.setOutro &&
        _controller.introMarker == null;
    _toast(
      incomplete
          ? '$message。片头要同时有起点和终点、且起点在终点之前，'
              '现在这样不会自动跳过'
          : message,
    );
  }

  void _applyWork(MediaWork work) {
    if (!mounted) return;
    setState(() => _work = work);
    _controller.applyManualIntro(work.introRange);
    // 学习结论与手标**分开同步**：控制器里它们是两条独立的来源，
    // 合成一条会让「手标优先」这条规则在控制器里失效。
    _controller.applyLearnedIntro(work.learnedIntroRange);
    _controller.applyManualOutro(_manualOutroOffsetOf(work));
    _controller.applyLearnedOutro(_outroOffsetOf(work));
  }

  /// 作品行里**手标**的「片尾距末尾偏移」→ `Duration`（没标过时为 `null`）。
  ///
  /// ⛔ 非正数当没标（与 `OutroSkip`、`PlayRequest.fromJson` 同一口径）：
  ///    偏移 0 意味着「片尾从片长那一刻才开始」，也就是没有片尾。
  static Duration? _manualOutroOffsetOf(MediaWork? work) {
    final ms = work?.outroOffsetMs;
    if (ms == null || ms <= 0) return null;
    return Duration(milliseconds: ms);
  }

  /// 作品行里的「片尾距末尾偏移」→ `Duration`（没学过时为 `null`）。
  static Duration? _outroOffsetOf(MediaWork? work) {
    final ms = work?.learnedOutroOffsetMs;
    if (ms == null || ms <= 0) return null;
    return Duration(milliseconds: ms);
  }

  // -------------------------------------------------------------------
  // 片头 / 片尾的自动学习（采集侧）
  // -------------------------------------------------------------------

  /// 采集到一个**有效落点**：先记样本，再把这部作品的样本整体重聚合一次。
  ///
  /// ## 为什么每次都**重聚合全部样本**
  ///
  /// 判据是中位数 + MAD（见 `SkipLearning`）—— 加一条样本既可能让原本
  /// 不够的样本数跨过门槛，也可能让**已有结论失效**（散布被撑爆）。
  /// 增量公式算不出这两件事，而样本是「每集最多两条」的极小数据量，
  /// 全量重算的代价可以忽略。
  ///
  /// ## ⛔ 为什么全程 `try/catch`
  ///
  /// 这个回调可能从 `dispose()` 里发出来（「看完按返回」也是片尾信号）。
  /// 那时页面已经在下线，任何异常都会变成一条**无人接管的异步错误** ——
  /// 表现是「退出播放页时闪一下红屏」。而学习是纯粹的锦上添花，
  /// 绝不值得把播放页拖下水。
  Future<void> _onSkipAnchor(SkipAnchor anchor) async {
    try {
      final item = _item;
      final work = _work;
      if (item == null || work == null) return;

      final kind = SkipLearning.classify(anchor);
      if (kind == null) {
        // 最常见的一条：用户拖到正片中间看剧情。不是错误，不打 warn。
        diag.info('学习', '落点不在片头 / 片尾窗口内，丢弃：$anchor');
        return;
      }

      final repo = ref.read(mediaRepositoryProvider);
      final now = DateTime.now();
      await repo.addSkipSample(
        SkipSample(
          id: SkipSample.idFor(itemId: item.id, kind: kind, at: now),
          itemId: item.id,
          workKey: work.key,
          kind: kind,
          anchor: anchor.anchor,
          from: anchor.from,
          duration: anchor.duration,
          // 设备只用于排查，不参与聚合（见 `SkipSample.device`）。
          device: Platform.localHostname,
          createdAt: now,
        ),
      );

      // 详情页那行「自动识别中 · 片头 1/3」也要跟着长。
      ref.invalidate(skipProgressProvider(work.key));

      final samples = await repo.skipSamplesForWork(work.key);
      final outcome = SkipLearning.learn(samples);
      if (outcome.isEmpty) {
        // ⛔ 以前这里只打一条日志就 return，用户那边是「看了一集又一集，
        //    什么都没发生」。现在把进度摊开：还差几集、为什么没学出来、
        //    以及（样本不足但落点集中时）一次可确认的提前生效机会。
        final progress = SkipLearning.progress(samples);
        diag.info(
          '学习',
          '${work.key}：样本 ${samples.length} 条，还没学出可用结论'
          '（${kind.label}）→ $progress',
        );
        _offerSkipSuggestion(work, kind, progress);
        return;
      }

      // ⛔ `saveLearnedSkip` 自己会挡住「空结论」，这里不必再判一次；
      //    但**必须**在写完之后重读 —— 它写的是「整体覆盖」，不是增量。
      await repo.saveLearnedSkip(work.key, outcome, now: now);
      diag.info('学习', '${work.key} → $outcome');

      final fresh = await repo.workByKey(work.key);
      if (!mounted || fresh == null) return;
      // ⛔ 期间用户可能已经切到下一集了（`noteEpisodeSwitch` 是**先**发信号、
      //    `_openItem` 随后就把 `_work` 换掉，而这里中间隔着两次库往返）。
      //    晚到的结论打到新一集上，表现是「刚切过去画面自己跳一下」。
      if (_work?.key != work.key) return;
      _applyWork(fresh);
    } catch (e) {
      diag.warn('学习', '落点处理失败（不影响播放）：$e');
    }
  }

  /// 样本还没攒够时的**进度提示 + 一次提前生效的裁决机会**。
  ///
  /// ## 为什么不是「直接自动跳」
  ///
  /// `learn()` 要 3 条样本才敢下结论，那是为了挡住「用户拖一下」的多义性。
  /// 但片头有「起点 = 0」这个强锚，第 1 集用户**主动拖到片头后并稳定看了
  /// 15 秒**其实已经是很强的信号 —— 只是还不足以让机器替用户做决定。
  /// 所以这里把决定权交还给用户：把识别到的**具体时间点**摆出来，他点一下
  /// 才生效。这正是设计文档 §八「先提示，再自动」的 P1 阶段。
  ///
  /// ⚠️ 确认之前播放器什么都不会做 —— 误跳风险为零，仍守着「宁可不生效，
  ///    也不勉强生效」那条红线。确认后写的是已有的 `learned_*` 结论列
  ///    （不是新增生效路径），走的就是正常自动跳链路。
  void _offerSkipSuggestion(
    MediaWork work,
    SkipKind kind,
    SkipLearningProgress progress,
  ) {
    if (!mounted) return;
    final p = progress.of(kind);

    // 这一类已经有结论（手标或自动学习）时不再打扰：那条路本来就会跳，
    // 再问一次只会让人以为「刚才那次没保存上」。
    final hasConclusion = kind == SkipKind.intro
        ? WorkSkipFormat.introLine(work) != null
        : WorkSkipFormat.outroLine(work) != null;
    if (hasConclusion) return;

    final key = '${work.key}#${kind.name}';
    if (_skipSuggestionShown[key] == p.collected) return;
    _skipSuggestionShown[key] = p.collected;

    final sampled = '${kind.label} 已采样 ${p.collected}/${p.needed}';
    if (!p.hasSuggestion) {
      // 还在攒、但这批落点不可信：把**原因**讲清楚，而不是让它静默空转。
      _toast('片头 / 片尾自动识别中 · $sampled · ${p.status.label}');
      return;
    }

    // ⛔ 片头是**区间**（起点可以不是 0）：用户刚把 2:40 跳到 3:00，
    //    提示必须写 2:40–3:00，写成 0:00–3:00 会让他以为识别错了。
    final intro = p.introSuggestion;
    final where = kind == SkipKind.intro
        ? '片头 ${WorkSkipFormat.clock(intro?.start.inMilliseconds)}–'
            '${WorkSkipFormat.clock(intro?.end.inMilliseconds)}'
        : '片尾 距末尾 ${WorkSkipFormat.clock(p.suggestion?.inMilliseconds)}';
    final outcome = progress.outcomeFor(kind);
    final workKey = work.key;

    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text('已识别 $where（$sampled）· 以后自动跳过？'),
          duration: const Duration(seconds: 8),
          behavior: SnackBarBehavior.floating,
          action: SnackBarAction(
            label: '自动跳过',
            onPressed: () => _confirmSkipSuggestion(workKey, kind, outcome),
          ),
        ),
      );
  }

  /// 用户点了「自动跳过」：把这条低置信候选**固化成正式结论**。
  ///
  /// 写的是 `saveLearnedSkip`（双端都有的现成路径），不是新增生效链路，
  /// 也不碰手标列 —— 电视端没有手标入口，走手标会造成两端不一致。
  Future<void> _confirmSkipSuggestion(
    String workKey,
    SkipKind kind,
    SkipLearningOutcome outcome,
  ) async {
    try {
      final repo = ref.read(mediaRepositoryProvider);
      await repo.saveLearnedSkip(workKey, outcome, now: DateTime.now());
      diag.info('学习', '$workKey：用户确认低置信候选（${kind.label}）→ $outcome');
      if (!mounted) return;
      // 与 `_onSkipAnchor` 同一条竞态守卫：期间用户可能已经切到别的作品。
      if (_work?.key != workKey) return;
      final fresh = await repo.workByKey(workKey);
      if (!mounted || fresh == null) return;
      _applyWork(fresh);
      _toast('已开启自动跳过 · 可在「片头 / 片尾」里调整或清除');
    } catch (e) {
      diag.warn('学习', '确认低置信候选失败（不影响播放）：$e');
    }
  }

  /// 播放头进入了学习出的片尾区间。
  ///
  /// ## ⛔ 默认不自动跳
  ///
  /// 片尾的信号天生比片头弱：片头有「起点 = 0」这个强锚，片尾没有 ——
  /// 「跳过片尾」与「快进去看结局」在信号上长得一模一样。误跳的代价是
  /// 用户**直接丢掉结局**，不可逆。所以默认只提示（见设计文档 §八 / §十）。
  ///
  /// ## 但开着「自动连播」时例外
  ///
  /// 那说明用户已经明确要过「这一集看完就接下一集」——片尾只是把这件事
  /// 提前到他不想看的地方。所以这里跟着 `_autoPlayNext` 走：
  /// 开着就跳，关着就只提示。
  void _onOutroReached(Duration start) {
    if (!_autoPlayNext) {
      _toast('已到片尾');
      return;
    }
    _toast('已跳过片尾 · 播放下一集');
    // ⛔ `reportSwitch: false`：这次切集是**我们自己**跳的，记成样本会
    //    把学习结论越喂越靠前（见 `_openEpisode` 的文档）。
    unawaited(_playNextEpisode(reportSwitch: false));
  }

  /// 一条轻提示。用 SnackBar 而不是播放器里那个 `notice` 药丸：
  /// 药丸是「播放状态的一部分」（控制器持有、会自动消失），而这几句是
  /// 用户点按钮的**即时反馈**，生命周期属于这个页面。
  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(message),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  static String? _nonEmpty(String? v) =>
      (v == null || v.trim().isEmpty) ? null : v.trim();

  @override
  Widget build(BuildContext context) {
    final controller = ref.watch(playbackControllerProvider);

    return Scaffold(
      backgroundColor: AppTheme.cinema,
      // ⚠️ 用 `WillPopScope` 而不是 `PopScope`：Android TV 的系统返回键
      // 走的是 `onWillPop` 回调，`PopScope` 的 `onPopInvokedWithResult`
      // 在真机上不一定被调用（实测：按返回键后回调没有触发）。
      // `WillPopScope` 是旧 API 但行为更可预测。
      endDrawer: const SizedBox.shrink(),
      key: const Key('player-page'),
      // 刻意保留 `WillPopScope`（理由见上方注释），此处显式忽略弃用告警。
      // ignore: deprecated_member_use
      body: WillPopScope(
        onWillPop: () async {
          // 面板开着时，返回键**先关面板**，而不是退出播放。
          if (_tvPanelOpen) {
            _closeTvPanel();
            return false;
          }
          // 还没显示控制栏时：第一下把它叫出来，第二下再退。
          if (_immersive) {
            setState(() => _immersive = false);
            _scheduleControlsHide();
            return false;
          }
          // 进入确认退出：再按一次才真退。
          _backTapCount++;
          if (_backTapCount == 1) {
            setState(() => _backHint = '再按一次返回退出');
            _backTapTimer?.cancel();
            _backTapTimer = Timer(const Duration(seconds: 3), () {
              if (!mounted) return;
              _backTapCount = 0;
            });
            return false;
          }
          // 第二次 → 真正退出。
          _backTapCount = 0;
          _backHint = null;
          _backTapTimer?.cancel();
          _backTapTimer = null;
          return true;
        },
        child: ListenableBuilder(
          listenable: controller,
          builder: (context, _) => Focus(
            // 这一层**只为收按键**存在，自己不参与焦点遍历。
            // 放在最外层，是为了让焦点无论在画面还是在控制栏，按键都能冒泡到这里。
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _onRemoteKey,
            child: Stack(
              // ⛔ 必须 `expand`。`Stack` 默认给**非定位**子节点的是松约束，
              // 里面的 `Column` 会因为 `Expanded` 拿到无界高度而抛异常。
              fit: StackFit.expand,
              children: [
                // ⛔ 画面**永远**铺满整屏，与 OSD 是否显示无关。
                //
                // 旧写法把顶栏 / 控制栏当成 `Column` 的**兄弟节点**，于是 OSD 一
                // 出现，画面就被压矮 `48 + playerBarHeight` px —— 用户看到的就是
                // 「按一下遥控器就退出全屏了」。现在两者都是**浮在上面的覆盖层**，
                // 画面尺寸在整段播放里**恒定不变**。
                Focus(
                  focusNode: _stageNode,
                  autofocus: true,
                  // ⛔ RepaintBoundary：画面层独立成层。position 节流后 UI 层
                  // 仍会 rebuild（进度条等），画面像素不该跟着重绘 ——
                  // 隔离后 Mali GPU 只需合成，不用重画 4K 纹理。
                  child: RepaintBoundary(child: _buildStage(controller)),
                ),

                // 顶栏保持 `ExcludeFocus`：它那两个按钮遥控器都不需要 ——
                // 返回有遥控器自己的 BACK 键（由 Activity 处理，不走 Flutter 的按键通道），
                // 收起控制栏是桌面鼠标的用法，TV 上不该让焦点先停在这里。
                if (!_immersive)
                  Positioned(
                    top: 0,
                    left: 0,
                    right: 0,
                    child: ExcludeFocus(child: _buildTopBar(controller)),
                  ),

                // ⚠️ 菜单开着时**不画控制栏**：菜单是贴底的一整块（高
                // `kPlayerTvSheetHeight` + 过扫描带），控制栏的位置正好在它
                // 后面 —— 画了也只是被盖住，还会白占一次布局。
                // 夸克播放器也是这个分工：唤出菜单之后，进度条让位给菜单。
                if (!_immersive && !_tvPanelOpen)
                  Positioned(
                    bottom: 0,
                    left: 0,
                    right: 0,
                    child: _remoteReachable(_buildControlBar(controller)),
                  ),

                // TV 设置菜单。**挂在页面最外层**，不在画面那一块里 ——
                // 见下面那段「为什么不能放进 `_buildStage`」。
                // ⛔ 原生菜单（Android TV 的默认路径）**不在这里画** ——
                // 它是挂在 Activity 上的独立图层，两边都画会重叠。
                if (_tvPanelOpen && !_tvPanelIsNative)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: PlayerTvOverlay(
                      controller: controller,
                      focusNode: _tvPanelNode,
                      item: _item,
                      siblings: _siblings,
                      activeAudioId: _audioId,
                      onPickQuality: _changeQuality,
                      onPickSubtitle: _changeSubtitle,
                      onPickAudioTrack: _pickAudioTrack,
                      onPickAudioEffect: _setAudioEffect,
                      onPickRate: controller.setRate,
                      onPickEpisode: _openEpisode,
                      onJumpIntro: _jumpIntro,
                      onClose: _closeTvPanel,
                      onActivity: _scheduleControlsHide,
                    ),
                  ),

                  // 全屏右上角当前时间。**挂在最外层 Stack**、排在顶栏/控制栏
                  // 之后：画面那一层在 Stack 最底下，而顶栏是浮层 —— 把时钟塞进
                  // `_buildStage` 会被顶栏的渐变遮罩压暗，还会和「收起控制栏」
                  // 按钮抢同一块位置（那个按钮已向右让出 72px）。
                  // ⚠️ IgnorePointer：沉浸模式下有一层 `Positioned.fill` 的手势
                  //    层吃点击，时钟不能抢走「点画面退出沉浸」这一下。
                  if (_showClock)
                    Positioned(
                      top: 14 + AppTheme.safeAreaInsets(context).top,
                      right: 14 + AppTheme.safeAreaInsets(context).right,
                      child: const IgnorePointer(child: _ClockLabel()),
                    ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 控制栏在 TV 上必须能被遥控器走到；桌面上维持「纯鼠标控件」。
  ///
  /// 桌面端继续 `ExcludeFocus` 是有实测理由的，见 [_buildControlBar] 里
  /// 进度条滑块那处注释：焦点一旦落到滑块上，←/→ 就被滑块吃掉，
  /// 用户只要点过一次进度条就再也跳不了 10 秒。**只在 Android 上放开。**
  Widget _remoteReachable(Widget child) =>
      defaultTargetPlatform == TargetPlatform.android
          ? child
          : ExcludeFocus(child: child);

  /// 遥控器 / 键盘按键 → 播放动作。
  ///
  /// 路由判断本身在 [resolveRemoteKey]（纯函数，可单测），这里只负责执行。
  ///
  /// ## 为什么不用 `CallbackShortcuts`
  ///
  /// 它命中就一律报 `handled`。于是「焦点在控制栏里按 ←/→」会被它抢走，
  /// 焦点**永远**在按钮之间挪不动 —— 而 TV 上挪不动焦点就等于选不了字幕和清晰度。
  /// `Focus.onKeyEvent` 能返回 `ignored` 把按键交还给焦点系统，
  /// 这是「同一个键，在画面上是快退、在控制栏里是移动焦点」唯一能落地的写法。
  KeyEventResult _onRemoteKey(FocusNode node, KeyEvent event) {
    // 松手 = 这一串快退/快进结束，下一串重新从 10 秒起步。
    //
    // 这里能显式收到 key-up（`Focus.onKeyEvent` 的待遇），比独立播放窗口那边
    // 靠「间隔超时」判断开要准 —— 那边走 `CallbackShortcuts`，压根收不到 up。
    if (event is KeyUpEvent) {
      _seekRepeat.reset();
      return KeyEventResult.ignored;
    }

    // 长按要能连续快退/快进，所以 `KeyRepeatEvent` 也要处理。
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    // 「跟手」埋点：见 `player_diag.dart`。⛔ 必须放在**任何会改 UI 的调用之前**
    // —— 放到后面就把这一拍自己的工作也算进延迟里了，读数会随改动位置漂移。
    KeyFrameLatency.mark(event.logicalKey.debugName ?? '');

    // 任意一次按键都算「用户还在」—— 重置收起倒计时。放在路由判断之前，
    // 这样连「放行给焦点系统」的方向键（↑/↓）也会重置，而不是只有播放 /
    // 快退才重置（否则用户在控制栏里找按钮时，倒计时照样到点把控件藏掉）。
    _scheduleControlsHide();

    // TV：菜单键与「画面上按 ↑」唤出右侧设置面板（见 [_handleTvPanelKey]）。
    if (_isTv && _handleTvPanelKey(event.logicalKey)) {
      return KeyEventResult.handled;
    }

    final action = resolveRemoteKey(
      key: event.logicalKey,
      immersive: _immersive,
      stageFocused: _stageNode.hasPrimaryFocus,
    );

    switch (action) {
      case RemoteKeyAction.playPause:
        _seekRepeat.reset();
        _controller.playOrPause();
      case RemoteKeyAction.seekBack:
        // 步长由「这一串已经连了几下」决定：按一下 10 秒，长按住会涨到 5 分钟。
        _controller.seekRelative(-_seekRepeat.step(-1));
      case RemoteKeyAction.seekForward:
        _controller.seekRelative(_seekRepeat.step(1));
      case RemoteKeyAction.seekPercent:
        // 数字键是**一步到位**的跳转，与「连按累加」是两回事，别把两者混起来。
        _seekRepeat.reset();
        final fraction = seekFractionForKey(event.logicalKey);
        if (fraction != null) _controller.seekToFraction(fraction);
      case RemoteKeyAction.showControls:
        // 唤回控制栏：倒计时从头算，给用户足够时间看清再决定下一步。
        _seekRepeat.reset();
        setState(() => _immersive = false);
        _scheduleControlsHide();
      case RemoteKeyAction.pop:
        _seekRepeat.reset();
        context.pop();
      case RemoteKeyAction.ignored:
        // 走到这儿的是「放行给焦点系统」的键（↑/↓、焦点不在画面上时的 OK 与
        // ←→）。它们与快退/快进不是同一件事，所以把这一串断掉 ——
        // 否则「← ↓ ←」会被当成连按两下 ←。
        _seekRepeat.reset();
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// 看过 30 秒无操作就收起控制栏（进入沉浸）。
  ///
  /// 超时那一刻再判一次 [shouldAutoHideControls]：倒计时期间用户可能把焦点
  /// 挪进了控制栏按钮或字幕菜单，这时藏掉等于把控件从手底下抽走；
  /// 也可能按了暂停正读字幕 —— 两种都不该藏。
  void _scheduleControlsHide() {
    // 桌面 / 手机上「控制栏一直可见」是更让人安心的默认 —— 这条只服务于
    // TV 遥控器「静置即只剩画面」的约定，所以非 TV 一律不挂定时器。
    if (!AppTheme.isTvLayout(context)) return;

    _idleHideTimer?.cancel();
    _idleHideTimer = Timer(_controlsIdleTimeout, () {
      // 窗口可能已经在倒计时里关了。
      if (!mounted) return;
      if (shouldAutoHideControls(
        immersive: _immersive,
        playing: _controller.isPlaying,
        stageFocused: _stageNode.hasPrimaryFocus,
      )) {
        setState(() => _immersive = true);
      }
    });
  }

  void _cancelIdleHide() {
    _idleHideTimer?.cancel();
    _idleHideTimer = null;
  }

  // -------------------------------------------------------------------
  // TV 右侧设置面板
  // -------------------------------------------------------------------

  bool get _isTv => AppTheme.isTvLayout(context);

  /// 唤出 / 收起 TV 设置面板的键。**返回 true 表示这个键已被吃掉。**
  ///
  /// ⚠️ 面板**开着**且握着焦点时，菜单键由面板自己处理（它在焦点链更靠下的
  /// 位置，会先收到事件并报 `handled`）—— 那时 [resolveTvPanelKey] 的
  /// `close` 分支其实走不到。留着它是因为还有另一种情形：面板开着、焦点却被
  /// 挪到了控制栏上，这时菜单键会冒泡到这里，按下去应当是「收起面板」而不是
  /// 「再开一个」。
  ///
  /// 这不是巧合，正是我们想要的层级：越靠下的 UI 越先决定。
  bool _handleTvPanelKey(LogicalKeyboardKey key) {
    // 路由判断在 [resolveTvPanelKey]（纯函数，可单测），这里只负责执行 ——
    // 与 [_onRemoteKey] 对 [resolveRemoteKey] 的分工完全一致。
    switch (resolveTvPanelKey(
      key: key,
      panelOpen: _tvPanelOpen,
      stageFocused: _stageNode.hasPrimaryFocus,
    )) {
      case TvPanelKeyAction.none:
        return false;
      case TvPanelKeyAction.open:
        // ⛔ 报错时**不开面板**。画面已经取不到链了，画质 / 字幕 / 音轨没有
        // 一项改得动；而面板一开就会把焦点从报错浮层抢走 —— 用户手里明明
        // 有「重新取链」，却按不动了。菜单键在这里**放行**（返回 false），
        // 让事件继续冒泡，别把用户的按键吞掉。
        if (_errorShowing) return false;
        _openTvPanel();
      case TvPanelKeyAction.close:
        _closeTvPanel();
    }
    return true;
  }

  void _openTvPanel() {
    if (_tvPanelOpen) return;
    // Android TV 上优先用**原生菜单**：它是挂在 Activity 上的独立图层，
    // 按键与重绘不经过 Dart —— 中继再忙也跟手（见 `TvOsdChannel` 的文档）。
    if (_isTv && TvOsdChannel.supported) {
      unawaited(_openNativeTvPanel());
      return;
    }
    _openFlutterTvPanel();
  }

  /// 打开**原生**菜单。
  ///
  /// 行数据与 Flutter 版**同一份**（[buildPlayerTvRows]），所以两块菜单
  /// 不会出现「原生少一档、Flutter 多一档」这种没人能发现的偏差。
  Future<void> _openNativeTvPanel() async {
    final rows = buildPlayerTvRows(
      controller: _controller,
      siblings: _siblings,
      item: _item,
      activeAudioId: _audioId,
    );
    final ok = await TvOsdChannel.show(rows: rows);
    if (!mounted) return;
    if (!ok) {
      // 原生侧没接住（拿不到内容视图）。**必须**退回 Flutter 版 ——
      // 否则用户按了菜单键什么都看不到，只会以为遥控器坏了。
      _openFlutterTvPanel();
      return;
    }
    setState(() {
      _tvPanelOpen = true;
      _tvPanelIsNative = true;
      _immersive = false;
    });
    _scheduleControlsHide();
  }

  /// 打开 Flutter 版菜单（桌面端 / 原生侧不可用时的回退路径）。
  void _openFlutterTvPanel() {
    setState(() {
      _tvPanelOpen = true;
      _tvPanelIsNative = false;
      // 菜单显示时顶栏也要在：它是「我在看什么片子」的唯一说明。
      // 控制栏则相反 —— 它被菜单盖住，`build` 里会跳过它（见那段注释）。
      _immersive = false;
    });
    // ## ⛔ 焦点必须**显式**交给菜单，光靠菜单自己的 `autofocus` 是不够的
    //
    // `Focus(autofocus: true)` 只在「它所在的那个 scope 还没有焦点」时才生效。
    // 而这里画面节点 `_stageNode` 也是 `autofocus`、且**早就拿到了焦点** ——
    // 于是菜单那个 `autofocus` 是空操作，`Focus.onKeyEvent` 永远收不到按键。
    //
    // 症状正是用户报的那条：「菜单键能弹出 OSD，但上下键按不动、选不了菜单」。
    // ↑/↓ 冒泡到页面那一层，`stageFocused` 仍是 true（焦点压根没离开画面），
    // 于是 `resolveRemoteKey` 把方向键判成 `ignored` 交还给焦点遍历 ——
    // 而菜单是自绘的、里面**没有可遍历的焦点节点**，遍历也走不进去。
    // 结果是两条路都是死的，遥控器完全操作不了菜单。
    //
    // 下一帧再要焦点：这一帧菜单还没建出来，`requestFocus` 会落到一个
    // 还没有 `context` 的节点上。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_tvPanelOpen || _tvPanelIsNative) return;
      _tvPanelNode.requestFocus();
    });
    _scheduleControlsHide();
  }

  /// 关掉 TV 设置菜单，并**回到干净的画面**。
  ///
  /// ## 为什么关菜单要顺手进入沉浸
  ///
  /// 菜单原本有一行「全屏（收起控制栏）」，专门用来从设置界面回到只剩画面的
  /// 状态 —— 因为那时菜单一开就退出沉浸，不补一行的话只剩「等 30 秒自动
  /// 收起」和「按返回键退出播放」两条路。现在这一行删掉了：**关菜单 = 回到
  /// 干净画面**，功能没丢，少一行（`PlayerTvRow` 的文档里记着这件事）。
  ///
  /// 这也与「播放器恒全屏」那条需求同向：画面本来就一直铺满整屏，菜单只是
  /// 浮在上面的一层，关掉它就该什么都不剩。
  void _closeTvPanel({bool keepImmersive = false}) {
    if (!_tvPanelOpen) return;
    setState(() {
      _tvPanelOpen = false;
      _tvPanelIsNative = false;
      if (!keepImmersive) _immersive = true;
    });
    // 原生那块菜单是挂在 Activity 上的独立图层，Dart 侧「关了」它不会自己
    // 消失 —— 必须显式收。没显示时是空操作（原生侧先判 `visibility`），
    // 所以这里无条件调，不必再记一个「这块是不是原生的」标志。
    unawaited(TvOsdChannel.hide());
    // 焦点必须交回画面。菜单的 `Focus(autofocus: true)` 拿走焦点之后不主动
    // 还回去的话，↑ / ↓ 会继续被菜单吃掉、OK 也不再是播放/暂停 ——
    // 而画面上没有任何东西提示「焦点现在在别处」，用户只会以为播放器卡了。
    _stageNode.requestFocus();
    // ⚠️ 这里**不**再 `_scheduleControlsHide()`：已经沉浸了，倒计时只会在
    // 到点时再判一次 `shouldAutoHideControls`（沉浸 → 直接返回 false）。
    // 留着它只会让「用户按任意键唤回控制栏」那一刻多一次无意义的取消。
    _cancelIdleHide();
  }

  // -------------------------------------------------------------------
  // 原生 TV 菜单（Android TV 的默认路径）
  // -------------------------------------------------------------------

  /// 原生菜单上按了 OK。
  ///
  /// `row` 是**行下标**：行顺序就是 [PlayerTvRow] 的声明顺序
  /// （[buildPlayerTvRows] 按同一个顺序吐行，原生侧按下标回传），
  /// 所以这里用 `PlayerTvRow.values[row]` 还原。
  void _onTvOsdActivate(int row, int chip) {
    if (row < 0 || row >= PlayerTvRow.values.length) return;
    applyPlayerTvRowAction(
      row: PlayerTvRow.values[row],
      optionIndex: chip,
      siblings: _siblings,
      qualities: _controller.qualities,
      subtitles: _controller.allSubtitles,
      audioTracks: _controller.embeddedAudioTracks,
      target: _tvOsdActions(),
    );
  }

  /// 交给 TV 菜单的动作表。
  ///
  /// ⛔ 与 [PlayerTvOverlay] 那份**必须**是同一组方法：两块菜单共用
  /// [applyPlayerTvRowAction]，这里只是把回调指过去。指错一个（例如把
  /// 「音效」指到「音轨」）不会有任何报错，只会在真机上静默做错事。
  TvOsdActionTarget _tvOsdActions() => TvOsdActionTarget(
        onPickQuality: _changeQuality,
        onPickSubtitle: _changeSubtitle,
        onPickAudioTrack: _pickAudioTrack,
        onPickAudioEffect: _setAudioEffect,
        onPickRate: _controller.setRate,
        onPickEpisode: _openEpisode,
        onJumpIntro: _jumpIntro,
        onClose: _closeTvPanel,
      );

  /// 换音轨：先记下「现在选的是哪条」（控制器只给列表、不给选中项），
  /// 再切、再落库。
  void _pickAudioTrack(mk.AudioTrack track, int index) {
    setState(() => _audioId = track.id);
    unawaited(_controller.selectAudioTrack(track));
    unawaited(_rememberAudio(track, index));
  }

  /// 跳到片头起点。TV 上**只跳不标**（标记入口在桌面控制栏）。
  Future<void> _jumpIntro() async {
    final marker = _controller.introMarker;
    if (marker == null) return;
    await _controller.seek(marker.start);
  }

  // -------------------------------------------------------------------
  // 顶栏
  // -------------------------------------------------------------------

  Widget _buildTopBar(PlaybackController controller) {
    final item = _item;
    // 顶栏要避让过扫描带：那个返回键原本起于 x=8，而电视会把最左 48px 裁掉 ——
    // 整个按钮（8~46）都落在被切掉的那一圈里。
    // ⚠️ 高度跟着 `safe.top` 一起加，否则内容会被挤在一条更矮的条里。
    final safe = AppTheme.safeAreaInsets(context);
    return Container(
      height: 48 + safe.top,
      // 顶栏现在是**浮在画面上**的覆盖层，所以不能再用不透明的
      // `AppTheme.cinema` —— 那会变成一条生硬的色带，把画面切掉一块。
      // 改成从上往下渐隐的遮罩：压得住底下的画面，又不切断它。
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.black.withValues(alpha: 0.78),
            Colors.black.withValues(alpha: 0),
          ],
        ),
      ),
      padding: EdgeInsets.fromLTRB(8 + safe.left, safe.top, 8 + safe.right, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              IconButton(
                onPressed: () => context.pop(),
            iconSize: 18,
            tooltip: '返回',
            icon: const Icon(Icons.arrow_back_rounded, color: AppTheme.text),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  item?.displayTitle ?? '加载中…',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: AppTheme.text,
                  ),
                ),
                if (item != null)
                  Text(
                    item.technicalSummary,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 10.5, color: AppTheme.dim),
                  ),
              ],
            ),
          ),
          Padding(
            // 右上角让给时钟（那一小块 + 14px 右边距约 72px）。时钟关掉时
            // 不必留白，所以按 `_showClock` 条件化。
            padding: EdgeInsets.only(right: _showClock ? 72 : 0),
            child: IconButton(
              // ⚠️ 语义已经变了：播放器**任何时候都是全屏**（画面恒定铺满），
              // 这个键现在只是「把 OSD 收起来」。图标沿用全屏符号 ——
              // 用户认的就是它。
              onPressed: () => setState(() => _immersive = true),
              iconSize: 17,
              tooltip: '收起控制栏',
              icon: const Icon(Icons.fullscreen_rounded, color: AppTheme.muted),
            ),
          ),
        ],
      ),
        if (_backHint != null)
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Center(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                decoration: BoxDecoration(
                  color: AppTheme.accent.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: AppTheme.accent.withValues(alpha: 0.5),
                    width: 0.5,
                  ),
                ),
                child: Text(
                  _backHint!,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: AppTheme.accent,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------
  // 画面
  // -------------------------------------------------------------------

  /// 字幕距画面下缘留多少。
  ///
  /// ## 为什么菜单打开时要把它抬上去
  ///
  /// 默认 44 是「贴着画面下缘」的常规位置。而 TV 设置菜单是**贴底的一整块**
  /// （高 [kPlayerTvSheetHeight]），打开时正好压在字幕上 —— 于是用户换字幕
  /// 时看不到那一行字，而**那一行字是换字幕唯一的反馈**（有没有乱码、对不对
  /// 得上口型）。菜单里写着的「当前字幕」只是轨道名，不是效果。
  ///
  /// 所以菜单打开时把字幕抬到菜单顶边上方一点。夸克播放器是同一套做法：
  /// 它的字幕区固定在 y 215–315，菜单在它下面（实测 `uiautomator dump`）。
  ///
  /// ⚠️ 改 [kPlayerTvSheetHeight] 之后这里会跟着变 —— 这正是要的效果：
  /// 两个数一旦各写一份，菜单长高之后字幕就会被重新盖住，而**没有任何
  /// 报错**，只是「换字幕时看不到字幕」。
  double _subtitleBottomPadding() {
    if (!_tvPanelOpen) return 44;
    final safe = AppTheme.safeAreaInsets(context);
    // 菜单底边距屏幕下缘 safe.bottom，自身高 kPlayerTvSheetHeight，
    // 所以它的顶边在 `540 − safe.bottom − kPlayerTvSheetHeight`。
    // 字幕要落在顶边之上，再留 16 的呼吸。
    return kPlayerTvSheetHeight + safe.bottom + 16;
  }

  Widget _buildStage(PlaybackController controller) {
    final loadError = _loadError;
    if (loadError != null) {
      return EmptyState(
        icon: Icons.link_off_rounded,
        danger: true,
        title: '打不开这个视频',
        body: loadError,
        actionLabel: '返回',
        // 遥控器要够得着这个按钮，理由见 [_errorActionNode]。
        actionFocusNode: _errorActionNode,
        onAction: () => context.pop(),
      );
    }

    final error = controller.error;
    final notice = controller.notice;

    // 「同一部片换一档清晰度」——**用户自己刚点的操作**，不该只丢一个转圈让
    // 他猜是卡住了还是点了没反应。独立窗口那边有 `_switching`（半透明
    // 「正在切换…」），这里对齐它。判据与理由见 [shouldShowSwitchVeil]。
    final switching = shouldShowSwitchVeil(
      isLoading: controller.isLoading,
      duration: controller.duration,
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        if (_ready)
          // ⚠️ 用 `PlaybackSurface` 而不是 `Video`：出画面的组件要按**当前
          // 内核**挑（media_kit → `Video`，fvp → `VideoPlayer`），而内核可能
          // 随片源切换（杜比视界片走 fvp）。分派只有这一处，见那个组件的文档。
          PlaybackSurface(
            engine: controller.engine,
            // 自绘控制栏（见类文档）。
            controls: (_) => const SizedBox.shrink(),
            fill: AppTheme.cinema,
            subtitleViewConfiguration: SubtitleViewConfiguration(
              style: const TextStyle(
                fontSize: 30,
                height: 1.35,
                color: Colors.white,
                fontWeight: FontWeight.w500,
                backgroundColor: Color(0x99000000),
              ),
              padding: EdgeInsets.fromLTRB(24, 0, 24, _subtitleBottomPadding()),
            ),
          )
        else
          const Center(
            child: SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),

        // 换档 / 缓冲：半透明罩 + 文案 + 进度信息。**不盖掉上一帧**（用户视线
        // 里的位置一点没变）。与报错浮层互斥。
        // ⚠️ 缓冲时**也要显示控制栏**：不能让画面变黑 —— 用户需要知道「还在播、
        // 只是卡一下」。所以 buffering 时不隐藏控制栏（`_immersive` 不变）。
        if (switching && error == null)
          const _SwitchVeil()
        else if (controller.isBuffering && error == null)
          Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 26,
                  height: 26,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(height: 8),
                Text(
                  '缓冲中…',
                  style: const TextStyle(fontSize: 12, color: Colors.white70),
                ),
              ],
            ),
          ),

        // 沉浸模式下点画面任意处切回普通模式 —— 否则用户会「进去出不来」。
        //
        // ⛔ 它必须排在**报错浮层之前**（`Stack` 里越靠后越在上层）。
        // 原来它在最后，于是 `HitTestBehavior.opaque` 把整个画面区吃掉了：
        // 报错浮层上那三个按钮**用鼠标也点不动**，点了只会退出沉浸模式。
        // 真机上的表现就是「点不了」，而它看起来完全正常。
        if (_immersive)
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                setState(() => _immersive = false);
                _scheduleControlsHide();
              },
            ),
          ),

        if (error != null)
          _ErrorOverlay(
            message: error,
            focusNode: _errorActionNode,
            onRetry: controller.retry,
            onBack: () => context.pop(),
            // 只有「网盘上已经没有这个文件」才给这个出口。登录失效、断网、
            // 限流都是「这次没取到」—— 那些情况下文件还在，拿它们去问
            // 用户要不要删片是最糟的一类误报。
            onRemove: controller.isFileMissing ? _removeCurrent : null,
          ),

        // 非致命提示：**贴顶的小条，不盖画面**。
        // 「这条字幕没挂上」「这一档服务端没给地址」都不该让用户看不到视频。
        if (notice != null && error == null)
          Positioned(
            top: 14,
            left: 0,
            right: 0,
            child: Center(
              child: _NoticePill(
                message: notice,
                onDismiss: controller.clearNotice,
              ),
            ),
          ),

        // ⚠️ TV 设置菜单**不在这里** —— 它挂在 `build` 最外层那个 `Stack` 上。
        //
        // 理由有两条，都不是「省一层 Stack」：
        //   1. **高度**。菜单是贴底的一整块（`kPlayerTvSheetHeight`，聚焦版
        //      约 115；选集网格页更高、单独传 [kPlayerTvEpisodeGridHeight]），
        //      而画面这一块在旧结构里是 `Column` 的 `Expanded`，可用高会被
        //      顶栏与控制栏啃掉一截。挂到最外层它才能拿到整屏、直接贴底。
        //   2. **字幕要让位**。菜单压着画面下缘，字幕得抬到它上面去 ——
        //      而字幕的内边距是在本方法里给的（见 [_subtitleBottomPadding]）。
        //      菜单若也在这里，两层会互相算对方的尺寸。
        //
        // ⛔ 别把它挪回这里。
      ],
    );
  }

  // -------------------------------------------------------------------
  // 控制栏
  // -------------------------------------------------------------------

  /// 控制栏。
  ///
  /// ⚠️ **两条滑块必须 `ExcludeFocus`**，这不是装饰。滑块自带方向键处理 ——
  /// 实测（Flutter 3.29）把焦点给一个 `value: 0.5` 的滑块再按 →，
  /// 它的值会变成 `0.55`：方向键根本轮不到播放器。用户只要点过一次进度条，
  /// ← / → 就再也不是「跳 10 秒」了。
  ///
  /// 为什么不是**整条控制栏** `ExcludeFocus`（原来的写法）：那样遥控器就
  /// **够不到任何控件**，TV 上等于没有暂停、没有清晰度、没有字幕。
  /// 精确地把滑块摘出焦点链、按钮留给遥控器，两边才都满足。
  /// 关掉聚焦**不影响鼠标**：点击与拖拽走手势层，不经过焦点。
  Widget _buildControlBar(PlaybackController controller) {
    final duration = controller.duration;
    final position = controller.position;
    final fraction = _dragFraction ??
        (duration.inMilliseconds <= 0
            ? 0.0
            : (position.inMilliseconds / duration.inMilliseconds)
                .clamp(0.0, 1.0));

    // 片头区间在进度条上的位置（与独立窗口同一口径：看得见才谈得上判断
    // 「它学得准不准」）。时长未知时不给 —— 比例没有意义。
    final introMarker = controller.introMarker;
    final introStart = introMarker != null && duration.inMilliseconds > 0
        ? (introMarker.start.inMilliseconds / duration.inMilliseconds)
            .clamp(0.0, 1.0)
        : null;
    final introEnd = introMarker != null && duration.inMilliseconds > 0
        ? (introMarker.end.inMilliseconds / duration.inMilliseconds)
            .clamp(0.0, 1.0)
        : null;

    // ⛔ 控制栏贴着屏幕最下面，自身只有 6px 底内边距，而电视会把最下 27px
    // 裁掉 —— 那 6px 远不够，按钮那排的下半截会落进被切掉的一圈里
    // （TV 上图标放大到 34px，切掉一截很明显）。
    // ⚠️ 高度跟着 `safe.bottom` 一起加：只加内边距会把内容挤扁，反而更糟。
    //
    // ⚠️ 这一处与上面顶栏那处**是按几何推的，没有自动化用例**：播放页在
    // `flutter test` 里起不来（`PlaybackController` 的 `Player` 是字段初始化器，
    // 一构造就启 libmpv）。真机上请顺带看一眼控制栏有没有被切。
    final safe = AppTheme.safeAreaInsets(context);
    // TV 上控制栏高度：两行内容（进度条 + 按钮）+ 内边距必须装得下。
    // 用 `mainAxisSize: min` 让 Column 按需收缩，不再硬猜高度。
    // 不用固定 height：Fixed height 在不同内容组合下容易 overflow。
    return Container(
      // 与控制栏同理：覆盖层用自下而上渐隐的遮罩，而不是不透明底色。
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [
            Colors.black.withValues(alpha: 0.78),
            Colors.black.withValues(alpha: 0),
          ],
        ),
      ),
      padding: EdgeInsets.fromLTRB(
        12 + safe.left,
        0,
        12 + safe.right,
        _isTv ? 8 + safe.bottom : 6 + safe.bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Row(
            children: [
              Text(
                _fmt(position),
                style: AppTheme.mono.copyWith(color: AppTheme.muted),
              ),
              Expanded(
                child: ExcludeFocus(
                  child: _buildSeekBarSurface(
                    total: duration,
                    child: BufferedSlider(
                      value: fraction,
                      introStart: introStart,
                      introEnd: introEnd,
                      // 「已经缓存到这儿了」那一层。时长未知时是 null（不画）。
                      //
                      // ⚠️ 用的是**真实播放头**，不是 [_dragFraction]：拖拽只是预览，
                      // mpv 的缓存并不会跟着预览值走，按预览算会画出一段假的缓冲。
                      buffered: controller.bufferedFraction,
                      onChangeStart: (v) => setState(() => _dragFraction = v),
                      onChanged: (v) => setState(() => _dragFraction = v),
                      onChangeEnd: (v) {
                        setState(() => _dragFraction = null);
                        unawaited(controller.seekToFraction(v));
                      },
                    ),
                  ),
                ),
              ),
              Text(
                _fmt(duration),
                style: AppTheme.mono.copyWith(color: AppTheme.dim),
              ),
            ],
          ),
          Row(
            children: [
              IconButton(
                onPressed: controller.playOrPause,
                // TV 上放大：22px 的图标隔着三米连「是暂停还是播放」都看不出来。
                iconSize: _isTv ? 34 : 22,
                tooltip: controller.isPlaying ? '暂停（空格）' : '播放（空格）',
                icon: Icon(
                  controller.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                  color: AppTheme.text,
                ),
              ),
              IconButton(
                onPressed: () =>
                    controller.seekRelative(const Duration(seconds: -10)),
                iconSize: _isTv ? 26 : 17,
                tooltip: '后退 10 秒（←）',
                icon: const Icon(Icons.replay_10_rounded, color: AppTheme.muted),
              ),
              IconButton(
                onPressed: () =>
                    controller.seekRelative(const Duration(seconds: 10)),
                iconSize: _isTv ? 26 : 17,
                tooltip: '前进 10 秒（→）',
                icon: const Icon(
                  Icons.forward_10_rounded,
                  color: AppTheme.muted,
                ),
              ),
              SizedBox(width: _isTv ? 14 : 6),

              // 音量
              IconButton(
                onPressed: () => unawaited(
                  controller.setVolume(controller.volume > 0 ? 0 : 100),
                ),
                iconSize: _isTv ? 24 : 16,
                tooltip: controller.volume > 0 ? '静音' : '取消静音',
                icon: Icon(
                  controller.volume <= 0
                      ? Icons.volume_off_rounded
                      : Icons.volume_up_rounded,
                  color: AppTheme.muted,
                ),
              ),
              // 音量滑块同样 `ExcludeFocus`（理由见方法头）。
              //
              // TV 上**干脆不画**它：遥控器的音量键走 CEC 到电视 / 功放，
              // 应用内这个滑块在电视上是个无效控件；而它占着 84px，会把下面
              // 那个「设置」入口往右推得更远。
              if (!_isTv)
                SizedBox(
                  width: 84,
                  child: ExcludeFocus(
                    child: Slider(
                      value: controller.volume.clamp(0, 100),
                      max: 100,
                      onChanged: (v) => unawaited(controller.setVolume(v)),
                    ),
                  ),
                ),

              const Spacer(),

              // TV 上给一个**可以点**的「设置」入口。
              //
              // 菜单键不是每台遥控器都有 —— 大量电视盒子只有方向键 + OK +
              // 返回。而右侧面板是这个版本里调画质 / 字幕 / 音轨 / 音效的
              // **唯一**入口，没有可点的入口，那些功能在那些设备上等于不存在。
              if (_isTv) _TvSettingsButton(onTap: _openTvPanel),

              // TV 上**不渲染这几组菜单按钮**。
              //
              // 它们是为鼠标排的：六个按钮横在一条 64 高的栏里，点两下就到。
              // 遥控器没有指针，要够到最右边那个得先按 ↓ 进这一栏、再按 → 一路
              // 挪过去，中途还会停在静音键和音量滑块上 —— 换个字幕要按七八下。
              // 于是「全都看得见、但要花很久才够得到」，这是电视上最难受的一类
              // 交互。全部并进右侧面板（一个键唤出、↑↓ 选、←→ 改），桌面
              // 那套原样保留 —— 鼠标用户并没有这个问题。
              if (!_isTv) ...[
                _QualityMenu(
                  controller: controller,
                  onSelected: (id) => unawaited(_changeQuality(id)),
                ),
                _SubtitleMenu(
                  controller: controller,
                  onSelected: (t) => unawaited(_changeSubtitle(t)),
                ),
                _AudioMenu(
                  controller: controller,
                  activeId: _audioId,
                  onSelected: (id) => setState(() => _audioId = id),
                  // 切轨由菜单自己做（它手里就有 `AudioTrack`），页面只负责
                  // 把「用户选了哪条」记进偏好。
                  onTrackSelected: (t, i) => unawaited(_rememberAudio(t, i)),
                ),
                // 「音效」紧跟「音轨」——它们解决的是同一个听感问题的两半，
                // 但**不是同一件事**，见 `_AudioEffectMenu` 的类文档。
                _AudioEffectMenu(
                  controller: controller,
                  onSelected: (p) => unawaited(_setAudioEffect(p)),
                ),
                _RateMenu(controller: controller),
                // 片头标记入口。`_work` 为空（这一条没进过库）时不显示 ——
                // 标记要写到作品行上，没有那一行就无处可写。
                if (_work case final work?)
                  _IntroMenu(
                    controller: controller,
                    work: work,
                    onAction: (a) => unawaited(_markIntro(a)),
                  ),
                // 「显示时间」开关。放最后：它不随片源变化，不像画质 / 音轨
                // 那样要在切档时来回看，属于「设一次就忘掉」的那类偏好。
                _ClockMenu(
                  showClock: _showClock,
                  onToggle: (on) => unawaited(_setShowClock(on)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  /// `1:02:03` / `02:03`
  static String _fmt(Duration d) => _fmtClock(d);
}

/// TV 控制栏上的「设置」按钮 —— 打开右侧面板。
///
/// ## 为什么必须带文字
///
/// 纯图标按钮在电视上是个谜：没有 hover，用户按下去之前不可能知道会发生
/// 什么（项目里所有 tooltip 在 TV 上都等于不存在，理由见 `tv_affordance.dart`）。
/// 而这是**进入全部播放设置的唯一可点入口** —— 认不出来就等于没有。
///
/// ## 为什么写「设置」而不是「菜单」
///
/// 「菜单」在电视上容易和「系统菜单 / 遥控器菜单键」混起来。它打开的是画质 /
/// 字幕 / 音轨那一组，写「设置」更贴近它实际做的事。
class _TvSettingsButton extends StatelessWidget {
  const _TvSettingsButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: AppTheme.panel2,
      borderRadius: BorderRadius.circular(8),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          // 高度取 `tvActionHeight`（48）而不是由内边距撑出来：这个按钮是
          // **没有菜单键的遥控器上唯一一条进设置面板的路**，焦点框必须够大。
          // 按原来的 `vertical: 9` 撑出来只有 38 —— 隔三米按不中，而按不中的
          // 后果不是「少用一个功能」，是「选集 / 画质 / 字幕全都打不开」。
          child: SizedBox(
            height: AppTheme.tvActionHeight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.tune_rounded, size: 20, color: AppTheme.text),
                const SizedBox(width: 8),
                Text(
                  '设置',
                  style: const TextStyle(
                    fontSize: AppTheme.tvActionLabel,
                    fontWeight: FontWeight.w500,
                    color: AppTheme.text,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// `1:02:03` / `02:03`。
///
/// 提到顶层是因为**片头菜单也要用**（它是个独立的 `StatelessWidget`，
/// 够不到 `_PlayerPageState` 的静态方法）。留两份的话，进度条上写着
/// `1:30`、片头菜单里写着 `01:30`，同一段时间两个样子。
String _fmtClock(Duration d) {
  final h = d.inHours;
  final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
  final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
  return h > 0 ? '$h:$m:$s' : '$m:$s';
}

/// 片头菜单能触发的五个动作。
///
/// ⚠️ 名字叫「片头菜单」，但片尾也归它管 —— 两者是同一件事的两端（跳过开头 /
/// 跳过结尾），拆成两个控制栏按钮只会让本来就窄的控制栏更挤。
enum _IntroAction {
  /// 把当前位置记为片头起点。
  setStart,

  /// 把当前位置记为片头终点。
  setEnd,

  /// 把当前位置记为**片尾起点**（落库时换算成「距末尾的偏移」）。
  setOutro,

  /// 清掉手标的那一份（文件章节不受影响）。
  clear,

  /// 跳到片头起点。
  jump,
}

// ---------------------------------------------------------------------------
// 菜单
// ---------------------------------------------------------------------------

/// 打开一个「贴着 [buttonContext] 正上方划出」的菜单。
///
/// 摆位与动画都在 [showAnchoredMenu] 里；这里只负责「量按钮坐标 → 推浮层 →
/// 把选中的值交给 [onSelected]」这套重复了四遍（画质 / 字幕 / 音轨 / 倍速）的活。
///
/// 不用 `PopupMenuButton`：位置由它自己挑，而我们要的是**固定贴着按钮正上方**
/// 划出来 —— 跟独立窗口播放器（`player_window_app.dart`）一套观感。
Future<void> _openAnchoredMenu<T>({
  required BuildContext buttonContext,
  required String title,
  required List<Widget> Function(
    BuildContext context,
    void Function(T value) select,
  ) rows,
  required ValueChanged<T> onSelected,
  double maxWidth = 280,
}) async {
  if (!buttonContext.mounted) return;
  final navigator = Navigator.of(buttonContext, rootNavigator: true);
  final anchor = globalRectOf(buttonContext);
  if (anchor == null) return;

  final picked = await showAnchoredMenu<T>(
    navigator: navigator,
    anchor: anchor,
    builder: (context) => AnchoredMenuPanel(
      title: title,
      maxWidth: maxWidth,
      children: rows(context, (value) => Navigator.of(context).pop(value)),
    ),
  );
  if (picked == null) return;
  onSelected(picked);
}

class _QualityMenu extends StatelessWidget {
  const _QualityMenu({required this.controller, required this.onSelected});

  final PlaybackController controller;

  /// 选中某一档清晰度。**切档与「记进偏好」都由页面做**：只有切档真的
  /// 成功了才值得记（见 `_PlayerPageState._changeQuality`），菜单自己切完
  /// 就写库会记下一个其实没生效的档位。
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final qualities = controller.qualities;

    // 服务端没给转码梯度时不显示入口 —— 一个只有一项的下拉框
    // 只会让用户以为「清晰度切换坏了」。
    if (qualities.length <= 1) return const SizedBox.shrink();

    final active = controller.activeQualityId;

    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '清晰度',
        onTap: () => unawaited(_openAnchoredMenu<String>(
          buttonContext: buttonContext,
          title: '清晰度',
          onSelected: onSelected,
          rows: (context, select) => [
            for (final q in qualities)
              _MenuTile(
                onTap: q.isAvailable ? () => select(q.id) : null,
                child: _MenuRow(
                  label: q.label,
                  detail: q.displayDetail,
                  selected: q.id == active,
                  dim: !q.isAvailable,
                ),
              ),
          ],
        )),
        child: _BarButton(
          icon: Icons.high_quality_rounded,
          label: _activeLabel(qualities, active),
          active: true,
        ),
      ),
    );
  }

  static String _activeLabel(List<QualityOption> all, String? active) {
    for (final q in all) {
      if (q.id == active) return q.label;
    }
    return '清晰度';
  }
}

class _SubtitleMenu extends StatelessWidget {
  const _SubtitleMenu({required this.controller, required this.onSelected});

  final PlaybackController controller;

  /// 选中某条字幕；**传 `null` 表示关闭字幕**。加载与记账都交给页面
  /// （见 `_PlayerPageState._changeSubtitle`）—— 只有真挂上了才记，
  /// 否则会记下一条下次打开同样加载失败的轨。
  final ValueChanged<SubtitleTrack?> onSelected;

  static const String _offValue = '__off__';

  @override
  Widget build(BuildContext context) {
    final tracks = controller.allSubtitles;
    final active = controller.activeSubtitleId;

    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '字幕',
        onTap: () {
          // 菜单一打开就在后台预取**网盘字幕**正文：用户浏览菜单这几秒通常
          // 足够取完，等他真点下去就是瞬时挂上，而不是「点了没反应」。
          // 在线字幕不在预取范围（按次计费），理由见
          // `PlaybackController.prefetchCloudSubtitles`。
          controller.prefetchCloudSubtitles();
          unawaited(_openAnchoredMenu<String>(
            buttonContext: buttonContext,
            title: '字幕',
            onSelected: (value) {
              if (value == _offValue) {
                onSelected(null);
                return;
              }
              for (final t in tracks) {
                if (t.id == value) {
                  onSelected(t);
                  return;
                }
              }
            },
            rows: (context, select) => [
              _MenuTile(
                onTap: () => select(_offValue),
                child: const _MenuRow(label: '关闭字幕', detail: ''),
              ),
              if (tracks.isNotEmpty)
                const Divider(height: 1, thickness: 1, color: Colors.white12),
              for (final t in tracks)
                _MenuTile(
                  onTap: () => select(t.id),
                  child: _MenuRow(
                    label: t.displayLabel,
                    detail: _originLabel(t),
                    selected: t.id == active,
                  ),
                ),
            ],
          ));
        },
        child: _BarButton(
          icon: Icons.subtitles_rounded,
          label: active == null ? '字幕' : '字幕 · 开',
          active: active != null,
        ),
      ),
    );
  }

  static String _originLabel(SubtitleTrack t) => switch (t.origin) {
        SubtitleOrigin.cloudFile => '网盘字幕',
        SubtitleOrigin.embedded => '内嵌轨',
        SubtitleOrigin.localFile => '本地字幕',
      };
}

class _AudioMenu extends StatelessWidget {
  const _AudioMenu({
    required this.controller,
    required this.activeId,
    required this.onSelected,
    required this.onTrackSelected,
  });

  final PlaybackController controller;
  final String? activeId;
  final ValueChanged<String> onSelected;

  /// 用户切到了哪条音轨，**连同它在真实音轨列表里的下标**。
  ///
  /// 切轨由菜单自己完成（`AudioTrack` 就在它手里），页面只借这个回调
  /// **记账**（见 `_PlayerPageState._rememberAudio`）。
  final void Function(mk.AudioTrack track, int index) onTrackSelected;

  @override
  Widget build(BuildContext context) {
    final tracks = controller.embeddedAudioTracks;
    // 只有一条音轨时菜单没有意义。
    if (tracks.length <= 1) return const SizedBox.shrink();

    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '音轨',
        onTap: () => unawaited(_openAnchoredMenu<String>(
          buttonContext: buttonContext,
          title: '音轨',
          onSelected: (id) {
            for (var i = 0; i < tracks.length; i++) {
              if (tracks[i].id == id) {
                onSelected(id);
                unawaited(controller.selectAudioTrack(tracks[i]));
                // 下标与轨道一起给出：语言标记一个都没写的片源里，
                // 「第几条」是唯一能跨集对上号的依据。
                onTrackSelected(tracks[i], i);
                return;
              }
            }
          },
          rows: (context, select) => [
            for (var i = 0; i < tracks.length; i++)
              _MenuTile(
                onTap: () => select(tracks[i].id),
                child: _MenuRow(
                  // 文案走 TrackLabels，**不要在这里自己拼**：独立播放窗口
                  // 用的是同一份（`player_window_app.dart` 的 `audioTitle`），
                  // 各写一份的代价是「同一个语言标记在两边显示得不一样」，
                  // 而两个播放器不会同时出现在同一块屏上，没人会发现。
                  label: TrackLabels.audioTitle(tracks[i]),
                  detail: TrackLabels.audioDetail(tracks[i]),
                  selected: tracks[i].id == activeId,
                ),
              ),
          ],
        )),
        child: const _BarButton(icon: Icons.graphic_eq_rounded, label: '音轨'),
      ),
    );
  }
}

class _RateMenu extends StatelessWidget {
  const _RateMenu({required this.controller});

  final PlaybackController controller;

  // 与 TV 右侧面板**同一张表**（理由见 `kPlaybackRates` 的文档）：这里再写
  // 一份的话，「电视上能选 2.0x、桌面上只有 1.5x」这种偏差不会有人发现 ——
  // 没人会开着两个平台对着数档位。
  static const List<double> _rates = kPlaybackRates;

  @override
  Widget build(BuildContext context) {
    final rate = controller.rate;

    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '播放速度',
        onTap: () => unawaited(_openAnchoredMenu<double>(
          buttonContext: buttonContext,
          title: '播放速度',
          onSelected: (v) => unawaited(controller.setRate(v)),
          rows: (context, select) => [
            for (final r in _rates)
              _MenuTile(
                onTap: () => select(r),
                child: _MenuRow(
                  label: r == 1.0 ? '正常速度' : '${r}x',
                  detail: '',
                  selected: (r - rate).abs() < 0.001,
                ),
              ),
          ],
        )),
        child: _BarButton(
          icon: Icons.speed_rounded,
          label: rate == 1.0 ? '倍速' : '${rate}x',
          active: rate != 1.0,
        ),
      ),
    );
  }
}

/// 「音效」菜单 —— 输出的声道 / 直通模式。
///
/// ## ⛔ 与左边那个「音轨」菜单是两件完全不同的事
///
/// 两个入口在控制栏里挨着，名字也只差一个字，但它们的数据来源毫无关系：
///
///   - 「音轨」列的是**片源里封着的流**（`stream.tracks`）。一部 MKV 里有几条
///     完全由发布组决定，换一集就换一批，可能一条中文都没有。
///   - 「音效」是**播放端对输出的处理方式**，与片源封了什么无关 ——
///     同一部片子谁都能选立体声或直通。
///
/// 夸克播放器也是这么分的：帮助中心把「多语言音轨」写在**「语言」**入口下，
/// 「环绕音效」写在**「音效」**入口下，两者并列。所以**别把它们合并成一个菜单**
/// （合并后的第一个后果是：用户会以为「音效」里那一列就是能选的音轨，
/// 于是找不到粤语时来报「音轨丢了」）。
///
/// ## 为什么选项只有四个
///
/// 当前内置的 libmpv 里没有任何可用的音频 DSP 滤镜（EQ / 人声增强 /
/// 虚拟环绕都做不出来）。完整证据与「怎么才能解锁」写在
/// `core/utils/player_audio_effect.dart` 的类文档里 —— 加新预设之前先读它。
class _AudioEffectMenu extends StatelessWidget {
  const _AudioEffectMenu({required this.controller, required this.onSelected});

  final PlaybackController controller;

  /// 由页面负责「应用 + 落库」两件事 —— 落库要拿 settings 仓储，
  /// 而这个 widget 是纯展示。
  final ValueChanged<AudioEffectPreset> onSelected;

  @override
  Widget build(BuildContext context) {
    final active = controller.audioEffect;

    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '音效',
        onTap: () => unawaited(_openAnchoredMenu<AudioEffectPreset>(
          buttonContext: buttonContext,
          title: '音效',
          maxWidth: 300,
          onSelected: onSelected,
          rows: (context, select) => [
            // ⚠️ 用 `selectable` 而不是 `all`：macOS 上「直通」会把整部片
            // 卡死，列出来只会变成一条「点了没反应」的反馈。理由见
            // `PlayerAudioEffect.passthroughAvailable`。
            for (final p in PlayerAudioEffect.selectable)
              _MenuTile(
                onTap: () => select(p),
                child: _MenuRow(
                  label: PlayerAudioEffect.label(p),
                  // 每一项都要说清「什么时候它才有区别」：不写的话
                  // 「立体声」在笔记本上与「跟随片源」**完全一样**（设备本来
                  // 就是 2.0，`auto-safe` 已经下混过了），用户会以为功能坏了。
                  detail: PlayerAudioEffect.detail(p),
                  selected: p == active,
                ),
              ),
            const Divider(height: 1, thickness: 1, color: Colors.white12),
            const Padding(
              padding: EdgeInsets.fromLTRB(14, 9, 14, 11),
              child: Text(
                '人声增强 / 低音增强 / 虚拟环绕需要音频滤镜，当前内置播放引擎未提供。',
                style: TextStyle(
                  fontSize: 11,
                  color: Colors.white38,
                  height: 1.35,
                ),
              ),
            ),
          ],
        )),
        child: _BarButton(
          icon: Icons.graphic_eq_rounded,
          // 默认档不写全名（`跟随片源`），与隔壁「倍速」在 1.0x 时只写
          // 「倍速」同一套口径：控制栏只有那么宽，常态不该占地方。
          label: active == AudioEffectPreset.auto
              ? '音效'
              : PlayerAudioEffect.label(active),
          active: active != AudioEffectPreset.auto,
        ),
      ),
    );
  }
}

/// 片头菜单：看当前片头区间、跳过去、手动标记 / 清除。
///
/// ## 为什么这个入口必须存在
///
/// 「有片头标识就自动跳过」里的「标识」有两路来源：文件内章节（`Opening` /
/// `片头` 这类章节名）与用户手标的区间。而**网盘上的剧集绝大多数没有章节**
/// —— 压制时没人写。只有章节这一路的话，这个功能对大部分用户等于不存在。
///
/// ## 为什么标在「作品」而不是「这一集」
///
/// 同一部剧每集的片头位置几乎一样，让用户给 24 集各标一次是不可接受的。
/// 代价是各集片长略有差异时会有偏差 —— 这个取舍见 `MediaWork.introStartMs`。
class _IntroMenu extends StatelessWidget {
  const _IntroMenu({
    required this.controller,
    required this.work,
    required this.onAction,
  });

  final PlaybackController controller;
  final MediaWork work;
  final ValueChanged<_IntroAction> onAction;

  @override
  Widget build(BuildContext context) {
    final marker = controller.introMarker;
    final manual = work.introRange;
    final fromChapters = controller.introFromChapters;

    // 状态说明。三种情形对用户是**三件不同的事**，文案不能混：
    //   - 有章节：这是发布者给的准确信息，用户不需要做任何事；
    //   - 只有手标：告诉他这一份是「整部剧共用」的；
    //   - 都没有：告诉他可以自己标一次 —— 否则他不会想到这个功能还能用。
    final String status;
    if (fromChapters) {
      status = '来自文件章节（压制时写进去的），比手标更准';
    } else if (manual != null) {
      status = '来自你手动标记的区间，这部作品下的每一集共用';
    } else {
      status = '文件里没有章节标记。可以在这儿手动标一次，'
          '这部作品下的每一集都会用';
    }

    // 片尾那一段。⛔ 与片头**不是同一套优先级**：片尾没有文件章节可用
    // （章节只标片头），所以是两级 —— 手标 > 学习。
    //
    // ⛔ 显示的是**距末尾的偏移**而不是绝对时间：各集片长不同，绝对时间在
    //    这部作品里没有唯一解（见 `MediaWork.outroOffsetMs`）。
    final manualOutro = controller.manualOutroOffset;
    final learnedOutro = _PlayerPageState._outroOffsetOf(work);
    // 生效的那一份：手标 > 学习（走 `OutroSkip`，与播放时**同一份判据**）——
    // 文案要如实标出真正生效的那一份的来源，否则用户永远查不出是哪层在生效。
    final effectiveOutro = OutroSkip.effectiveOffset(
      manual: manualOutro,
      learned: learnedOutro,
    );
    final String outroLabel;
    final String outroStatus;
    if (effectiveOutro == null) {
      outroLabel = '还没有片尾标识';
      outroStatus = '播到片尾处点「标为片尾起点」，这部作品下的每一集都会用';
    } else if (effectiveOutro == manualOutro) {
      outroLabel = '片尾 距末尾 ${_fmtClock(effectiveOutro)}（手动标记）';
      outroStatus = '来自你手动标记的片尾起点，这部作品下的每一集共用';
    } else {
      outroLabel = '片尾 距末尾 ${_fmtClock(effectiveOutro)}（自动学习）';
      outroStatus = '来自自动学习的结论。手动标一次会压过它';
    }

    final now = _fmtClock(controller.position);

    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '片头 / 片尾',
        onTap: () => unawaited(_openAnchoredMenu<_IntroAction>(
          buttonContext: buttonContext,
          title: '片头 / 片尾',
          maxWidth: 330,
          onSelected: onAction,
          rows: (context, select) => [
            // 右键快捷入口没有可见按钮，不提示的话用户只会用这两步法。
            const _MenuTile(
              child: _MenuRow(
                label: '小提示',
                detail: '在进度条上右键，可直接把点中的位置标成片头起点 / 终点',
                dim: true,
              ),
            ),
            _MenuTile(
              child: _MenuRow(
                label: marker == null
                    ? '还没有片头标识'
                    : '片头 ${_fmtClock(marker.start)} → '
                        '${_fmtClock(marker.end)}（${marker.length.inSeconds} 秒）',
                detail: status,
                dim: marker == null,
              ),
            ),
            if (marker != null)
              _MenuTile(
                onTap: () => select(_IntroAction.jump),
                child: _MenuRow(
                  label: '跳到片头',
                  detail: '回到 ${_fmtClock(marker.start)}',
                ),
              ),
            _MenuTile(
              onTap: () => select(_IntroAction.setStart),
              child: _MenuRow(
                label: '把当前位置标为片头起点',
                detail: '当前位置 $now',
              ),
            ),
            _MenuTile(
              onTap: () => select(_IntroAction.setEnd),
              child: _MenuRow(
                label: '把当前位置标为片头终点',
                detail: '当前位置 $now',
              ),
            ),
            _MenuTile(
              child: _MenuRow(
                label: outroLabel,
                detail: outroStatus,
                dim: effectiveOutro == null,
              ),
            ),
            _MenuTile(
              onTap: () => select(_IntroAction.setOutro),
              child: _MenuRow(
                label: '把当前位置标为片尾起点',
                detail: '当前位置 $now',
              ),
            ),
            // 「清除」只在真的手标过时才给 —— 章节那份清不掉（它在文件里），
            // 给一个点了没反应的按钮比不给更让人困惑。
            //
            // ⛔ 判据是**三列**（片头起 / 片头止 / 片尾偏移）里任意一个非空，
            //    不是只看片头：只标了片尾的用户也必须能清掉它。
            if (manual != null || work.outroOffsetMs != null)
              _MenuTile(
                onTap: () => select(_IntroAction.clear),
                child: _MenuRow(
                  label: '清除手动标记',
                  detail: fromChapters
                      ? '清掉之后片头仍会用文件里的章节'
                      : '清掉之后这一部不再自动跳过片头 / 提示片尾',
                ),
              ),
          ],
        )),
        child: _BarButton(
          icon: Icons.content_cut_rounded,
          label: '片头',
          active: marker != null || manualOutro != null,
        ),
      ),
    );
  }
}

/// 控制栏上的菜单入口。
///
/// 用 `InkWell` 而不是 `PopupMenuButton`：菜单自己定位，但入口本身必须仍然
/// **可聚焦、可被遥控器 OK 激活** —— TV 上控制栏只走焦点链（见 `_remoteReachable`），
/// 换成一块不可聚焦的装饰就等于把这个入口从遥控器手里拿走了。
class _MenuButton extends StatelessWidget {
  const _MenuButton({
    required this.tooltip,
    required this.onTap,
    required this.child,
  });

  final String tooltip;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(6),
        child: child,
      ),
    );
  }
}

/// 菜单里的一行：可点，且能被遥控器 OK 激活。
class _MenuTile extends StatelessWidget {
  const _MenuTile({required this.child, this.onTap});

  final Widget child;

  /// `null` = 这一项不可点（比如服务端没给这一档转码）。
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        child: child,
      ),
    );
  }
}

/// 控制栏上的文字按钮（带图标）。
class _BarButton extends StatelessWidget {
  const _BarButton({
    required this.icon,
    required this.label,
    this.active = false,
  });

  final IconData icon;
  final String label;
  final bool active;

  @override
  Widget build(BuildContext context) {
    final color = active ? AppTheme.accent : AppTheme.muted;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 15, color: color),
          const SizedBox(width: 5),
          Text(label, style: TextStyle(fontSize: 11.5, color: color)),
        ],
      ),
    );
  }
}

/// 菜单里的一行：主标签 + 说明 + 选中勾。
///
/// 不自己定宽：宽度由 [AnchoredMenuPanel] 给（撑满面板），否则每行右边会空出
/// 一块、看着像没对齐。
class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.label,
    required this.detail,
    this.selected = false,
    this.dim = false,
  });

  final String label;
  final String detail;
  final bool selected;
  final bool dim;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  color: dim
                      ? AppTheme.dim
                      : (selected ? AppTheme.accent : AppTheme.text),
                ),
              ),
              if (detail.isNotEmpty)
                Text(
                  detail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 10.5, color: AppTheme.dim),
                ),
            ],
          ),
        ),
        if (selected)
          const Padding(
            padding: EdgeInsets.only(left: 8),
            child: Icon(Icons.check_rounded, size: 14, color: AppTheme.accent),
          ),
      ],
    );
  }
}

/// 控制栏上的「显示时间」开关。
///
/// 用两项「开启 / 关闭」带勾选，而不是塞一个 `Switch`：控制栏菜单是
/// `_MenuTile` + `_MenuRow` 这一套（可聚焦、遥控器 OK 可激活），换成 `Switch`
/// 会绕过焦点链。选完菜单就关，再打开能看到勾选换了边。
class _ClockMenu extends StatelessWidget {
  const _ClockMenu({required this.showClock, required this.onToggle});

  final bool showClock;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    return Builder(
      builder: (buttonContext) => _MenuButton(
        tooltip: '显示时间',
        onTap: () => unawaited(_openAnchoredMenu<bool>(
          buttonContext: buttonContext,
          title: '显示时间',
          onSelected: onToggle,
          rows: (context, select) => [
            _MenuTile(
              onTap: () => select(true),
              child: _MenuRow(
                label: '开启',
                detail: '全屏播放时右上角显示当前时间',
                selected: showClock,
              ),
            ),
            _MenuTile(
              onTap: () => select(false),
              child: _MenuRow(
                label: '关闭',
                detail: '不占用画面右上角',
                selected: !showClock,
              ),
            ),
          ],
        )),
        child: _BarButton(
          icon: Icons.schedule_rounded,
          label: '时间',
          active: showClock,
        ),
      ),
    );
  }
}

/// 右上角的当前时间（`HH:mm`）。
///
/// ## 为什么是独立 `StatefulWidget`
///
/// 播放页本身随着播放头频繁 rebuild；把「每分钟变一次」的时间塞进那个
/// `setState` 里，等于整页每分钟白重建一次。独立成一小块 State 之后，
/// 定时器的 `setState` 只重画这一个数字。
///
/// ## 为什么定时器 1 秒、却只在分钟变化时 setState
///
/// 1 秒一拍保证跨分钟的延迟不超过 1 秒；而显示的只有 `HH:mm`，同一分钟内
/// 每秒 `setState` 是纯浪费（暂停时也在跑）。
class _ClockLabel extends StatefulWidget {
  const _ClockLabel();

  @override
  State<_ClockLabel> createState() => _ClockLabelState();
}

class _ClockLabelState extends State<_ClockLabel> {
  late DateTime _now;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _now = DateTime.now();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      final now = DateTime.now();
      if (now.hour == _now.hour && now.minute == _now.minute) return;
      setState(() => _now = now);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final h = _now.hour.toString().padLeft(2, '0');
    final m = _now.minute.toString().padLeft(2, '0');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        '$h:$m',
        // 等宽：分钟从 09 跳到 10 时整块不会左右抖一下。
        style: AppTheme.mono.copyWith(
          fontSize: 16,
          fontWeight: FontWeight.w600,
          color: Colors.white,
        ),
      ),
    );
  }
}

/// 取链失败时的遮罩。
///
/// 必须给出**可行动的**说明：夸克取链失败的原因分好几类
/// （登录失效 / 文件被删 / 被所有路由拒绝），笼统写「播放失败」
/// 会让用户以为是播放器的问题而去重装应用。
/// 非致命提示条。
///
/// 刻意做成「贴顶的小药丸 + 可关闭」，而不是像 [_ErrorOverlay] 那样铺满画面：
/// 它要报告的事（这条字幕没挂上、这一档切不过去）**都不影响视频继续播放**，
/// 为此把画面挡住反而是更严重的故障 —— 实测就是这么翻的车。
/// 换清晰度时压在画面上的那一层：半透明 + 「正在切换…」。
///
/// ## 为什么**不**盖成不透明
///
/// 换档时 mpv 的视频输出**还挂着上一帧**，用户视线里的位置一点没变 ——
/// 把整块画面盖死等于把那一帧也抹了，看起来就是「重新缓存了一遍」，正是
/// 这个改动要消掉的那个观感。所以只压一层 55% 的黑。
///
/// ## 为什么要 [IgnorePointer]
///
/// 这层只是告知，不该吃掉点击：用户照样要能点暂停、点返回。独立窗口的
/// 加载罩出于同样的理由也这么写。
///
/// ## 与通用缓冲圈的关系
///
/// 两者在 `_buildStage` 里是**互斥**的：换档时画这一层，真正的网络卡顿才画
/// 那个裸转圈。同一处叠两个圈会让「切档」和「网卡了」看起来一模一样。
/// 切换中的加载过渡层：半透明遮罩 + 加载动画 + **实时下载速率**。
///
/// 改成 Stateful：加载中每秒采样一次 `/proc/self/net/dev`（复用资源探针的
/// 解析），把「下载速率 xx MB/s」显示出来 —— 用户选完集 / 切完画质后，
/// 想知道「是真的在下、还是卡住了」，速率是唯一客观的答案。
class _SwitchVeil extends StatefulWidget {
  const _SwitchVeil();

  @override
  State<_SwitchVeil> createState() => _SwitchVeilState();
}

class _SwitchVeilState extends State<_SwitchVeil> {
  Timer? _timer;
  int? _prevRx;
  DateTime? _prevAt;
  String _rateText = '';

  @override
  void initState() {
    super.initState();
    unawaited(_sample());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(_sample()));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _sample() async {
    final now = DateTime.now();
    final dev = await _readNetDev();
    if (dev != null && _prevRx != null && _prevAt != null) {
      final dt = now.difference(_prevAt!).inMicroseconds;
      if (dt > 0) {
        final kbs = (dev.$1 - _prevRx!) * 1e6 / dt / 1024;
        if (!mounted) return;
        setState(() {
          _rateText = kbs >= 1024
              ? '${(kbs / 1024).toStringAsFixed(1)} MB/s'
              : '${kbs.toStringAsFixed(0)} KB/s';
        });
      }
    }
    _prevRx = dev?.$1;
    _prevAt = now;
  }

  Future<(int, int)?> _readNetDev() async {
    try {
      final text = await File('/proc/self/net/dev').readAsString();
      return parseProcNetDev(text);
    } catch (_) {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.55),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 30,
                height: 30,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  color: Colors.white70,
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                '正在加载…',
                style: TextStyle(fontSize: 13, color: Colors.white),
              ),
              const SizedBox(height: 4),
              Text(
                _rateText.isEmpty ? '下载速率 —' : '下载速率 $_rateText',
                style: TextStyle(
                  fontSize: 12,
                  color: Colors.white.withValues(alpha: 0.75),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _NoticePill extends StatelessWidget {
  const _NoticePill({required this.message, required this.onDismiss});

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 460),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppTheme.panel2.withValues(alpha: 0.94),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: AppTheme.line),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 7, 4, 7),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.info_outline_rounded,
                size: 15,
                color: AppTheme.warn,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: AppTheme.text,
                  ),
                ),
              ),
              const SizedBox(width: 2),
              IconButton(
                onPressed: onDismiss,
                tooltip: '知道了',
                iconSize: 15,
                color: AppTheme.muted,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.close_rounded),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ErrorOverlay extends StatelessWidget {
  const _ErrorOverlay({
    required this.message,
    required this.onRetry,
    required this.onBack,
    this.focusNode,
    this.onRemove,
  });

  /// 挂在**第一个**动作按钮上的焦点节点，由播放页持有并 `requestFocus`。
  ///
  /// ## 为什么是「第一个」而不是「重新取链」
  ///
  /// 规则越简单越不会漂：**焦点落在最左边那个动作上**。这里它正好是「返回」——
  /// 唯一一个没有副作用的出口（与 `MissingMediaDialog` 把「暂不处理」放最前
  /// 是同一条理由）。想重试就按一下 → ，而 `Wrap` 里三个按钮的左右顺序
  /// 与焦点遍历顺序一致。
  ///
  /// ⛔ 少了它，遥控器**永远够不到这三个按钮**：这一层挂在画面节点的内部，
  /// 而画面节点的矩形铺满整个画面区 —— 方向键的「往下找」只会跳过它。
  final FocusNode? focusNode;

  final String message;
  final Future<void> Function() onRetry;
  final VoidCallback onBack;

  /// 「从媒体库移除」的出口。**`null` 表示不给这个出口** —— 只有确认
  /// 「网盘上已经没有这个文件」时才传（`PlaybackController.isFileMissing`）。
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AppTheme.cinema.withValues(alpha: 0.88),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.error_outline_rounded,
                size: 32,
                color: AppTheme.danger,
              ),
              const SizedBox(height: 14),
              const Text(
                '播放失败',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: AppTheme.text,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                message,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.7,
                  color: AppTheme.muted,
                ),
              ),
              const SizedBox(height: 20),
              // `Wrap` 而不是 `Row`：多出「从媒体库移除」那一个按钮之后，
              // 三个按钮在窄窗口（TV 上尤其）会挤成一行溢出。
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 10,
                runSpacing: 8,
                children: [
                  OutlinedButton(
                    focusNode: focusNode,
                    onPressed: onBack,
                    child: const Text('返回'),
                  ),
                  FilledButton(
                    onPressed: () => unawaited(onRetry()),
                    style: FilledButton.styleFrom(
                      backgroundColor: AppTheme.accent,
                    ),
                    child: const Text('重新取链'),
                  ),
                  if (onRemove != null)
                    TextButton(
                      onPressed: onRemove,
                      child: const Text(
                        '从媒体库移除…',
                        style: TextStyle(color: AppTheme.warn),
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
