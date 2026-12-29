import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/core/json_codec_offload.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/playback_history_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _FailingPrefsStore extends SharedPreferencesStorePlatform {
  final Map<String, Object> _data = {};
  bool failNextSet = false;

  @override
  Future<bool> clear() async {
    _data.clear();
    return true;
  }

  @override
  Future<Map<String, Object>> getAll() async => Map<String, Object>.of(_data);

  @override
  Future<bool> remove(String key) async {
    _data.remove(key);
    return true;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (failNextSet) {
      failNextSet = false;
      return false;
    }
    _data[key] = value;
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('JsonCodecOffload', () {
    test('routes string and byte decode across 128 KiB threshold', () async {
      final smallJson = jsonEncode({'k': 'a' * 100});
      final largePayload = 'x' * (JsonCodecOffload.decodeThresholdBytes + 1024);
      final largeJson = jsonEncode({'k': largePayload});

      expect(JsonCodecOffload.shouldOffloadDecodeString(smallJson), isFalse);
      expect(JsonCodecOffload.shouldOffloadDecodeString(largeJson), isTrue);

      final smallBytes = Uint8List.fromList(utf8.encode(smallJson));
      final largeBytes = Uint8List.fromList(utf8.encode(largeJson));
      expect(JsonCodecOffload.shouldOffloadDecodeBytes(smallBytes), isFalse);
      expect(JsonCodecOffload.shouldOffloadDecodeBytes(largeBytes), isTrue);

      expect(await JsonCodecOffload.decodeJson(smallJson), {'k': 'a' * 100});
      expect(await JsonCodecOffload.decodeJson(largeJson), {'k': largePayload});
      expect(await JsonCodecOffload.decodeUtf8Json(smallBytes), {
        'k': 'a' * 100,
      });
      expect(await JsonCodecOffload.decodeUtf8Json(largeBytes), {
        'k': largePayload,
      });
    });

    test(
      'routes encode across 200-item list and nested map heuristic',
      () async {
        final smallList = List.generate(199, (i) => {'id': i});
        final largeList = List.generate(200, (i) => {'id': i});
        final nestedSmall = {
          'savedAt': 1,
          'payload': {'songs': smallList},
        };
        final nestedLarge = {
          'savedAt': 1,
          'payload': {'songs': largeList},
        };

        expect(JsonCodecOffload.shouldOffloadEncode(smallList), isFalse);
        expect(JsonCodecOffload.shouldOffloadEncode(largeList), isTrue);
        expect(JsonCodecOffload.shouldOffloadEncode(nestedSmall), isFalse);
        expect(JsonCodecOffload.shouldOffloadEncode(nestedLarge), isTrue);

        expect(
          await JsonCodecOffload.encodeJson(smallList),
          jsonEncode(smallList),
        );
        expect(
          await JsonCodecOffload.encodeJson(largeList),
          jsonEncode(largeList),
        );
        expect(
          await JsonCodecOffload.encodeJson(nestedLarge),
          jsonEncode(nestedLarge),
        );
      },
    );

    test('propagates FormatException below and above threshold', () async {
      const smallInvalid = '{not valid json';
      final largeInvalid =
          '{${' ' * JsonCodecOffload.decodeThresholdBytes}not valid';

      await expectLater(
        JsonCodecOffload.decodeJson(smallInvalid),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        JsonCodecOffload.decodeJson(largeInvalid),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        JsonCodecOffload.decodeUtf8Json(
          Uint8List.fromList(utf8.encode(largeInvalid)),
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test(
      'handles malformed UTF-8 identically below and above threshold',
      () async {
        Uint8List buildMalformed(int padding) {
          final prefix = utf8.encode('{"msg":"');
          final body = List<int>.filled(padding, 0x61); // 'a'
          final suffix = utf8.encode('"}');
          return Uint8List.fromList([
            ...prefix,
            ...body,
            0xff,
            0xfe,
            ...suffix,
          ]);
        }

        final smallBytes = buildMalformed(16);
        final largeBytes = buildMalformed(
          JsonCodecOffload.decodeThresholdBytes,
        );

        final smallDecoded =
            await JsonCodecOffload.decodeUtf8Json(
                  smallBytes,
                  allowMalformed: true,
                )
                as Map<String, dynamic>;
        final largeDecoded =
            await JsonCodecOffload.decodeUtf8Json(
                  largeBytes,
                  allowMalformed: true,
                )
                as Map<String, dynamic>;

        expect(smallDecoded['msg'], '${'a' * 16}\uFFFD\uFFFD');
        expect(
          largeDecoded['msg'],
          '${'a' * JsonCodecOffload.decodeThresholdBytes}\uFFFD\uFFFD',
        );

        await expectLater(
          JsonCodecOffload.decodeUtf8Json(smallBytes, allowMalformed: false),
          throwsA(isA<FormatException>()),
        );
        await expectLater(
          JsonCodecOffload.decodeUtf8Json(largeBytes, allowMalformed: false),
          throwsA(isA<FormatException>()),
        );
      },
    );
  });

  group('PlaybackHistoryService warm cache & consistency', () {
    late _FailingPrefsStore store;

    setUp(() async {
      store = _FailingPrefsStore();
      SharedPreferencesStorePlatform.instance = store;
      final prefs = await SharedPreferences.getInstance();
      await prefs.clear();
      await PlaybackHistoryService().clear();
      PlaybackHistoryService.debugDecodeCountForTesting = 0;
    });

    test(
      'record and count skip jsonDecode when _cachedRaw matches SharedPreferences',
      () async {
        final service = PlaybackHistoryService();
        const s1 = Song(id: '1', hash: 'h1', title: 'Song 1', artist: 'A');
        const s2 = Song(id: '2', hash: 'h2', title: 'Song 2', artist: 'B');
        const s3 = Song(id: '3', hash: 'h3', title: 'Song 3', artist: 'C');

        await service.record(s1);
        PlaybackHistoryService.debugDecodeCountForTesting = 0;

        await service.record(s2);
        await service.record(s3);
        await service.record(s1); // move duplicate to front

        expect(await service.count(), 3);
        expect(PlaybackHistoryService.debugDecodeCountForTesting, 0);

        final history = await service.getHistory();
        expect(history.map((s) => s.hash).toList(), ['h1', 'h3', 'h2']);
        expect(PlaybackHistoryService.debugDecodeCountForTesting, 0);
      },
    );

    test('stays consistent after clear() and failed writes', () async {
      final service = PlaybackHistoryService();
      const s1 = Song(id: '1', hash: 'h1', title: 'Song 1', artist: 'A');
      const s2 = Song(id: '2', hash: 'h2', title: 'Song 2', artist: 'B');

      await service.record(s1);
      expect(await service.count(), 1);

      store.failNextSet = true;
      await expectLater(service.record(s2), throwsA(isA<StateError>()));
      expect(await service.count(), 1);
      expect((await service.getHistory()).map((s) => s.hash), ['h1']);

      await service.clear();
      expect(await service.count(), 0);
      expect(await service.getHistory(), isEmpty);

      await service.record(s2);
      expect(await service.count(), 1);
      expect((await service.getHistory()).map((s) => s.hash), ['h2']);
    });
  });
}
