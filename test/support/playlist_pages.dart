// 同为 201 行。旧版 A、1..199、B，新版 B、1..199、C。
// 只拼页会得到看似完整的 A、1..199、C。
List<String> playlistOrder(int version, [int count = 201]) => [
  if (count > 0) version == 11 ? 'A' : 'B',
  for (var i = 1; i < count - 1; i++) 'track-$i',
  if (count > 1) version == 11 ? 'B' : 'C',
];

Map<String, dynamic> playlistPage(
  Uri uri, {
  int version = 12,
  int count = 201,
  bool everyPage = false,
}) {
  final page = int.parse(uri.queryParameters['page']!);
  final size = int.parse(uri.queryParameters['pagesize']!);
  final start = (page - 1) * size;
  return {
    'count': count,
    if (page == 1 || everyPage) 'list_info': {'list_ver': version},
    if (size != 1) ...{
      'begin_idx': start,
      'songs': [
        for (final key in playlistOrder(version, count).skip(start).take(size))
          {'fileid': 'file-$key', 'hash': key, 'name': '曲目$key'},
      ],
    },
  };
}
