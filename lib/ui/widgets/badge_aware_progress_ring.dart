import 'dart:math' as math;

import 'package:flutter/material.dart';

/// 带缺口的分段进度环。
///
/// 与普通 [CircularProgressIndicator] 不同：在右下方留出一段固定缺口
/// （默认 84°，缺口中心 45°），收藏角标正好落在这个缺口里，二者不重叠。
/// 进度从缺口右端开始顺时针绘制，长度按可用弧长（360° - 缺口）比例分配。
class BadgeAwareProgressRing extends StatelessWidget {
  const BadgeAwareProgressRing({
    super.key,
    required this.progress,
    required this.color,
    this.size = 46,
    this.strokeWidth = 2.2,
    this.gapDegrees = 100,
    this.gapCenterDegrees = 45,
  });

  final double progress;
  final Color color;
  final double size;
  final double strokeWidth;
  final double gapDegrees;
  final double gapCenterDegrees;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _RingPainter(
            progress: progress.clamp(0.0, 1.0),
            color: color,
            strokeWidth: strokeWidth,
            gapDegrees: gapDegrees,
            gapCenterDegrees: gapCenterDegrees,
          ),
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  const _RingPainter({
    required this.progress,
    required this.color,
    required this.strokeWidth,
    required this.gapDegrees,
    required this.gapCenterDegrees,
  });

  final double progress;
  final Color color;
  final double strokeWidth;
  final double gapDegrees;
  final double gapCenterDegrees;

  @override
  void paint(Canvas canvas, Size size) {
    if (progress <= 0) return;
    final rect = Rect.fromLTWH(
      strokeWidth / 2,
      strokeWidth / 2,
      size.width - strokeWidth,
      size.height - strokeWidth,
    );
    // 缺口右端（顺时针起点）：缺口中心 + 半个缺口。
    final startDeg = gapCenterDegrees + gapDegrees / 2;
    final availableDeg = 360 - gapDegrees;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(
      rect,
      startDeg * math.pi / 180,
      progress * availableDeg * math.pi / 180,
      false,
      paint,
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) =>
      old.progress != progress ||
      old.color != color ||
      old.strokeWidth != strokeWidth ||
      old.gapDegrees != gapDegrees ||
      old.gapCenterDegrees != gapCenterDegrees;
}
