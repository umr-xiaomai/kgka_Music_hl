import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/ui/pages/rhythm_game/rhythm_beat_engine.dart';
import 'package:kgka_music_hl/ui/pages/rhythm_game/rhythm_game_page.dart';

class _Player extends Fake implements PlayerController {
  @override
  Song get currentSong => const Song(
    id: '1',
    hash: 'hold',
    title: '节拍',
    artist: '测试',
    duration: Duration(minutes: 2),
  );
  @override
  Duration get duration => currentSong.duration!;
  @override
  bool get isPlaying => true;
  @override
  double get playbackSpeed => 1;
  @override
  Duration position = Duration.zero;
}

void main() {
  for (final mode in ['提前松手', '系统取消', '按到结束']) {
    testWidgets('长键$mode，其他手指不接管', (tester) async {
      final player = _Player();
      final hold = RhythmBeatEngine.generateBeats(
        player.currentSong,
      ).firstWhere((b) => b.noteType == NoteType.hold);
      player.position = Duration(milliseconds: hold.timeMs);
      await tester.pumpWidget(
        MaterialApp(home: RhythmGamePage(player: player)),
      );
      final finger = await tester.startGesture(const Offset(260, 400));
      await tester.pump(const Duration(milliseconds: 130));
      expect(find.text('按住!'), findsOneWidget);
      await tester.tapAt(const Offset(500, 400));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('失误'), findsNothing);
      if (mode == '提前松手') await finger.up();
      if (mode == '系统取消') await finger.cancel();
      player.position = Duration(milliseconds: hold.endMs + 10);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      if (mode == '按到结束') await finger.up();
      expect(find.text(mode == '按到结束' ? '完成!' : '失误'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
