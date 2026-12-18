import '../models/music_models.dart';

/// 影响音质决策的网络类型。
///
/// 只区分对策略有意义的三类：Wi-Fi/有线、移动网络、无网络。
enum QualityNetworkKind { wifi, mobile, none, unknown }

/// 触发自动降档的原因。
enum QualityDowngradeReason {
  cellular('移动网络'),
  bluetooth('蓝牙输出');

  const QualityDowngradeReason(this.label);

  final String label;
}

/// 一次音质决策的结果。
///
/// [requested] 是用户设置（落盘的那一档），[effective] 是本次真正请求的档位。
/// 二者不同即表示发生了自动降档，[reason] 说明原因。
class QualityDecision {
  const QualityDecision({
    required this.requested,
    required this.effective,
    this.reason,
  });

  final AudioQuality requested;
  final AudioQuality effective;
  final QualityDowngradeReason? reason;

  bool get downgraded => reason != null;

  /// 供 UI 展示的一句话说明（无降档时为 null）。
  String? get note =>
      reason == null ? null : '${reason!.label}下自动使用 ${effective.badge}';

  @override
  String toString() =>
      'QualityDecision(${requested.badge} -> ${effective.badge}, '
      '${reason?.name ?? 'as-is'})';
}

/// 纯函数：根据网络、输出路由与用户开关，算出本次实际请求的档位。
///
/// 策略只往「降」的方向调整，永远不会把用户设置抬高：
/// - 蓝牙输出：A2DP/LE 链路本身有损，无损没有实际收益且更吃缓冲，
///   默认封顶 320K；用户打开「蓝牙也走无损」时按设置原样请求。
/// - 移动网络：单曲无损 30~50MB，起播与卡顿风险最高，封顶 320K。
/// - 其余情况（Wi-Fi、路由未知、关闭自适应）一律按用户设置请求。
QualityDecision decideQuality({
  required AudioQuality requested,
  required QualityNetworkKind network,
  required bool bluetoothOutput,
  required bool adaptiveEnabled,
  required bool allowLosslessOnBluetooth,
}) {
  if (!adaptiveEnabled || requested != AudioQuality.lossless) {
    return QualityDecision(requested: requested, effective: requested);
  }

  QualityDowngradeReason? reason;
  if (bluetoothOutput && !allowLosslessOnBluetooth) {
    reason = QualityDowngradeReason.bluetooth;
  } else if (network == QualityNetworkKind.mobile) {
    reason = QualityDowngradeReason.cellular;
  }
  if (reason == null) {
    return QualityDecision(requested: requested, effective: requested);
  }
  return QualityDecision(
    requested: requested,
    effective: AudioQuality.high,
    reason: reason,
  );
}
