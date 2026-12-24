import 'package:flutter/material.dart';

class NowPlayingBadge extends StatefulWidget {
  const NowPlayingBadge({
    super.key,
    required this.active,
    required this.playing,
    required this.color,
    this.size = 18,
  });

  final bool active;
  final bool playing;
  final Color color;
  final double size;

  @override
  State<NowPlayingBadge> createState() => _NowPlayingBadgeState();
}

class _NowPlayingBadgeState extends State<NowPlayingBadge>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 820),
    );
    _syncAnimation();
  }

  @override
  void didUpdateWidget(covariant NowPlayingBadge oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncAnimation();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _syncAnimation() {
    if (widget.active && widget.playing) {
      if (!_controller.isAnimating) {
        _controller.repeat(reverse: true);
      }
    } else if (_controller.isAnimating) {
      _controller.stop(canceled: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) {
      return SizedBox.square(dimension: widget.size);
    }

    return RepaintBoundary(
      child: SizedBox.square(
        dimension: widget.size,
        child: CustomPaint(
          painter: _NowPlayingPainter(
            animation: _controller,
            playing: widget.playing,
            color: widget.color,
          ),
        ),
      ),
    );
  }
}

class _NowPlayingPainter extends CustomPainter {
  _NowPlayingPainter({
    required this.animation,
    required this.playing,
    required this.color,
  }) : _paint = Paint()
         ..color = color
         ..style = PaintingStyle.fill,
       super(repaint: playing ? animation : null);

  final Animation<double> animation;
  final bool playing;
  final Color color;
  final Paint _paint;

  @override
  void paint(Canvas canvas, Size size) {
    final progress = playing ? animation.value : .42;
    final barWidth = size.width / 5;
    final gap = barWidth / 2;
    final radius = Radius.circular(barWidth);

    final v0 = (.42 + .36 * progress).clamp(.28, .92);
    final v1 = (.72 - .28 * progress).clamp(.28, .92);
    final v2 = (.48 + .44 * (1 - (progress - .5).abs() * 2)).clamp(.28, .92);

    _drawBar(canvas, size, 0, v0, barWidth, gap, radius);
    _drawBar(canvas, size, 1, v1, barWidth, gap, radius);
    _drawBar(canvas, size, 2, v2, barWidth, gap, radius);
  }

  void _drawBar(
    Canvas canvas,
    Size size,
    int index,
    double ratio,
    double barWidth,
    double gap,
    Radius radius,
  ) {
    final height = size.height * ratio;
    final left = index * (barWidth + gap) + gap / 2;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(left, size.height - height, barWidth, height),
        radius,
      ),
      _paint,
    );
  }

  @override
  bool shouldRepaint(covariant _NowPlayingPainter oldDelegate) {
    return oldDelegate.playing != playing ||
        oldDelegate.color != color ||
        oldDelegate.animation != animation;
  }
}
