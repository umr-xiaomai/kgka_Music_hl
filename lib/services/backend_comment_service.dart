import 'dart:async';

import '../core/api_client.dart';
import '../models/music_models.dart';
import 'comment_models.dart';
import 'music_api.dart';

/// 站内后端评论数据源（歌单 / 专辑）。
///
/// - 歌单：`/comment/playlist?id=<global collection id>`
/// - 专辑：`/comment/album?id=<专辑 id>`
///
/// 两者都走当前会话并只返回一页普通评论（按后端默认排序），没有楼层回复接口，
/// 因此 [tabs] 只有一个页签、`childrenId` 始终为空。
class BackendCommentService implements MusicCommentService {
  BackendCommentService({required MusicApi api}) : _api = api;

  final MusicApi _api;

  @override
  List<CommentTab> get tabs => const [CommentTab(CommentKind.all, '全部')];

  @override
  Future<CommentPageData> fetchComments({
    required CommentSubject subject,
    required CommentKind kind,
    required int page,
    required int pageSize,
  }) async {
    final id = subject.id.trim();
    if (id.isEmpty) {
      throw CommentException(
        subject.isAlbum ? '缺少专辑 id，无法加载评论' : '缺少歌单 id，无法加载评论',
      );
    }

    final MusicCommentResponse response;
    try {
      response = subject.isAlbum
          ? await _api.albumComments(id, page: page, pageSize: pageSize)
          : await _api.playlistComments(id, page: page, pageSize: pageSize);
    } catch (error) {
      throw _toCommentException(error);
    }

    final raw = response.list;
    // 没有评论数组时，只有后端明确给出 0 条才算空评论，其余按结构异常处理，
    // 否则接口改版会静默显示成「还没有评论」。
    if (raw == null && response.count != 0) {
      throw CommentException('评论列表格式异常');
    }

    return CommentPageData(
      comments: (raw ?? const <MusicCommentItem>[])
          .map(_toCommentItem)
          .toList(growable: false),
      total: response.count ?? 0,
      page: response.currentPage ?? page,
      pageSize: pageSize,
    );
  }

  /// 后端没有楼层回复接口，回复数只体现在评论自身。
  @override
  Future<List<CommentItem>> fetchReplies({
    required CommentSubject subject,
    required CommentItem comment,
    required int page,
    required int pageSize,
  }) async => const [];

  /// [MusicApi] 与它持有的 HTTP client 由页面共享，这里不能关闭。
  @override
  void dispose() {}

  // ===== 内部实现 =====

  CommentItem _toCommentItem(MusicCommentItem item) {
    return CommentItem(
      id: item.id > 0 ? '${item.id}' : '',
      content: decodeCommentEntities(item.content ?? ''),
      userName: item.userName,
      avatar: item.userPic,
      likedCount: item.like?.count ?? item.like?.likenum,
      replyCount: item.replyNum,
      time: item.addtime,
      location: item.location,
      images: _imageUrls(item.images),
      // 没有楼层回复接口，childrenId 留空，避免评论区去请求不存在的回复。
      childrenId: null,
    );
  }

  /// 只保留能直接加载的 http(s) 图片地址。
  List<String> _imageUrls(List<CommentImage>? images) {
    if (images == null || images.isEmpty) return const [];
    final urls = <String>[];
    for (final image in images) {
      final url = image.url?.trim();
      if (url == null || url.isEmpty) continue;
      final uri = Uri.tryParse(url);
      if (uri == null) continue;
      if (uri.scheme != 'http' && uri.scheme != 'https') continue;
      urls.add(url);
    }
    return urls;
  }

  CommentException _toCommentException(Object error) {
    if (error is CommentException) return error;
    if (error is TimeoutException) return CommentException('请求超时，请稍后重试');
    if (error is ApiException) {
      final status = error.statusCode;
      if (status != null && (status < 200 || status >= 300)) {
        return CommentException('请求失败（HTTP $status）');
      }
      final message = error.message.trim();
      return CommentException(message.isEmpty ? '获取评论失败' : message);
    }
    return CommentException('网络请求失败：$error');
  }
}
