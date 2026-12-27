import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import '../tool/check_api_drift.dart' as drift;

void main() {
  test('all anonymous contract fixtures pass through MockClient', () async {
    final requests = <http.Request>[];
    final checker = drift.ApiDriftChecker(
      baseUrl: Uri.parse('https://offline.example.test'),
      client: MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode(_responseFor(request)),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );

    final results = await checker.checkAll();

    expect(results, hasLength(7));
    expect(
      results.map((result) => result.status),
      everyElement(drift.ApiCheckStatus.pass),
    );
    expect(requests, hasLength(7));
    expect(requests.map((request) => request.url.path), <String>[
      '/search/hot',
      '/rank/list',
      '/top/playlist',
      '/top/song',
      '/top/album',
      '/search',
      '/search',
    ]);
    expect(requests[5].url.queryParameters['type'], 'song');
    expect(requests[6].url.queryParameters['type'], 'album');
    expect(
      requests.every((request) => !request.headers.containsKey('Cookie')),
      isTrue,
    );
  });

  test('missing list, rejected envelope, and missing song hash are DRIFT', () {
    final topSongs = drift.apiContracts().singleWhere(
      (contract) => contract.path == '/top/song',
    );

    final missingList = drift.validateContractResponse(
      topSongs,
      <String, dynamic>{'status': 1, 'data': <String, dynamic>{}},
    );
    expect(missingList.status, drift.ApiCheckStatus.drift);
    expect(missingList.details, contains(contains('missing list field')));

    final rejected = drift.validateContractResponse(topSongs, <String, dynamic>{
      'status': 0,
      'data': <String, dynamic>{'song_list': <dynamic>[]},
    });
    expect(rejected.status, drift.ApiCheckStatus.drift);
    expect(rejected.details, contains('response.status expected 1, got 0'));

    final statusTypeChanged = drift.validateContractResponse(
      topSongs,
      <String, dynamic>{
        'status': true,
        'data': <String, dynamic>{'song_list': <dynamic>[]},
      },
    );
    expect(statusTypeChanged.status, drift.ApiCheckStatus.drift);
    expect(
      statusTypeChanged.details,
      contains(contains('response.status type changed')),
    );

    final missingHash = drift.validateContractResponse(
      topSongs,
      <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'song_list': <dynamic>[
            <String, dynamic>{'songname': 'unplayable'},
          ],
        },
      },
    );
    expect(missingHash.status, drift.ApiCheckStatus.drift);
    expect(
      missingHash.details,
      contains(
        contains('response.data.song_list[0] missing required identifier'),
      ),
    );

    final hot = drift.apiContracts().first;
    final missingKeyword = drift.validateContractResponse(
      hot,
      <String, dynamic>{
        'status': 1,
        'data': <dynamic>[
          <String, dynamic>{
            'keywords': <dynamic>[<String, dynamic>{}],
          },
        ],
      },
    );
    expect(missingKeyword.status, drift.ApiCheckStatus.drift);
    expect(
      missingKeyword.details,
      contains('response.data[0].keywords[0] missing keyword field'),
    );
  });

  test('an HTTP failure is ERROR instead of a schema drift', () async {
    final contract = drift.apiContracts().first;
    final checker = drift.ApiDriftChecker(
      baseUrl: Uri.parse('https://offline.example.test'),
      client: MockClient(
        (_) async => http.Response('service unavailable', 503),
      ),
    );

    final result = await checker.check(contract);

    expect(result.status, drift.ApiCheckStatus.error);
    expect(result.details, contains('HTTP status 503'));
  });

  test('authenticated checks are added only with an explicit cookie', () async {
    final anonymousRequests = <http.Request>[];
    final anonymousChecker = drift.ApiDriftChecker(
      baseUrl: Uri.parse('https://offline.example.test'),
      client: MockClient((request) async {
        anonymousRequests.add(request);
        return http.Response(jsonEncode(_responseFor(request)), 200);
      }),
    );
    final anonymousResults = await anonymousChecker.checkAll();

    expect(anonymousResults, hasLength(7));
    expect(
      anonymousRequests.every(
        (request) =>
            request.url.path != '/recommend/songs' &&
            request.url.path != '/user/playlist',
      ),
      isTrue,
    );

    final authenticatedRequests = <http.Request>[];
    final authenticatedChecker = drift.ApiDriftChecker(
      baseUrl: Uri.parse('https://offline.example.test'),
      cookie: 'session=offline-test',
      client: MockClient((request) async {
        authenticatedRequests.add(request);
        return http.Response(jsonEncode(_responseFor(request)), 200);
      }),
    );
    final authenticatedResults = await authenticatedChecker.checkAll();

    expect(authenticatedResults, hasLength(9));
    final authRequests = authenticatedRequests.where(
      (request) =>
          request.url.path == '/recommend/songs' ||
          request.url.path == '/user/playlist',
    );
    expect(authRequests, hasLength(2));
    expect(
      authRequests.every(
        (request) => request.headers['Cookie'] == 'session=offline-test',
      ),
      isTrue,
    );
    expect(
      authenticatedRequests
          .where(
            (request) =>
                request.url.path != '/recommend/songs' &&
                request.url.path != '/user/playlist',
          )
          .every((request) => !request.headers.containsKey('Cookie')),
      isTrue,
    );
  });
}

Map<String, dynamic> _responseFor(http.Request request) {
  switch (request.url.path) {
    case '/search/hot':
      return <String, dynamic>{
        'status': 1,
        'data': <dynamic>[
          <String, dynamic>{
            'name': '热门',
            'keywords': <dynamic>[
              <String, dynamic>{'keyword': '晴天'},
            ],
          },
        ],
      };
    case '/rank/list':
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'info': <dynamic>[
            <String, dynamic>{'rankid': '8888'},
          ],
        },
      };
    case '/top/playlist':
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'special_list': <dynamic>[
            <String, dynamic>{'specialid': '7'},
          ],
        },
      };
    case '/top/song':
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'song_list': <dynamic>[
            <String, dynamic>{'hash': 'SONG-HASH'},
          ],
        },
      };
    case '/top/album':
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'chn': <dynamic>[
            <String, dynamic>{'albumid': '18'},
          ],
        },
      };
    case '/search':
      final type = request.url.queryParameters['type'];
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          if (type == 'song')
            'songs': <dynamic>[
              <String, dynamic>{'hash': 'SEARCH-HASH'},
            ]
          else
            'albums': <dynamic>[
              <String, dynamic>{'albumid': '19'},
            ],
        },
      };
    case '/recommend/songs':
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'song_list': <dynamic>[
            <String, dynamic>{'hash': 'DAILY-HASH'},
          ],
        },
      };
    case '/user/playlist':
      return <String, dynamic>{
        'status': 1,
        'data': <String, dynamic>{
          'info': <dynamic>[
            <String, dynamic>{'listid': '20'},
          ],
        },
      };
    default:
      throw StateError('unexpected path ${request.url.path}');
  }
}
