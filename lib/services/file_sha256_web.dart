/// 浏览器无本机路径。不能为不可读文件签发删除或离线播放凭据。
Future<String> fileSha256(String path, {Duration? idleTimeout}) =>
    Future.error(UnsupportedError('浏览器无法读取本机文件路径'));
