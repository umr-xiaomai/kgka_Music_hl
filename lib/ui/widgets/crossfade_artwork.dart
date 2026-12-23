import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import '../../services/cover_service.dart';
import 'artwork.dart';

/// 切歌时的封面交叉淡化。
///
/// 行为分三种情况，对应「拿到封面」「还在等封面」「确认没有封面」：
///
/// 1. **及时拿到封面**（歌曲自带，或已在缓存里）：新旧两张图叠加，
///    新图淡入、旧图淡出 —— 这是最主要也是最顺滑的路径。
/// 2. **没及时拿到**：先淡入默认占位（[Artwork] 的渐变 + 音符）。
///    - 歌曲本身没有封面（[CoverService.isKnownMissingCover]）：直接停在占位，不再重试。
///    - 网络问题：按 [CoverService] 的退避节奏继续重试，拿到后再从占位淡入新封面。
/// 3. **关闭该功能**：不做过渡，与改动前完全一致。
///
/// ## 为什么不用 AnimationController
///
/// `AnimationController.forward()` 按**墙上时钟**推进：切歌那一帧通常很重
/// （解码新封面、写队列快照、切音源），实测单帧可卡 200~300ms，300ms 的动画
/// 会在两帧之内直接跳到终点，看上去就是硬切。
///
/// 这里改为**限制单帧步长**的 Ticker：无论这一帧实际耗时多久，动画最多前进
/// [_maxFrameStep]。代价是卡顿时动画总时长会被拉长，但换来的是「过渡一定看得见」。
///
/// ## 为什么不在 [SongArtwork] 里直接做
///
/// [SongArtwork] 被列表（50px 级别）大量复用，那里做交叉淡化既没有视觉意义，
/// 又会给滚动中的每一行加一个 Ticker。这个组件只在播放页那几处大封面与背景上使用。
class CrossfadeArtwork extends StatefulWidget {
  const CrossfadeArtwork({
    super.key,
    required this.song,
    required this.size,
    this.borderRadius = 8,
    this.icon = Icons.music_note_rounded,
    this.outgoingWrapper,
  });

  final Song song;
  final double size;
  final double borderRadius;
  final IconData icon;

  /// 包住「正在淡出的旧封面」的额外变换。
  ///
  /// **只有切歌产生的过渡才会套用**；补取封面成功产生的过渡不套用 ——
  /// 那是同一首歌，新旧两层本该在同一个角度。
  ///
  /// ## 典型用法
  ///
  /// 外层把整个封面放进一个旋转的 Transform 里，切歌时又把旋转复位到 0，
  /// 于是旧封面会先被拽回 0 度再开始淡出。调用方把**复位前的角度**作为
  /// 常量偏移套在旧层上即可：
  ///
  /// ```dart
  /// outgoingWrapper: (child) => Transform.rotate(angle: _angleBeforeReset, child: child),
  /// ```
  ///
  /// 两层角速度相同，角度差是常量，所以一个偏移就够，不需要第二个 Ticker。
  final Widget Function(Widget child)? outgoingWrapper;

  @override
  State<CrossfadeArtwork> createState() => _CrossfadeArtworkState();
}

class _CrossfadeArtworkState extends State<CrossfadeArtwork>
    with SingleTickerProviderStateMixin {
  /// 过渡总时长（按「有效帧时间」累加，不受卡顿影响）。
  static const Duration _duration = Duration(milliseconds: 300);

  /// 单帧最多推进多少动画时间。
  ///
  /// 60fps 下每帧约 16.7ms，30fps 约 33ms。取 33ms：正常帧率下动画按真实时长
  /// 走，一旦出现卡顿，超出的部分不计入动画时间。
  static const Duration _maxFrameStep = Duration(milliseconds: 33);

  /// 两轮补取之间的间隔。
  ///
  /// [CoverService.resolve] 内部一轮已经退避了约 15 秒，这里只做短暂间隔，
  /// 避免「网络恢复后仍要再等很久」—— 用户看到占位却迟迟不出现封面的体感很差。
  static const Duration _retryGap = Duration(seconds: 2);

  late final Ticker _ticker;

  /// 已推进的动画时间。
  Duration _elapsed = _duration;

  /// Ticker 上一帧的时间戳；null 表示刚开始或已停止。
  Duration? _tickerStartElapsed;

  /// 当前显示的封面地址；null 表示显示占位。
  String? _currentUrl;

  /// 上一张封面的地址，叠加在下面淡出。
  ///
  /// 只在过渡进行中非空；过渡结束后置空，避免旧图一直占着显存。
  String? _previousUrl;

  /// 当前下层（旧封面）是否来自**切歌**过渡。
  ///
  /// 只有切歌过渡才套 [CrossfadeArtwork.outgoingWrapper]：补取封面成功产生的
  /// 过渡是同一首歌，新旧两层本该在同一个角度，套偏移反而会让占位图错位。
  bool _outgoingFromSongSwitch = false;

  /// 发起补取时的歌曲标识，用来丢弃过期结果。
  String? _resolvingSongKey;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    _currentUrl = CoverService.instance.resolveSync(widget.song);
    unawaited(_resolveCover());
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  /// 0.0 ~ 1.0 的进度（已套缓动）。
  double get _t {
    if (_elapsed >= _duration) return 1.0;
    return Curves.easeOutCubic.transform(
      _elapsed.inMicroseconds / _duration.inMicroseconds,
    );
  }

  void _onTick(Duration elapsed) {
    // 关键：按 delta 推进，但把单帧步长封顶。卡顿帧不会吃掉动画。
    final delta = _tickerStartElapsed == null
        ? Duration.zero
        : elapsed - _tickerStartElapsed!;
    _tickerStartElapsed = elapsed;

    final step = delta > _maxFrameStep ? _maxFrameStep : delta;
    final next = _elapsed + step;
    if (next >= _duration) {
      setState(() {
        _elapsed = _duration;
        // 动画走完：旧图已经完全透明，释放掉。
        _previousUrl = null;
      });
      _ticker.stop();
      _tickerStartElapsed = null;
      return;
    }
    setState(() => _elapsed = next);
  }

  /// 开始一次过渡：从 0 起步并启动 Ticker。
  void _startFade() {
    _elapsed = Duration.zero;
    _tickerStartElapsed = null;
    if (!_ticker.isActive) _ticker.start();
  }

  @override
  void didUpdateWidget(covariant CrossfadeArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_songChanged(oldWidget.song, widget.song)) {
      // 同一首歌反复重建（例如父组件 setState）不触发过渡。
      return;
    }

    if (!ThemeController.instance.coverCrossfadeEnabled) {
      // 功能关闭：即时切换，不留动画。
      _currentUrl = CoverService.instance.resolveSync(widget.song);
      _previousUrl = null;
      _outgoingFromSongSwitch = false;
      _elapsed = _duration;
      _ticker.stop();
      _tickerStartElapsed = null;
      unawaited(_resolveCover());
      return;
    }

    // 旧图留在下层淡出，新图（或占位）叠在上面淡入。
    _previousUrl = _currentUrl;
    _currentUrl = CoverService.instance.resolveSync(widget.song);
    _outgoingFromSongSwitch = true;
    _startFade();
    unawaited(_resolveCover());
  }

  static bool _songChanged(Song a, Song b) =>
      a.hash != b.hash || a.id != b.id || a.coverUrl != b.coverUrl;

  static String _songKey(Song song) => '${song.hash}|${song.id}';

  /// 补取缺失的封面。
  ///
  /// [CoverService.resolve] 内部已含指数退避重试（最多 [CoverService.maxAttempts]
  /// 次）。网络失败不写负缓存，所以这里在「本轮全部失败」后隔一会儿再试下一轮，
  /// 直到拿到封面或确认歌曲本身没有封面。
  Future<void> _resolveCover() async {
    final song = widget.song;
    final key = _songKey(song);
    _resolvingSongKey = key;

    // 自带封面或已缓存：resolve 会立刻返回，不需要循环。
    if (song.coverUrl != null && song.coverUrl!.isNotEmpty) return;
    if (CoverService.instance.resolveSync(song) != null) return;
    // 已确认没有封面：不再重试。
    if (CoverService.instance.isKnownMissingCover(song)) return;

    while (mounted && _resolvingSongKey == key) {
      final url = await CoverService.instance.resolve(song);
      if (!mounted || _resolvingSongKey != key) return;

      if (url != null && url.isNotEmpty) {
        _applyResolved(url);
        return;
      }
      // 确认这首歌没有封面：停在占位，不再重试。
      if (CoverService.instance.isKnownMissingCover(song)) return;
      // 仍是网络问题：resolve 内部已经退避过 1+2+4+8 秒，这里再让出一点间隔。
      await Future<void>.delayed(_retryGap);
    }
  }

  /// 补取成功：从占位（或旧图）淡入新封面。
  void _applyResolved(String url) {
    if (!ThemeController.instance.coverCrossfadeEnabled) {
      setState(() => _currentUrl = url);
      return;
    }
    setState(() {
      _previousUrl = _currentUrl;
      _currentUrl = url;
      // 同一首歌的补取过渡：新旧两层同角度，不套偏移。
      _outgoingFromSongSwitch = false;
    });
    _startFade();
  }

  @override
  Widget build(BuildContext context) {
    final previous = _previousUrl;
    final t = _t;
    // Artwork 在 size 有限时用 SizedBox.square 包裹，无限时用 SizedBox.expand。
    // 这里不能给 Stack 设 fit: expand —— 上层若已用 SizedBox.square 约束
    // （如 mini_player 的 38px 唱片、车机面板的封面），expand 会与它冲突。
    return Stack(
      alignment: Alignment.center,
      children: [
        // 下层：旧封面淡出。过渡结束后不再构建，释放显存。
        if (previous != null && t < 1.0)
          Opacity(
            opacity: 1.0 - t,
            child: _wrapOutgoing(_buildArtwork(previous)),
          ),
        // 上层：新封面（或占位）淡入。
        Opacity(
          opacity: t,
          child: _buildArtwork(_currentUrl),
        ),
      ],
    );
  }

  Widget _buildArtwork(String? url) => Artwork(
    url: url,
    size: widget.size,
    borderRadius: widget.borderRadius,
    icon: widget.icon,
  );

  /// 给旧封面套上调用方要求的额外变换（仅切歌过渡）。
  Widget _wrapOutgoing(Widget child) {
    final wrapper = widget.outgoingWrapper;
    if (wrapper == null || !_outgoingFromSongSwitch) return child;
    return wrapper(child);
  }
}
