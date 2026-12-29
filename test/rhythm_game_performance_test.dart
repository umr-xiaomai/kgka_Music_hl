import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/player_controller.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';
import 'package:kgka_music_hl/ui/pages/rhythm_game/rhythm_beat_engine.dart';
import 'package:kgka_music_hl/ui/pages/rhythm_game/rhythm_game_page.dart';

class _TestPlayer extends Fake implements PlayerController {
  _TestPlayer(this._song);

  final Song _song;

  @override
  Song get currentSong => _song;

  @override
  Duration get duration => _song.duration ?? const Duration(minutes: 3);

  @override
  bool isPlaying = true;

  @override
  double get playbackSpeed => 1.0;

  @override
  Duration position = Duration.zero;

  int seekCalls = 0;

  @override
  Future<void> play({PlayOrigin origin = PlayOrigin.userTap}) async {
    isPlaying = true;
  }

  @override
  Future<void> pause() async {
    isPlaying = false;
  }

  @override
  Future<void> seek(
    Duration target, {
    Song? expectedSong,
    int? expectedPlayRequest,
  }) async {
    seekCalls++;
    position = target;
  }
}

void main() {
  group('RhythmSpectrumEvaluator equivalence', () {
    const song = Song(
      id: 'spec-1',
      hash: 'spectrum_equiv_hash',
      title: 'Spectrum Test',
      artist: 'Tester',
      duration: Duration(minutes: 3),
    );

    test(
      'matches generateAudioSpectrum bit-for-bit across forward, backward, and out-of-range frames',
      () {
        final beats = RhythmBeatEngine.generateBeats(song);
        final eager = RhythmBeatEngine.generateAudioSpectrum(song, beats);
        final lazy = RhythmSpectrumEvaluator(song: song, beats: beats);

        expect(lazy.totalFrames, eager.length);

        // Forward sweep (sampled across full song + around beat centers).
        for (var f = 0; f < eager.length; f += 7) {
          final actual = lazy.frameAt(f);
          final expected = eager[f];
          expect(actual.length, 24);
          for (var b = 0; b < 24; b++) {
            expect(actual[b], expected[b], reason: 'frame=$f band=$b');
          }
        }

        // Backward seeks across arbitrary frames.
        for (final f in [eager.length - 1, 5000, 1200, 350, 75, 0, 2400, 10]) {
          final actual = lazy.frameAt(f);
          final expected = eager[f];
          for (var b = 0; b < 24; b++) {
            expect(actual[b], expected[b], reason: 'seek frame=$f band=$b');
          }
        }

        // Out-of-range frames return zeroed spectrum.
        expect(lazy.frameAt(-1), Float32List(24));
        expect(lazy.frameAt(eager.length), Float32List(24));
      },
    );

    test('lowerBoundBeatTime and lowerBoundBeatEndTime handle boundaries', () {
      final beats = RhythmBeatEngine.generateBeats(song);
      expect(RhythmBeatEngine.lowerBoundBeatTime(beats, 0), 0);
      expect(
        RhythmBeatEngine.lowerBoundBeatTime(beats, beats.last.timeMs + 1),
        beats.length,
      );
      final mid = beats.length ~/ 2;
      expect(
        RhythmBeatEngine.lowerBoundBeatTime(beats, beats[mid].timeMs),
        mid,
      );
      expect(
        RhythmBeatEngine.lowerBoundBeatEndTime(beats, beats[mid].endMs),
        mid,
      );
    });
  });

  group('RhythmGamePage cursor behavior', () {
    const song = Song(
      id: 'game-1',
      hash: 'cursor_behavior_hash',
      title: 'Cursor Test',
      artist: 'Tester',
      duration: Duration(minutes: 2),
    );

    testWidgets('detects miss, hit tap window, backward seek, and replay', (
      tester,
    ) async {
      final beats = RhythmBeatEngine.generateBeats(song);
      final firstNormal = beats.firstWhere(
        (b) =>
            b.noteType == NoteType.normal || b.noteType == NoteType.highPitch,
      );
      final nextNote = beats[beats.indexOf(firstNormal) + 1];

      final player = _TestPlayer(song)
        ..position = Duration(milliseconds: firstNormal.timeMs);

      await tester.pumpWidget(
        MaterialApp(home: RhythmGamePage(player: player)),
      );
      await tester.pump(const Duration(milliseconds: 16));

      // Tap inside hit window hits the first normal note.
      await tester.tapAt(const Offset(260, 400));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('失误'), findsNothing);

      // Advance past nextNote + 250ms without tapping -> triggers miss.
      player.position = Duration(milliseconds: nextNote.timeMs + 260);
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      expect(find.text('失误'), findsOneWidget);

      // Backward seek (>500ms jump) re-indexes cursors cleanly without errors.
      player.position = Duration.zero;
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));

      // Open pause overlay and trigger replay reset.
      await tester.tap(find.byIcon(Icons.pause_rounded));
      await tester.pump();
      await tester.tap(find.text('重新开始'));
      await tester.pump(const Duration(milliseconds: 16));
      expect(player.seekCalls, greaterThanOrEqualTo(1));
      expect(player.position, Duration.zero);

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
