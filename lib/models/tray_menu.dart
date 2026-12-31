import 'package:flutter/foundation.dart';

/// 托盘能够触发的动作。
///
/// 用枚举而不是裸字符串：原生侧回传的是枚举名，只有能映射到这里的名字才会
/// 被接受，加/删动作时两侧不会出现拼写漂移。
///
/// 单独放在这个文件里，是为了让 [TrayService]（纯通道封装）和
/// [TrayController]（业务接线）共用同一份定义，又不互相 import。
enum TrayAction {
  togglePlay,
  previous,
  next,
  toggleFavorite,
  cyclePlaybackMode,
  showWindow,
  quit,
}

/// 托盘菜单中的一项。
///
/// 只描述「长什么样、能不能点」，不含任何业务判断——点下之后要做什么由
/// [action] 表达，由调用方翻译成具体的控制器调用。
@immutable
class TrayMenuItem {
  const TrayMenuItem({
    required this.action,
    required this.label,
    this.enabled = true,
  });

  /// 分隔线。其余字段被忽略。
  const TrayMenuItem.separator()
      : action = null,
        label = '',
        enabled = false;

  /// 点击该条目要执行的动作；分隔线为 null。
  final TrayAction? action;

  final String label;
  final bool enabled;

  bool get isSeparator => action == null;
}
