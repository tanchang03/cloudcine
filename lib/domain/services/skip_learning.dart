import 'dart:math' as math;

import 'intro_marker.dart';

/// 片头还是片尾。
///
/// 存名字而不是序号（见 `SkipSamples.kind`）：加一种类型时序号会整体错位，
/// 旧数据会**静默**变成另一种类型。
enum SkipKind {
  intro('片头'),
  outro('片尾');

  const SkipKind(this.label);

  final String label;

  /// 解析数据库里的字符串。认不出来返回 `null`（= 这条样本作废，
  /// 而不是「当成片头」—— 猜错会污染整个聚合）。
  static SkipKind? parse(String? raw) {
    for (final k in SkipKind.values) {
      if (k.name == raw) return k;
    }
    return null;
  }
}

/// 一条**原始落点样本**。
///
/// ## 它记的是「用户做了什么」，不是「片头在哪儿」
///
/// 单条样本**不足以**推出片头 —— 用户可能只是随便拖了一下。所以这一层
/// 只负责如实记录，判断交给 [SkipLearning.learn] 的跨集聚合。
class SkipSample {
  const SkipSample({
    required this.id,
    required this.itemId,
    required this.workKey,
    required this.kind,
    required this.anchor,
    this.from,
    required this.duration,
    this.negative = false,
    this.device = '',
    required this.createdAt,
  });

  /// 主键：`itemId#kind#毫秒时间戳`（见 [idFor]）。
  final String id;

  final String itemId;
  final String workKey;
  final SkipKind kind;

  /// 落点。片头 = 跳到的位置（片头终点）；片尾 = 「不想再看」的位置。
  final Duration anchor;

  /// 片头样本的**跳转起点**（片头起点）；片尾样本为 `null`。
  ///
  /// ⚠️ `null` 还表示「这条样本来自旧版本」—— 那时的语义固定是
  ///    `0 → anchor`，聚合时按起点 0 处理（见 `SkipAnchor.from`）。
  final Duration? from;

  /// 这次播放的总时长。
  final Duration duration;

  /// 负样本（用户撤销 / 回拖作废）。不参与聚合。
  final bool negative;

  /// 产生这条样本的设备（只用于排查，不参与聚合）。
  final String device;

  final DateTime createdAt;

  /// 距末尾的偏移。**片尾聚合用的就是它** ——
  /// 各集片长不同（正片 45 分钟、特辑 60 分钟），绝对时间跨集不可比，
  /// 而「离结尾还有多久开始是片尾」这个量是稳定的。
  Duration get offset => duration - anchor;

  /// 生成主键。
  ///
  /// ⛔ 用「媒体项 + 类型 + 毫秒时间戳」而不是自增 id：两端各自生成 id 时
  ///    不会撞车（备份合并之后仍然唯一），而自增 id 在合并两份库时**必然**
  ///    冲突 —— 而冲突的表现是「样本被覆盖」，不报错。
  ///
  /// ⚠️ 同一毫秒内对同一个媒体项、同一种类型采样两次会得到同一个 id
  ///    （后者覆盖前者）。这在现实中不可能发生：一次播放里每类锚点
  ///    最多产出一次（见 [SkipAnchorCollector]）。
  static String idFor({
    required String itemId,
    required SkipKind kind,
    required DateTime at,
  }) =>
      '$itemId#${kind.name}#${at.millisecondsSinceEpoch}';

  @override
  String toString() =>
      'SkipSample(${kind.name}, ${anchor.inSeconds}s/${duration.inSeconds}s'
      '${negative ? ", 负样本" : ""})';
}

/// 采集器产出的**有效落点**。
///
/// 「有效」的定义见 [SkipAnchorCollector]：用户在这个位置**停下来看了
/// 一会儿**，而不是拖过去又拖走。
class SkipAnchor {
  const SkipAnchor({
    required this.anchor,
    required this.duration,
    required this.playStart,
    this.from,
  });

  final Duration anchor;
  final Duration duration;

  /// 这次播放**是从哪儿开始的**。
  ///
  /// 判片头必须用它：续播（从上次位置继续）时「跳到落点」这个区间
  /// 是否完整、用户有没有看过起点之前的内容，都与它有关。
  final Duration playStart;

  /// 这次跳转的**起点**（`from → anchor`）。
  ///
  /// 片头不再假设「从 0 开始」：很多剧集是**冷开场两分多钟之后**才是片头
  /// （实测《黑岛监狱》2:40–3:00）。只记终点的话，学出来的区间只能是
  /// `[0, 3:00]`，自动跳过一次会连带把 2:40 的正片丢掉。
  ///
  ///   * 片头样本：用户实际拖动的起点；
  ///   * 片尾样本：`null`（片尾只需要「从哪儿不想看了」这一个点）。
  ///
  /// ⚠️ 旧数据没有这一项（`null`）：那些样本的语义就是「从 0 跳到落点」，
  ///    聚合时按 `from = 0` 处理，与写入它们时的行为一致。
  final Duration? from;

  /// 落点距末尾的偏移。判片尾用它（各集片长不同，绝对时间不可比）。
  Duration get offset => duration - anchor;

  @override
  String toString() => from == null
      ? 'SkipAnchor(${anchor.inSeconds}s, 起播 ${playStart.inSeconds}s)'
      : 'SkipAnchor(${from!.inSeconds}s→${anchor.inSeconds}s, '
          '起播 ${playStart.inSeconds}s)';
}

/// 一次 seek 的观测。
class SeekObservation {
  const SeekObservation({
    required this.from,
    required this.to,
    required this.duration,
    required this.rate,
  });

  /// 跳转**前**的播放头位置。
  final Duration from;

  /// 跳转**后**的目标位置。
  final Duration to;

  final Duration duration;

  /// 当时的播放倍速。
  final double rate;
}

/// 把「用户拖了一下」变成「用户决定在这儿看」的**状态机**。
///
/// ## 为什么必须有这一层
///
/// 用户在进度条上拖一次，动机是**多义**的：跳片头、跳片尾、回看刚才那段、
/// 拖错了再拖一次、找位置。直接把每次拖拽的目标记下来求平均，会被「随便拖」
/// 严重污染 —— 学出一个并不存在的片头，然后播放器照着它**自动跳过去**，
/// 用户莫名其妙丢了内容，且没有任何提示。
///
/// ## 判据：只有「停下来连续观看」的落点才有信息量
///
/// 一次 seek 之后，如果从落点起**连续自然播放**超过 [stableWatch] 且
/// 期间没有新的 seek，那个落点才被确认。于是：
///
///   * 「拖来拖去」自动被过滤 —— 中间那些落点都因为「很快就又拖了」而不成立；
///   * 「回拖」（落点之后又往回跳）直接作废；
///   * 「拖到末尾然后**看完**」也被作废（见 [notePosition]）—— 那是用户想看
///     那段内容，那里不是片尾。
///
/// ⛔ 一个实例对应**一次播放**。换集 / 换清晰度 / 重开流都要 [reset] ——
///    漏了它的后果是 `_pending` 带着上一集的落点，把下一集的锚点算错。
class SkipAnchorCollector {
  SkipAnchorCollector({
    this.stableWatch = SkipLearning.stableWatch,
    this.minSeekDelta = SkipLearning.minSeekDelta,
  });

  /// 落点之后要连续观看多久才算「停下来了」。
  final Duration stableWatch;

  /// 小于这个幅度的 seek 不记（防抖、防误触）。
  final Duration minSeekDelta;

  Duration? _pending;
  Duration? _pendingFrom;
  Duration? _pendingDuration;
  Duration _playStart = Duration.zero;

  bool _introEmitted = false;
  bool _outroEmitted = false;

  /// 当前有没有一个待确认的落点。测试与排查用。
  Duration? get pending => _pending;

  /// 这次播放是从哪儿开始的（判片头要用）。
  Duration get playStart => _playStart;

  /// 这次播放**正式开始**（第一次拿到非零位置）时调一次。
  ///
  /// ⛔ 起播位置就是**第一次**拿到的位置，不是「续播点」—— 用户可能手动
  ///    拖到第 5 分钟才开始看，那也不算从头起播。所以这个值只写一次。
  void notePlayStart(Duration position) {
    if (_playStart != Duration.zero) return;
    _playStart = position;
  }

  /// 用户拖了一次（或按了一次快进）。**只记录待确认的落点，不产出锚点。**
  ///
  /// 过滤掉的三类：
  ///   * **倍速**：`rate != 1.0` 时「位置」的语义变了（用户在扫剧），
  ///     锚点与其他集不可比；
  ///   * **幅度太小**：`to - from < minSeekDelta`，是误触或防抖抖动；
  ///   * **后退**：`to <= from`，用户想回看，不是想跳过什么。
  void noteSeek(SeekObservation obs) {
    // 任何一次 seek 都先作废上一个待确认落点：用户在那儿没停下来。
    _pending = null;
    _pendingFrom = null;
    _pendingDuration = null;

    if (obs.rate != 1.0) return;
    if (obs.duration <= Duration.zero) return;
    if (obs.to <= obs.from) return;
    if (obs.to - obs.from < minSeekDelta) return;

    _pending = obs.to;
    // 起点与终点一起记：片头是**一段区间**，只留终点会让学出来的区间
    // 永远从 0 开始（见 `SkipAnchor.from`）。
    _pendingFrom = obs.from;
    _pendingDuration = obs.duration;
  }

  /// 播放头动了。**片头锚点唯一被确认的地方。**
  ///
  /// 两个分支：
  ///   1. `position < pending` ⇒ 用户**回拖**了 ⇒ 待确认落点作废
  ///      （这正是「拖拽点不在片头片尾」里最麻烦的那一类）；
  ///   2. `position - pending >= stableWatch` ⇒ 用户在那儿停下来看了 ⇒ 确认。
  ///
  /// ## ⛔ 这里**不产出片尾锚点**，哪怕落点落在片尾窗口里
  ///
  /// 「看了 15 秒」不足以说明「这里不是片尾」：用户完全可能拖到片尾前
  /// 一分钟、看 20 秒、然后把整集看完 —— 那说明那 60 秒里有内容，
  /// 不是片尾。而停留确认是**不可撤回**的（确认完 `_pending` 就清了），
  /// 所以这里一旦产出就没法再纠正。
  ///
  /// 片尾走的是另一条更强的信号：[noteEpisodeSwitch]。用户「不想看了」
  /// 这个意图在**切下一集**这个动作上表达得比任何 seek 都清楚，而且它是
  /// 终态 —— 没有「再看一会儿」的可能，也就不需要停留确认。
  SkipAnchor? notePosition(Duration position) {
    final pending = _pending;
    if (pending == null) return null;

    if (position < pending) {
      _pending = null;
      _pendingFrom = null;
      _pendingDuration = null;
      return null;
    }

    if (position - pending < stableWatch) return null;

    final duration = _pendingDuration!;
    final from = _pendingFrom;
    _pending = null;
    _pendingFrom = null;
    _pendingDuration = null;

    final anchor = SkipAnchor(
      anchor: pending,
      duration: duration,
      playStart: _playStart,
      from: from,
    );
    if (SkipLearning.classify(anchor) != SkipKind.intro) return null;
    if (_introEmitted) return null;
    _introEmitted = true;
    return anchor;
  }

  /// 用户**切到了下一集**（或退出播放）。
  ///
  /// ## 为什么这是片尾最强、也是唯一的信号
  ///
  /// 用户「跳过片尾」的动作通常不是「拖到末尾」，而是**从某个位置直接切下一集**
  /// ——「我不想看了」这个意图在切集这个动作上表达得比任何 seek 都清楚。
  ///
  /// ⛔ 它**不需要** [stableWatch] 确认：切集是终态，没有「再看一会儿」的
  ///    可能。这恰好补上了 [notePosition] 的短板 —— 停留确认**不可撤回**，
  ///    而「拖到片尾看完」和「拖到片尾切集」在停留那一刻长得一模一样，
  ///    只有等到切集时才分得清。
  ///
  /// ⛔ 传的是**切集那一刻**的播放头位置，不是「用户之前拖到哪儿」。
  ///    语义是「用户不想看最后这一段」，而那一段的起点就是他按下切集时
  ///    所在的位置。传拖拽落点会把中间看过的内容也算进片尾。
  ///
  /// ⚠️ 返回的锚点仍然要过 [SkipLearning.classify]：
  ///   * 用户看了 10 秒就切集（既不构成片头也不构成片尾）→ `null`；
  ///   * 一集自然播完、自动连播下一集（位置 ≈ 片长、偏移 ≈ 0）→ `null`。
  SkipAnchor? noteEpisodeSwitch({
    required Duration position,
    required Duration duration,
  }) {
    _pending = null;
    _pendingFrom = null;
    _pendingDuration = null;
    if (duration <= Duration.zero) return null;

    final anchor = SkipAnchor(
      anchor: position,
      duration: duration,
      playStart: _playStart,
    );
    if (SkipLearning.classify(anchor) != SkipKind.outro) return null;
    if (_outroEmitted) return null;
    _outroEmitted = true;
    return anchor;
  }

  /// 换集 / 换清晰度 / 重开流。**保留不了任何东西** ——
  /// 起播位置也要重记，否则下一集会被当成「从头起播」而其实不是。
  void reset() {
    _pending = null;
    _pendingFrom = null;
    _pendingDuration = null;
    _playStart = Duration.zero;
    _introEmitted = false;
    _outroEmitted = false;
  }
}

/// 学习出的**片头**：`[start, end]`。
///
/// ## ⛔ 起点不再恒为 0
///
/// 旧模型假设「片头总在开头」，于是只学终点、起点写死 0。真实剧集里大量
/// 片头在**冷开场之后**（实测《黑岛监狱》2:40–3:00）—— 那样学出来的
/// `[0, 3:00]` 自动跳一次会连带把 2 分多钟正片丢掉。现在起点与终点都从
/// 用户实际拖动的那一段聚合出来。
class LearnedIntro {
  const LearnedIntro({
    required this.start,
    required this.end,
    required this.samples,
    required this.spread,
  });

  /// 片头起点。
  final Duration start;

  /// 片头终点。
  final Duration end;

  /// 参与聚合的样本数。
  final int samples;

  /// 中位绝对偏差（MAD）—— 「各集落点有多集中」。越小越可信。
  /// 取起点与终点两个 MAD 里较大的一个。
  final Duration spread;

  Duration get length => end - start;

  @override
  String toString() =>
      'LearnedIntro(${start.inSeconds}s→${end.inSeconds}s, '
      '$samples 样本, 散布 ${spread.inSeconds}s)';
}

/// 学习出的**片尾**：只有「距末尾的偏移」一个数。
class LearnedOutro {
  const LearnedOutro({
    required this.offset,
    required this.samples,
    required this.spread,
  });

  /// 距末尾的偏移。播放时用 `duration - offset` 算落点。
  final Duration offset;

  final int samples;
  final Duration spread;

  @override
  String toString() =>
      'LearnedOutro(末尾前 ${offset.inSeconds}s, $samples 样本, '
      '散布 ${spread.inSeconds}s)';
}

/// 一次完整的学习结果（片头 + 片尾，各自可能没有）。
class SkipLearningOutcome {
  const SkipLearningOutcome({this.intro, this.outro});

  final LearnedIntro? intro;
  final LearnedOutro? outro;

  /// 写进 `media_works.learned_samples` 的那个数：取两者的**较大值**。
  ///
  /// 用一个数而不是两个，是因为 UI 上只需要回答「这个结果有多少集撑着」——
  /// 而片头与片尾的样本常常就是同一批集（用户既跳片头也跳片尾）。
  int get samples => math.max(intro?.samples ?? 0, outro?.samples ?? 0);

  /// 什么都没学出来。
  bool get isEmpty => intro == null && outro == null;

  @override
  String toString() =>
      'SkipLearningOutcome(intro=$intro, outro=$outro)';
}

/// 「为什么还没学出来」——把 `learn()` 的拒绝原因摊开给 UI 看。
///
/// 以前 `learn()` 返回空结论时,调用方只知道「没学出来」,不知道是样本
/// 不够、落点太散、还是中位数跑出了窗口;用户那边就表现为「看了一集又
/// 一集,什么都没发生」。这一层**不改变任何判定**,只是把判定过程讲清楚。
enum SkipLearnStatus {
  /// 一条有效正样本都没有。
  noSamples('暂无有效样本'),

  /// 样本还没攒够 `minSamples`,但落点集中、中位数在窗口内 ——
  /// 有一个可以交给用户裁决的低置信候选。
  collecting('正在攒样本'),

  /// 落点散布(MAD)超标,即使攒够样本也会被拒。
  tooSpread('落点差异较大'),

  /// 中位数跑出了片头 / 片尾窗口。
  outOfWindow('落点超出常见范围'),

  /// 样本数、散布、窗口三项全过:`learn()` 已学出正式结论。
  learned('已识别');

  const SkipLearnStatus(this.label);

  final String label;
}

/// 某一类(片头 / 片尾)的学习进度。**两类各自独立计数**。
class SkipKindProgress {
  const SkipKindProgress({
    required this.kind,
    required this.collected,
    required this.negative,
    required this.needed,
    required this.status,
    required this.spread,
    this.suggestion,
    this.introSuggestion,
  });

  final SkipKind kind;

  /// 参与聚合的正样本条数(与 `learn*` 完全同口径:排除负样本)。
  final int collected;

  /// 被作废的负样本条数(撤销 / 回拖)。只用于说明,不参与聚合。
  final int negative;

  /// 攒够正式结论需要多少样本,恒等于 [SkipLearning.minSamples]。
  final int needed;

  final SkipLearnStatus status;

  /// 这批落点的 MAD。
  final Duration spread;

  /// **低置信候选（片尾）**：样本不足但落点集中、中位数在窗口内时的
  /// 「距末尾偏移」。仅 [status] 为 [SkipLearnStatus.collecting] 时非 `null`。
  ///
  /// ⚠️ 它**不是**正式结论,不会自己生效,要用户在 UI 上点一次确认。
  final Duration? suggestion;

  /// **低置信候选（片头）**：起点与终点都从样本里来。
  ///
  /// 与 [suggestion] 分开放，是因为片头现在是一段**区间**（起点可以不是 0），
  /// 而片尾仍然只有一个数（距末尾偏移）。合成一个 `Duration` 会把片头的
  /// 起点藏回去 —— 那正是这次要修的问题。
  final IntroMarker? introSuggestion;

  bool get hasSuggestion => suggestion != null || introSuggestion != null;

  /// 还差几条才能自动生效;已经 learned 时为 0。
  int get remaining => collected >= needed ? 0 : needed - collected;

  @override
  String toString() =>
      '${kind.label}: $collected/$needed 样本, $status'
      '${suggestion == null ? '' : ', 候选 ${suggestion!.inSeconds}s'}';
}

/// 一次完整的学习进度(片头 + 片尾)。
class SkipLearningProgress {
  const SkipLearningProgress({required this.intro, required this.outro});

  final SkipKindProgress intro;
  final SkipKindProgress outro;

  SkipKindProgress of(SkipKind kind) =>
      kind == SkipKind.intro ? intro : outro;

  /// 有没有可以交给用户裁决的候选。
  bool get hasSuggestion => intro.hasSuggestion || outro.hasSuggestion;

  /// 把**某一类**的候选打包成可直接交给 `saveLearnedSkip` 的结论。
  ///
  /// 只取 [kind] 那一半:一次落点只可能是片头或片尾,把另一半也写进去
  /// 会把「还没采到样本」的那一类凭空固化成一个结论。
  SkipLearningOutcome outcomeFor(SkipKind kind) {
    final p = of(kind);
    if (kind == SkipKind.intro) {
      final marker = p.introSuggestion;
      if (marker == null) return const SkipLearningOutcome();
      return SkipLearningOutcome(
        intro: LearnedIntro(
          start: marker.start,
          end: marker.end,
          samples: p.collected,
          spread: p.spread,
        ),
      );
    }
    final value = p.suggestion;
    if (value == null) return const SkipLearningOutcome();
    return SkipLearningOutcome(
      outro: LearnedOutro(
        offset: value,
        samples: p.collected,
        spread: p.spread,
      ),
    );
  }

  @override
  String toString() =>
      'SkipLearningProgress(intro=$intro, outro=$outro)';
}

/// [_cluster] 的结果。把「中位数 / MAD / 窗口」一次算完,让 `learn*` 与
/// `progress` 共用**同一份判定**,免得两处各写一遍、日后各自漂移。
class _Cluster {
  const _Cluster(this.count, this.center, this.spread, this.withinWindow);

  final int count;
  final Duration? center;
  final Duration spread;
  final bool withinWindow;
}

/// 片头的两个中位数（起点、终点）合在一起。
class _IntroCluster {
  const _IntroCluster({
    required this.count,
    required this.start,
    required this.end,
    required this.spread,
    required this.withinWindow,
  });

  final int count;
  final Duration? start;
  final Duration? end;
  final Duration spread;
  final bool withinWindow;
}

/// 「跳过片头 / 片尾」的学习规则。
///
/// ## 全部是纯函数
///
/// 抽成纯函数不是为了好看，是因为它要在**两个播放器**（主窗口内置播放页 +
/// 独立播放窗口）里各用一遍，而这两处跑在不同的 Flutter 引擎里、够不到
/// 对方的代码。规则散成两份就会变成「内置页学得对、独立窗口学得怪」——
/// 与 `IntroSkip` 抽出来的理由完全一样。
///
/// ## 为什么用中位数 + MAD，而不是均值 + 标准差
///
/// 拖错一次就产生一个离群点：均值会被拽偏，标准差会被拉爆（一个 5 分钟的
/// 离群点就能让「12 集都很一致」的片头看起来完全不可信）。中位数与
/// 中位绝对偏差（MAD）对离群点**免疫**。
///
/// ## 认不出来就什么都不做
///
/// 每一条门槛不满足时都返回 `null`，而不是「取一个近似值」。这与
/// `IntroMarkerDetector.detect` 的取舍一致：**宁可不生效，也不勉强生效**。
/// 用户手动拖一次的成本，远低于被自动跳到错误位置的成本（那是不可逆的）。
abstract final class SkipLearning {
  const SkipLearning._();

  // ------------------------------------------------------------------
  // 采集侧阈值
  // ------------------------------------------------------------------

  /// 落点之后要连续观看多久才算「停下来了」。
  ///
  /// ⚠️ **这是最需要真机校准的一个参数**。太短挡不住探索性拖拽；
  /// 太长会让「跳完片头紧接着又跳片尾」的连续操作互相干扰。
  /// 15 秒是估计值：足够长到排除「拖过去瞄一眼」，足够短到不打断正常观看。
  static const Duration stableWatch = Duration(seconds: 15);

  /// 小于这个幅度的 seek 不记（防抖、防误触）。
  static const Duration minSeekDelta = Duration(seconds: 3);

  // ------------------------------------------------------------------
  // 分类窗口
  // ------------------------------------------------------------------

  /// 片头**终点**的下界。比这更短的「片头」跳过去毫无意义，只是让画面抖一下。
  static const Duration introMinAnchor = Duration(seconds: 15);

  /// 片头**终点**的上界。**再晚就不是片头了。**
  ///
  /// 旧版写死 3 分钟，前提是「片头总在开头」。真实片源里冷开场之后的片头
  /// 常见于 2~8 分钟，所以上界放宽到 15 分钟（与文件章节那条路
  /// `IntroMarkerDetector.maxStart` 同口径）。挡住「用户拖到第 20 分钟看
  /// 剧情」靠的还是这一条 —— 那种情况下自动跳过去会丢掉半集内容。
  static const Duration introMaxEnd = Duration(minutes: 15);

  /// **旧样本**（没有起点、语义固定为 `0 → anchor`）的终点上界。
  ///
  /// 单独留 3 分钟而不是跟着 [introMaxEnd] 放宽：旧样本本来就是按「片头在
  /// 开头」采集的，把第 10 分钟的落点也算成旧式片头，反而会把历史噪声带进
  /// 新结论。等这条作品攒够 3 条**带起点**的新样本，旧样本就自然淘汰。
  static const Duration introLegacyMaxEnd = Duration(minutes: 3);

  /// 片头区间本身的长度上下界。与文件章节那条路（`IntroMarkerDetector`）
  /// 同口径：太短只是画面抖一下，太长更可能是把正片整段标成了片头。
  static const Duration introMinLength = Duration(seconds: 5);
  static const Duration introMaxLength = Duration(minutes: 10);

  /// 只有起播位置早于这个值，才认为这一集是**从头起播**的。
  ///
  /// 续播（从上次位置继续）不产生片头锚点：用户没看过开头，
  /// 「0 → 落点」这个区间根本不成立。
  static const Duration fromStartMax = Duration(seconds: 30);

  /// 片尾偏移的下界（`duration - anchor`）。
  static const Duration outroMinOffset = Duration(seconds: 10);

  /// 片尾偏移的上界。距末尾超过 5 分钟的落点**不是片尾**，是「跳到中后段」。
  static const Duration outroMaxOffset = Duration(minutes: 5);

  /// 短于这个时长的片子**不学习**。
  ///
  /// 片头窗口（`0~3min`）与片尾窗口（`duration-5min ~ duration-10s`）在
  /// `duration < 8min` 时会重叠，判定不可靠。宁可挡掉短视频，
  /// 也不要在两个窗口之间猜。
  static const Duration minDuration = Duration(minutes: 8);

  // ------------------------------------------------------------------
  // 聚合侧阈值
  // ------------------------------------------------------------------

  /// 最少样本数。3 集是「不是偶然」的最低门槛。
  static const int minSamples = 3;

  /// 片头落点的最大中位绝对偏差。
  static const Duration introMaxSpread = Duration(seconds: 8);

  /// 片尾偏移的最大中位绝对偏差。
  ///
  /// 比片头松 2 秒：片尾的落点比片头随意（用户可能看到字幕开始才切，
  /// 也可能提前几秒切），这个量天生更散。
  static const Duration outroMaxSpread = Duration(seconds: 10);

  // ------------------------------------------------------------------
  // 分类
  // ------------------------------------------------------------------

  /// 把一个有效落点分到片头 / 片尾；都不在窗口内返回 `null`。
  ///
  /// ⛔ **先判片尾再判片头**。两个窗口在短片上会重叠，而 `minDuration`
  ///    已经挡掉了那种情况 —— 所以这里的顺序只影响「恰好同时满足」的
  ///    边角情形，而片尾的窗口更窄（10s~5min 距末尾），更可信。
  static SkipKind? classify(SkipAnchor anchor) {
    final duration = anchor.duration;
    if (duration < minDuration) return null;

    final offset = duration - anchor.anchor;
    if (offset >= outroMinOffset && offset <= outroMaxOffset) {
      return SkipKind.outro;
    }

    // 片头必须接近**从头起播**：续播到一集中间再拖一次，大概率是在找位置，
    // 不是在跳片头。
    if (anchor.playStart > fromStartMax) return null;

    final from = anchor.from;
    if (from == null) {
      // 旧样本（或旧版本传上来的回报）：语义固定是 `0 → anchor`。
      if (anchor.anchor < introMinAnchor) return null;
      if (anchor.anchor > introLegacyMaxEnd) return null;
      return SkipKind.intro;
    }

    // 新样本：**起点和终点都要在窗口里**，且区间长度合理。
    // 这正是不再把 `[0, end]` 硬当成片头的那一步 —— 2:40→3:00 学出来
    // 就是 2:40→3:00，而不是 0→3:00。
    if (anchor.anchor < introMinAnchor) return null;
    if (anchor.anchor > introMaxEnd) return null;
    if (from > introMaxEnd) return null;
    final length = anchor.anchor - from;
    if (length < introMinLength) return null;
    if (length > introMaxLength) return null;
    return SkipKind.intro;
  }

  // ------------------------------------------------------------------
  // 聚合
  // ------------------------------------------------------------------

  /// 一批样本 → 学习结果。
  static SkipLearningOutcome learn(List<SkipSample> samples) =>
      SkipLearningOutcome(
        intro: learnIntro(samples),
        outro: learnOutro(samples),
      );

  /// 一批样本 → **学习进度**(含低置信候选与「为什么还没学出来」)。
  ///
  /// 与 [learn] 共用同一份判定([_cluster]),所以「进度说已识别」与
  /// 「learn 真的学出结论」永远一致,不会出现两套标准各自漂移。
  /// 它**不改动** [learn] 的任何门槛:候选只是把「还差几集」这段等待
  /// 摊开给用户看,并提供一次「要不要提前生效」的裁决机会。
  static SkipLearningProgress progress(List<SkipSample> samples) =>
      SkipLearningProgress(
        intro: _introProgress(samples),
        outro: _kindProgress(
          samples,
          SkipKind.outro,
          outroMinOffset,
          outroMaxOffset,
          outroMaxSpread,
        ),
      );

  /// 学出片头区间（`[start, end]`）。认不出来返回 `null`。
  static LearnedIntro? learnIntro(List<SkipSample> samples) {
    final c = _introCluster(samples);
    if (c.count < minSamples) return null;
    if (c.spread > introMaxSpread) return null;
    if (!c.withinWindow) return null;

    return LearnedIntro(
      start: c.start!,
      end: c.end!,
      samples: c.count,
      spread: c.spread,
    );
  }

  /// 学出片尾偏移。认不出来返回 `null`。
  static LearnedOutro? learnOutro(List<SkipSample> samples) {
    // ⛔ 用 `offset`（距末尾）而不是 `anchor`（绝对时间）：
    //    各集片长不同，绝对时间跨集不可比。
    final c = _cluster(
      _positiveValues(samples, SkipKind.outro, intro: false),
      outroMinOffset,
      outroMaxOffset,
    );
    if (c.count < minSamples) return null;
    if (c.spread > outroMaxSpread) return null;
    if (!c.withinWindow) return null;

    return LearnedOutro(
      offset: c.center!,
      samples: c.count,
      spread: c.spread,
    );
  }

  /// 取出某一类、未被作废的样本值。片头取 `anchor`,片尾取 `offset`。
  static List<Duration> _positiveValues(
    List<SkipSample> samples,
    SkipKind kind, {
    required bool intro,
  }) => <Duration>[
        for (final s in samples)
          if (s.kind == kind && !s.negative) intro ? s.anchor : s.offset,
      ];

  /// 片头那一类的学习进度。
  ///
  /// 与片尾**不是同一套**：片尾只有一个值（距末尾偏移），片头是一段区间，
  /// 进度与候选都必须同时带上起点和终点。
  static SkipKindProgress _introProgress(List<SkipSample> samples) {
    final c = _introCluster(samples);
    final negative =
        samples.where((s) => s.kind == SkipKind.intro && s.negative).length;
    final status = _statusOfRaw(c.count, c.spread, c.withinWindow, introMaxSpread);
    final suggestion = status == SkipLearnStatus.collecting &&
            c.start != null &&
            c.end != null
        ? IntroMarker(start: c.start!, end: c.end!)
        : null;

    return SkipKindProgress(
      kind: SkipKind.intro,
      collected: c.count,
      negative: negative,
      needed: minSamples,
      status: status,
      spread: c.spread,
      introSuggestion: suggestion,
    );
  }

  /// 片头样本 → 起点 / 终点两个中位数 + 各自 MAD。
  ///
  /// **优先只看带起点的新样本**：只要攒到一条，就说明采集侧已经能给出区间，
  /// 这时把旧样本按 `from = 0` 混进来只会把起点往 0 拽（正是要修的错）。
  /// 一条新样本都没有时，才整体退回旧语义（`0 → anchor`），保证升级后的
  /// 存量作品不会突然失去结论。
  static _IntroCluster _introCluster(List<SkipSample> samples) {
    final positive = <SkipSample>[
      for (final s in samples)
        if (s.kind == SkipKind.intro && !s.negative) s,
    ];
    final modern = <SkipSample>[
      for (final s in positive)
        if (s.from != null) s,
    ];

    final chosen = modern.isNotEmpty ? modern : positive;
    if (chosen.isEmpty) {
      return const _IntroCluster(
        count: 0,
        start: null,
        end: null,
        spread: Duration.zero,
        withinWindow: false,
      );
    }

    final isLegacy = modern.isEmpty;
    final starts = <Duration>[
      for (final s in chosen) isLegacy ? Duration.zero : s.from!,
    ];
    final ends = <Duration>[for (final s in chosen) s.anchor];

    final startCluster = _cluster(starts, Duration.zero, introMaxEnd);
    final endCluster = _cluster(
      ends,
      introMinAnchor,
      isLegacy ? introLegacyMaxEnd : introMaxEnd,
    );
    final start = startCluster.center;
    final end = endCluster.center;
    final spread = startCluster.spread > endCluster.spread
        ? startCluster.spread
        : endCluster.spread;

    var within = start != null &&
        end != null &&
        startCluster.withinWindow &&
        endCluster.withinWindow;
    if (within) {
      final length = end - start;
      within = length >= introMinLength && length <= introMaxLength;
    }

    return _IntroCluster(
      count: chosen.length,
      start: start,
      end: end,
      spread: spread,
      withinWindow: within,
    );
  }

  static SkipKindProgress _kindProgress(
    List<SkipSample> samples,
    SkipKind kind,
    Duration lower,
    Duration upper,
    Duration maxSpread,
  ) {
    final c = _cluster(
      _positiveValues(samples, kind, intro: kind == SkipKind.intro),
      lower,
      upper,
    );
    final negative =
        samples.where((s) => s.kind == kind && s.negative).length;
    final status = _statusOf(c, maxSpread);

    // 只有「还在攒样本、且这批落点本身可信」才给候选。
    // 已经能正式学出结论（status == learned）时不给 —— 那条路走 learn()，
    // 不需要用户再点一次；样本数为 0 / 散布超标 / 中位数出窗也不给，
    // 那三种情况连「猜一个给用户看」的资格都没有（宁可不生效）。
    final Duration? suggestion =
        status == SkipLearnStatus.collecting ? c.center : null;

    return SkipKindProgress(
      kind: kind,
      collected: c.count,
      negative: negative,
      needed: minSamples,
      status: status,
      spread: c.spread,
      suggestion: suggestion,
    );
  }

  static SkipLearnStatus _statusOf(_Cluster c, Duration maxSpread) =>
      _statusOfRaw(c.count, c.spread, c.withinWindow, maxSpread);

  static SkipLearnStatus _statusOfRaw(
    int count,
    Duration spread,
    bool withinWindow,
    Duration maxSpread,
  ) {
    if (count == 0) return SkipLearnStatus.noSamples;
    if (spread > maxSpread) return SkipLearnStatus.tooSpread;
    if (!withinWindow) return SkipLearnStatus.outOfWindow;
    if (count >= minSamples) return SkipLearnStatus.learned;
    return SkipLearnStatus.collecting;
  }

  /// 中位数。空列表返回 `null`。
  ///
  /// 偶数个取中间两个的**平均**（而不是任取一个）：取平均不会偏向任何一侧，
  /// 而「取较小的那个」在样本数为 4 时会系统性地偏小。
  static Duration? median(List<Duration> values) {
    if (values.isEmpty) return null;
    final sorted = [...values]..sort();
    final mid = sorted.length ~/ 2;
    if (sorted.length.isOdd) return sorted[mid];
    return Duration(
      microseconds:
          (sorted[mid - 1].inMicroseconds + sorted[mid].inMicroseconds) ~/ 2,
    );
  }

  /// 中位绝对偏差（MAD）：每个值与 [center] 的距离，再取中位数。
  ///
  /// 它是「这批落点有多集中」的直接度量 —— 比标准差抗离群点。
  /// 空列表返回 [Duration.zero]（调用方已经先过 `minSamples`）。
  static Duration medianAbsoluteDeviation(
    List<Duration> values,
    Duration center,
  ) {
    if (values.isEmpty) return Duration.zero;
    final deviations = <Duration>[
      for (final v in values)
        v >= center ? v - center : center - v,
    ];
    return median(deviations) ?? Duration.zero;
  }

  /// 一批落点 → 中位数 / MAD / 是否落在窗口内。
  ///
  /// `learn*` 与 `progress` 都走这里:前者拿它判「能不能正式生效」,
  /// 后者拿它判「还差几集 / 为什么没成 / 有没有可推荐的候选」。
  /// 空列表时 `center` 为 `null`,调用方据此走 `noSamples`。
  static _Cluster _cluster(
    List<Duration> values,
    Duration lower,
    Duration upper,
  ) {
    final center = median(values);
    if (center == null) {
      return const _Cluster(0, null, Duration.zero, false);
    }
    final spread = medianAbsoluteDeviation(values, center);
    return _Cluster(
      values.length,
      center,
      spread,
      center >= lower && center <= upper,
    );
  }
}
