// 手工按需诊断工具，不作为 PR 阻断门禁。
//
// This file deliberately has no CI or PR integration. Run it when an operator
// wants to compare a live response with the client-facing API contracts.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

const _defaultBaseUrl = 'https://music.api.hoilai.cn';

/// The result of checking one API contract.
enum ApiCheckStatus { pass, drift, error }

extension ApiCheckStatusLabel on ApiCheckStatus {
  String get label => switch (this) {
    ApiCheckStatus.pass => 'PASS',
    ApiCheckStatus.drift => 'DRIFT',
    ApiCheckStatus.error => 'ERROR',
  };
}

typedef ApiItemValidator = List<String> Function(Object? item, int index);

/// A small, public description of one endpoint contract.
class ApiContract {
  const ApiContract({
    required this.path,
    required this.name,
    this.query = const <String, String>{},
    this.listFields = const <String>[],
    this.requiredItemFields = const <String>[],
    this.itemValidator,
    this.requiresCookie = false,
  });

  final String path;
  final String name;
  final Map<String, String> query;
  final List<String> listFields;
  final List<String> requiredItemFields;
  final ApiItemValidator? itemValidator;
  final bool requiresCookie;
}

/// The observable result returned by the pure response validator and HTTP run.
class ApiCheckResult {
  const ApiCheckResult({
    required this.contract,
    required this.status,
    this.details = const <String>[],
  });

  final ApiContract contract;
  final ApiCheckStatus status;
  final List<String> details;

  bool get failed => status != ApiCheckStatus.pass;
}

/// Returns the seven anonymous checks and, when a cookie is supplied, two
/// authenticated checks. No cookie is ever embedded in these definitions.
List<ApiContract> apiContracts({String? cookie}) {
  final contracts = <ApiContract>[
    const ApiContract(
      path: '/search/hot',
      name: 'hot search',
      listFields: <String>['list', 'hot', 'keywords', 'data'],
      itemValidator: _validateHotItem,
    ),
    const ApiContract(
      path: '/rank/list',
      name: 'rank boards',
      query: <String, String>{'page': '1'},
      listFields: <String>['info', 'rank_list', 'ranks', 'data'],
      requiredItemFields: <String>['rankid'],
    ),
    const ApiContract(
      path: '/top/playlist',
      name: 'recommended playlists',
      query: <String, String>{'category_id': '0', 'page': '1'},
      listFields: <String>['special_list', 'playlists', 'list', 'data'],
      requiredItemFields: <String>[
        'global_collection_id',
        'specialid',
        'listid',
      ],
    ),
    const ApiContract(
      path: '/top/song',
      name: 'new songs',
      query: <String, String>{'type': '21608', 'page': '1'},
      listFields: <String>['song_list', 'songs', 'lists', 'data'],
      requiredItemFields: <String>['hash', 'FileHash', 'hash_320', 'hash_flac'],
    ),
    const ApiContract(
      path: '/top/album',
      name: 'new albums',
      query: <String, String>{'page': '1', 'pagesize': '10'},
      listFields: <String>['chn', 'album_list', 'albums', 'list', 'data'],
      requiredItemFields: <String>['albumid', 'album_id', 'id'],
    ),
    const ApiContract(
      path: '/search',
      name: 'Kugou song search',
      query: <String, String>{
        'keywords': '周杰伦',
        'page': '1',
        'pagesize': '5',
        'type': 'song',
      },
      listFields: <String>['songs', 'song', 'lists', 'data'],
      requiredItemFields: <String>['hash', 'FileHash', 'hash_320', 'hash_flac'],
    ),
    const ApiContract(
      path: '/search',
      name: 'Kugou album search',
      query: <String, String>{
        'keywords': '周杰伦',
        'page': '1',
        'pagesize': '5',
        'type': 'album',
      },
      listFields: <String>['albums', 'album', 'lists', 'data'],
      requiredItemFields: <String>['albumid', 'album_id', 'id'],
    ),
  ];

  if (cookie != null && cookie.trim().isNotEmpty) {
    contracts.addAll(const <ApiContract>[
      ApiContract(
        path: '/recommend/songs',
        name: 'daily recommendations',
        listFields: <String>['song_list', 'songs', 'list', 'data'],
        requiredItemFields: <String>[
          'hash',
          'FileHash',
          'hash_320',
          'hash_flac',
        ],
        requiresCookie: true,
      ),
      ApiContract(
        path: '/user/playlist',
        name: 'user playlists',
        query: <String, String>{'page': '1', 'pagesize': '30'},
        listFields: <String>['info', 'playlists', 'list', 'data'],
        requiredItemFields: <String>[
          'list_create_gid',
          'global_collection_id',
          'listid',
        ],
        requiresCookie: true,
      ),
    ]);
  }
  return contracts;
}

/// Validates an already-decoded response without doing I/O.
///
/// This function is intentionally independent from [ApiDriftChecker] so that
/// response-shape tests can stay fully offline.
ApiCheckResult validateContractResponse(
  ApiContract contract,
  Object? response,
) {
  final details = <String>[];
  details.addAll(_validateEnvelope(response));

  final listMatch = _findList(response, contract.listFields);
  if (listMatch == null) {
    details.add(
      'missing list field at response root '
      '(expected one of: ${contract.listFields.join(', ')})',
    );
  } else if (listMatch.value == null) {
    details.add('${listMatch.path} expected a JSON array');
  } else {
    final items = listMatch.value ?? const <Object?>[];
    for (var index = 0; index < items.length; index++) {
      final item = items[index];
      if (item is! Map) {
        details.add('${listMatch.path}[$index] expected a JSON object');
        continue;
      }
      final itemMap = item.cast<Object?, Object?>();
      if (contract.requiredItemFields.isNotEmpty &&
          !_hasAnyNonEmptyField(itemMap, contract.requiredItemFields)) {
        details.add(
          '${listMatch.path}[$index] missing required identifier '
          '(one of: ${contract.requiredItemFields.join(', ')})',
        );
      }
      if (contract.itemValidator != null) {
        for (final detail in contract.itemValidator!(itemMap, index)) {
          final marker = 'item[$index]';
          final suffix = detail.startsWith(marker)
              ? detail.substring(marker.length)
              : '.$detail';
          details.add('${listMatch.path}[$index]$suffix');
        }
      }
    }
  }

  return ApiCheckResult(
    contract: contract,
    status: details.isEmpty ? ApiCheckStatus.pass : ApiCheckStatus.drift,
    details: List<String>.unmodifiable(details),
  );
}

/// Performs the HTTP requests for the configured contracts.
class ApiDriftChecker {
  ApiDriftChecker({
    required Uri baseUrl,
    http.Client? client,
    Duration timeout = const Duration(seconds: 10),
    String? cookie,
  }) : _baseUrl = _normalizeBaseUrl(baseUrl),
       _client = client ?? http.Client(),
       _ownsClient = client == null,
       _timeout = timeout,
       _cookie = cookie?.trim().isEmpty == true ? null : cookie?.trim();

  final Uri _baseUrl;
  final http.Client _client;
  final bool _ownsClient;
  final Duration _timeout;
  final String? _cookie;

  Uri get baseUrl => _baseUrl;
  String? get cookie => _cookie;
  List<ApiContract> get contracts => apiContracts(cookie: _cookie);

  Future<ApiCheckResult> check(ApiContract contract) async {
    final uri = _endpointUri(contract.path, contract.query);
    final headers = <String, String>{'Accept': 'application/json'};
    if (contract.requiresCookie && _cookie != null) {
      headers['Cookie'] = _cookie;
    }

    try {
      final response = await _client
          .get(uri, headers: headers)
          .timeout(_timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        return ApiCheckResult(
          contract: contract,
          status: ApiCheckStatus.error,
          details: <String>['HTTP status ${response.statusCode}'],
        );
      }

      final decoded = jsonDecode(response.body);
      return validateContractResponse(contract, decoded);
    } on TimeoutException {
      return ApiCheckResult(
        contract: contract,
        status: ApiCheckStatus.error,
        details: <String>['request timed out after ${_timeout.inSeconds}s'],
      );
    } on FormatException catch (error) {
      return ApiCheckResult(
        contract: contract,
        status: ApiCheckStatus.error,
        details: <String>['invalid JSON response: ${error.message}'],
      );
    } on Object catch (error) {
      return ApiCheckResult(
        contract: contract,
        status: ApiCheckStatus.error,
        details: <String>['request failed: $error'],
      );
    }
  }

  Future<List<ApiCheckResult>> checkAll() async {
    final results = <ApiCheckResult>[];
    for (final contract in contracts) {
      results.add(await check(contract));
    }
    return results;
  }

  void close() {
    if (_ownsClient) _client.close();
  }

  Uri _endpointUri(String path, Map<String, String> query) {
    final basePath = _baseUrl.path.endsWith('/')
        ? _baseUrl.path.substring(0, _baseUrl.path.length - 1)
        : _baseUrl.path;
    return _baseUrl.replace(
      path: '$basePath$path',
      queryParameters: query,
      fragment: '',
    );
  }
}

class _ListMatch {
  const _ListMatch(this.path, this.value);

  final String path;
  final List<Object?>? value;
}

class _ObjectNode {
  const _ObjectNode(this.path, this.value);

  final String path;
  final Map<Object?, Object?> value;
}

List<String> _validateEnvelope(Object? response) {
  final details = <String>[];
  for (final node in _responseObjectNodes(response)) {
    final map = node.value;
    final status = map['status'];
    if (status != null) {
      final parsed = _integerValue(status);
      if (parsed == null) {
        details.add(
          '${node.path}.status type changed: expected integer or integer '
          'string, got ${_typeName(status)}',
        );
      } else if (parsed != 1) {
        details.add('${node.path}.status expected 1, got $status');
      }
    }

    final code = map['code'];
    if (code != null) {
      final parsed = _integerValue(code);
      if (parsed == null) {
        details.add(
          '${node.path}.code type changed: expected integer or integer '
          'string, got ${_typeName(code)}',
        );
      } else if (parsed != 0 && parsed != 200) {
        details.add('${node.path}.code expected 0 or 200, got $code');
      }
    }

    for (final key in const <String>['error_code', 'errorCode', 'errcode']) {
      final value = map[key];
      if (value == null) continue;
      final parsed = _integerValue(value);
      if (parsed == null) {
        details.add(
          '${node.path}.$key type changed: expected integer or integer '
          'string, got ${_typeName(value)}',
        );
      } else if (parsed != 0) {
        details.add('${node.path}.$key expected 0, got $value');
      }
    }

    final success = map['success'];
    if (success != null) {
      if (success is! bool) {
        details.add(
          '${node.path}.success type changed: expected bool, '
          'got ${_typeName(success)}',
        );
      } else if (!success) {
        details.add('${node.path}.success expected true, got false');
      }
    }
  }
  return details;
}

Iterable<_ObjectNode> _responseObjectNodes(Object? response) sync* {
  final seen = <Map<Object?, Object?>>{};
  final pending = <_ObjectNode>[];
  if (response is Map) {
    pending.add(_ObjectNode('response', response.cast<Object?, Object?>()));
  }
  while (pending.isNotEmpty) {
    final node = pending.removeAt(0);
    if (!seen.add(node.value)) continue;
    yield node;
    final data = node.value['data'];
    if (data is Map) {
      pending.add(
        _ObjectNode('${node.path}.data', data.cast<Object?, Object?>()),
      );
    }
    final result = node.value['result'];
    if (result is Map) {
      pending.add(
        _ObjectNode('${node.path}.result', result.cast<Object?, Object?>()),
      );
    }
  }
}

_ListMatch? _findList(Object? response, List<String> fields) {
  if (response is List) {
    return _ListMatch('response', response.cast<Object?>());
  }

  final mismatches = <_ListMatch>[];
  for (final node in _responseObjectNodes(response)) {
    for (final field in fields) {
      if (!node.value.containsKey(field)) continue;
      final value = node.value[field];
      if (value is List) {
        return _ListMatch('${node.path}.$field', value.cast<Object?>());
      }
      if (field == 'data' && value is Map) {
        continue;
      }
      mismatches.add(_ListMatch('${node.path}.$field', null));
    }
  }
  return mismatches.isEmpty ? null : mismatches.first;
}

bool _hasAnyNonEmptyField(Map<Object?, Object?> item, List<String> fields) {
  return fields.any((field) => _isNonEmptyScalar(item[field]));
}

List<String> _validateHotItem(Object? item, int index) {
  if (item is! Map) {
    return <String>['item[$index] expected a JSON object'];
  }
  final map = item.cast<Object?, Object?>();
  final keywords = map['keywords'];
  if (keywords != null) {
    if (keywords is! List) {
      return <String>['item[$index].keywords expected a JSON array'];
    }
    final details = <String>[];
    for (var keywordIndex = 0; keywordIndex < keywords.length; keywordIndex++) {
      final keyword = keywords[keywordIndex];
      if (keyword is! Map) {
        details.add(
          'item[$index].keywords[$keywordIndex] '
          'expected a JSON object',
        );
        continue;
      }
      if (!_hasAnyNonEmptyField(
        keyword.cast<Object?, Object?>(),
        const <String>['keyword', 'word', 'name'],
      )) {
        details.add(
          'item[$index].keywords[$keywordIndex] '
          'missing keyword field',
        );
      }
    }
    return details;
  }
  if (!_hasAnyNonEmptyField(map, const <String>['keyword', 'word', 'name'])) {
    return <String>['item[$index] missing keyword field'];
  }
  return const <String>[];
}

int? _integerValue(Object? value) {
  if (value is int) return value;
  if (value is String) return int.tryParse(value.trim());
  return null;
}

bool _isNonEmptyScalar(Object? value) {
  if (value is String) return value.trim().isNotEmpty;
  if (value is int) return value != 0;
  if (value is num) return value != 0;
  return false;
}

String _typeName(Object value) => value.runtimeType.toString();

Uri _normalizeBaseUrl(Uri value) {
  if (!value.hasScheme || value.host.isEmpty) {
    throw FormatException('base URL must include an HTTP(S) scheme and host');
  }
  if (value.scheme != 'http' && value.scheme != 'https') {
    throw FormatException('base URL scheme must be http or https');
  }
  return value;
}

void _printResult(ApiCheckResult result) {
  stdout.writeln(
    '${result.status.label} ${result.contract.path} '
    '(${result.contract.name})',
  );
  for (final detail in result.details) {
    stdout.writeln('  - $detail');
  }
}

void _printUsage() {
  stdout.writeln(
    'Usage: dart run tool/check_api_drift.dart '
    '[--base-url https://music.api.hoilai.cn] [--timeout 10] '
    '[--cookie <cookie>]',
  );
}

Future<void> main(List<String> args) async {
  String? baseUrlArgument;
  String? cookieArgument;
  var timeoutSeconds = 10;

  try {
    for (var index = 0; index < args.length; index++) {
      switch (args[index]) {
        case '--help':
        case '-h':
          _printUsage();
          return;
        case '--base-url':
          if (index + 1 >= args.length) {
            throw const FormatException('--base-url requires a value');
          }
          baseUrlArgument = args[++index];
        case '--timeout':
          if (index + 1 >= args.length) {
            throw const FormatException('--timeout requires a value');
          }
          timeoutSeconds = int.tryParse(args[++index]) ?? 0;
          if (timeoutSeconds <= 0) {
            throw const FormatException('--timeout must be a positive integer');
          }
        case '--cookie':
          if (index + 1 >= args.length) {
            throw const FormatException('--cookie requires a value');
          }
          cookieArgument = args[++index];
        default:
          throw FormatException('unknown option: ${args[index]}');
      }
    }

    final environment = Platform.environment;
    final baseUrl = Uri.parse(
      (baseUrlArgument ??
              environment['KA_MUSIC_API_BASE_URL'] ??
              _defaultBaseUrl)
          .trim(),
    );
    final cookie = cookieArgument ?? environment['KA_MUSIC_API_COOKIE'];
    final checker = ApiDriftChecker(
      baseUrl: baseUrl,
      timeout: Duration(seconds: timeoutSeconds),
      cookie: cookie,
    );
    try {
      final results = await checker.checkAll();
      for (final result in results) {
        _printResult(result);
      }
      final passCount = results
          .where((result) => result.status == ApiCheckStatus.pass)
          .length;
      final failedCount = results.length - passCount;
      stdout.writeln('Summary: $passCount PASS, $failedCount failed');
      exitCode = failedCount == 0 ? 0 : 1;
    } finally {
      checker.close();
    }
  } on FormatException catch (error) {
    stderr.writeln('ERROR ${error.message}');
    _printUsage();
    exitCode = 2;
  } on Object catch (error) {
    stderr.writeln('ERROR $error');
    exitCode = 1;
  }
}
