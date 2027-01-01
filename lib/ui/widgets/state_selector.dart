import 'package:flutter/widgets.dart';

/// 细粒度 [Listenable] 选择器：仅在 [selector] 产出的值发生变化时重建子树，
/// 避免无关状态通知引发整页或全列表重建。
///
/// 当 [pauseWhenTickerDisabled] 为 true（默认）且所在分支被 [TickerMode]
/// 禁用（如后台隐藏 Tab、被播放页覆盖遮挡的底层页面或压栈路由）时自动暂停订阅，
/// 恢复可见时立即重绑并同步最新状态。
class ListenableSelector<T> extends StatefulWidget {
  const ListenableSelector({
    super.key,
    required this.listenable,
    required this.selector,
    required this.builder,
    this.child,
    this.pauseWhenTickerDisabled = true,
  });

  final Listenable listenable;
  final T Function() selector;
  final Widget Function(BuildContext context, T value, Widget? child) builder;
  final Widget? child;
  final bool pauseWhenTickerDisabled;

  @override
  State<ListenableSelector<T>> createState() => _ListenableSelectorState<T>();
}

class _ListenableSelectorState<T> extends State<ListenableSelector<T>> {
  late T _value;
  bool _subscribed = false;
  bool _tickerEnabled = true;

  @override
  void initState() {
    super.initState();
    _value = widget.selector();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled =
        !widget.pauseWhenTickerDisabled || TickerMode.valuesOf(context).enabled;
    _tickerEnabled = enabled;
    _syncSubscription();
  }

  @override
  void didUpdateWidget(covariant ListenableSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenable != widget.listenable && _subscribed) {
      oldWidget.listenable.removeListener(_handleChanged);
      widget.listenable.addListener(_handleChanged);
    }
    if (oldWidget.pauseWhenTickerDisabled != widget.pauseWhenTickerDisabled) {
      _tickerEnabled =
          !widget.pauseWhenTickerDisabled ||
          TickerMode.valuesOf(context).enabled;
      _syncSubscription();
    } else if (_subscribed) {
      _value = widget.selector();
    }
  }

  void _syncSubscription() {
    if (_tickerEnabled && !_subscribed) {
      _subscribed = true;
      widget.listenable.addListener(_handleChanged);
      _value = widget.selector();
    } else if (!_tickerEnabled && _subscribed) {
      _subscribed = false;
      widget.listenable.removeListener(_handleChanged);
    }
  }

  @override
  void dispose() {
    if (_subscribed) {
      widget.listenable.removeListener(_handleChanged);
      _subscribed = false;
    }
    super.dispose();
  }

  void _handleChanged() {
    final next = widget.selector();
    if (next != _value) {
      setState(() => _value = next);
    }
  }

  @override
  Widget build(BuildContext context) {
    return widget.builder(context, _value, widget.child);
  }
}

/// 感知 [TickerMode] 的 [ListenableBuilder]：不可见/被遮挡期间自动解绑高频监听
/// （如 5Hz 播放进度流），避免底层离屏页面持续空转 rebuild；恢复可见时立即重绑刷新。
class TickerAwareListenableBuilder extends StatefulWidget {
  const TickerAwareListenableBuilder({
    super.key,
    required this.listenable,
    required this.builder,
    this.child,
  });

  final Listenable listenable;
  final TransitionBuilder builder;
  final Widget? child;

  @override
  State<TickerAwareListenableBuilder> createState() =>
      _TickerAwareListenableBuilderState();
}

class _TickerAwareListenableBuilderState
    extends State<TickerAwareListenableBuilder> {
  bool _subscribed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled && !_subscribed) {
      _subscribed = true;
      widget.listenable.addListener(_handleChanged);
    } else if (!enabled && _subscribed) {
      _subscribed = false;
      widget.listenable.removeListener(_handleChanged);
    }
  }

  @override
  void didUpdateWidget(covariant TickerAwareListenableBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenable != widget.listenable && _subscribed) {
      oldWidget.listenable.removeListener(_handleChanged);
      widget.listenable.addListener(_handleChanged);
    }
  }

  @override
  void dispose() {
    if (_subscribed) {
      widget.listenable.removeListener(_handleChanged);
      _subscribed = false;
    }
    super.dispose();
  }

  void _handleChanged() => setState(() {});

  @override
  Widget build(BuildContext context) {
    return widget.builder(context, widget.child);
  }
}
