import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:kgka_music_hl/core/api_client.dart';
import 'package:kgka_music_hl/services/music_api.dart';

class _FakeResponseClient extends http.BaseClient {
  _FakeResponseClient(this.body);

  final String body;
  final List<Uri> requests = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    requests.add(request.url);
    return http.StreamedResponse(
      Stream.value(utf8.encode(body)),
      200,
      request: request,
      headers: {'content-type': 'application/json'},
    );
  }
}

void main() {
  group('MusicApi 听歌等级时长接口', () {
    test('查询模式不带参数，解析 data.d_sec 为服务端基线秒数', () async {
      final client = _FakeResponseClient(
        jsonEncode({
          'status': 1,
          'error_code': 0,
          'data': {'d_sec': 12345, 'p_grade': 3},
        }),
      );
      final api = MusicApi(ApiClient(client: client));

      final seconds = await api.listeningGradeSeconds();

      expect(seconds, 12345);
      expect(client.requests.single.queryParameters, isEmpty);
    });

    test('上报模式同时传 d_sec 与 diff_sec，并识别服务端接受', () async {
      final client = _FakeResponseClient(
        jsonEncode({
          'status': 1,
          'error_code': 0,
          'data': {'d_sec': 12645},
        }),
      );
      final api = MusicApi(ApiClient(client: client));

      final accepted = await api.reportListeningTime(
        baselineSeconds: 12345,
        deltaSeconds: 300,
      );

      expect(accepted, isTrue);
      final query = client.requests.single.queryParameters;
      expect(query['d_sec'], '12345');
      expect(query['diff_sec'], '300');
    });

    test('服务端拒绝上报时返回 false', () async {
      final client = _FakeResponseClient(
        jsonEncode({'status': 0, 'error_code': 30001}),
      );
      final api = MusicApi(ApiClient(client: client));

      final accepted = await api.reportListeningTime(
        baselineSeconds: 12345,
        deltaSeconds: 300,
      );

      expect(accepted, isFalse);
    });

    test('未登录（响应为 null）时查询返回 null、上报返回 false', () async {
      final client = _FakeResponseClient('null');
      final api = MusicApi(ApiClient(client: client));

      expect(await api.listeningGradeSeconds(), isNull);
      expect(
        await api.reportListeningTime(
          baselineSeconds: 0,
          deltaSeconds: 300,
        ),
        isFalse,
      );
    });
  });
}
