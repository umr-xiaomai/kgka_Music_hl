import '../models/music_models.dart';

/// 评论页签的类型。
///
/// - [hot]：按热度/点赞数
/// - [newest]：按时间倒序（酷狗支持）
/// - [all]：平台默认排序（网易云的普通评论列表，接口不提供排序参数）
enum CommentKind { hot, newest, all }

/// 一个页签的定义（类型 + 显示文案）。
class CommentTab {
  const CommentTab(this.kind, this.label);

  final CommentKind kind;
  final String label;
}

/// 一条评论（酷狗 / 网易云共用）。
class CommentItem {
  const CommentItem({
    required this.id,
    required this.content,
    this.userName,
    this.avatar,
    this.likedCount,
    this.replyCount,
    this.time,
    this.location,
    this.levelLabel,
    this.images = const [],
    this.firstReply,
    this.childrenId,
  });

  /// 评论 id（酷狗楼层回复时作为 `tid`）。
  final String id;

  /// 评论正文，已做过表情 / `[at=xxx]` / HTML 实体处理。
  final String content;

  final String? userName;
  final String? avatar;

  /// 点赞数。
  final int? likedCount;

  /// 该评论下的回复总数。
  final int? replyCount;

  /// 发表时间，统一为 `yyyy-MM-dd HH:mm:ss`。
  final String? time;

  /// IP 属地。
  final String? location;

  /// 用户等级标签，如酷狗的 `LV.8`。
  final String? levelLabel;

  /// 评论配图。
  final List<String> images;

  /// 列表自带的第一条楼层回复 / 被引用的原评论。
  final CommentItem? firstReply;

  /// 楼层回复接口需要的额外 id（酷狗 `special_child_id`；网易云为空）。
  final String? childrenId;

  /// 是否还能展开更多回复（只有酷狗提供楼层回复接口）。
  bool get canLoadMoreReplies {
    final children = childrenId;
    if (children == null || children.isEmpty) return false;
    return (replyCount ?? 0) > (firstReply == null ? 0 : 1);
  }
}

/// 一页评论。
class CommentPageData {
  const CommentPageData({
    required this.comments,
    required this.total,
    required this.page,
    required this.pageSize,
  });

  final List<CommentItem> comments;
  final int total;
  final int page;
  final int pageSize;

  int get maxPage {
    if (pageSize <= 0 || total <= 0) return 1;
    return (total + pageSize - 1) ~/ pageSize;
  }
}

/// 评论请求异常。
class CommentException implements Exception {
  CommentException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// 评论目标的类型。
enum CommentSubjectKind { song, playlist, album }

/// 评论目标：歌曲（酷狗 / 网易云直连）、歌单或专辑（站内后端）。
///
/// 歌曲评论沿用各平台直连服务（热门 / 最新页签、楼层回复）；歌单与专辑只有
/// 站内后端的普通评论列表，由 `BackendCommentService` 实现。
class CommentSubject {
  CommentSubject.song(Song song)
    : kind = CommentSubjectKind.song,
      song = song,
      id = '',
      title = song.title,
      subtitle = null;

  const CommentSubject.playlist({
    required this.id,
    required this.title,
    this.subtitle,
  }) : kind = CommentSubjectKind.playlist,
       song = null;

  const CommentSubject.album({
    required this.id,
    required this.title,
    this.subtitle,
  }) : kind = CommentSubjectKind.album,
       song = null;

  final CommentSubjectKind kind;

  /// 歌单的 global collection id / 专辑 id；歌曲目标为空。
  final String id;

  /// 页面标题：歌曲名 / 歌单名 / 专辑名。
  final String title;

  /// 副标题（创建者等）；歌曲目标为空。
  final String? subtitle;

  /// 歌曲目标携带的歌曲；歌单 / 专辑为空。
  final Song? song;

  bool get isSong => kind == CommentSubjectKind.song;
  bool get isPlaylist => kind == CommentSubjectKind.playlist;
  bool get isAlbum => kind == CommentSubjectKind.album;

  /// 是否能查看评论：歌曲看来源与平台 id，歌单 / 专辑只需要 id 非空。
  bool get supported {
    if (!isSong) return id.trim().isNotEmpty;
    final song = this.song;
    if (song == null) return false;
    return switch (song.source) {
      SongSource.kugou => song.hash.isNotEmpty,
      SongSource.netease => (song.albumAudioId ?? song.id).isNotEmpty,
      SongSource.local => false,
    };
  }
}

/// 评论数据源接口：酷狗 / 网易云 / 站内后端各实现一份，评论页只依赖这个接口。
abstract class MusicCommentService {
  /// 页签定义（酷狗：热门 / 最新；网易云：热门 / 全部；后端：单一页签）。
  List<CommentTab> get tabs;

  /// 拉取评论列表。
  Future<CommentPageData> fetchComments({
    required CommentSubject subject,
    required CommentKind kind,
    required int page,
    required int pageSize,
  });

  /// 拉取某条评论的楼层回复；平台不支持时返回空列表。
  Future<List<CommentItem>> fetchReplies({
    required CommentSubject subject,
    required CommentItem comment,
    required int page,
    required int pageSize,
  });

  void dispose();
}

final _htmlEntityPattern = RegExp(r'&(#[xX]?[0-9a-fA-F]+|[a-zA-Z]+);');

/// 解码评论正文里的 HTML 实体（`&amp;`、`&#65;`、`&#x41;`）。
///
/// 越界码点（含代理区）保持原样，不能抛 `RangeError`。
String decodeCommentEntities(String input) {
  if (!input.contains('&')) return input;
  return input.replaceAllMapped(_htmlEntityPattern, (match) {
    final entity = match.group(1) ?? '';
    switch (entity) {
      case 'quot':
        return '"';
      case 'amp':
        return '&';
      case 'lt':
        return '<';
      case 'gt':
        return '>';
      case 'apos':
        return "'";
      case 'nbsp':
        return ' ';
    }
    if (entity.startsWith('#x') || entity.startsWith('#X')) {
      final code = int.tryParse(entity.substring(2), radix: 16);
      if (code != null && _isValidCodePoint(code)) {
        return String.fromCharCode(code);
      }
    }
    if (entity.startsWith('#')) {
      final code = int.tryParse(entity.substring(1));
      if (code != null && _isValidCodePoint(code)) {
        return String.fromCharCode(code);
      }
    }
    return match.group(0) ?? '';
  });
}

bool _isValidCodePoint(int code) =>
    code >= 0 && code <= 0x10FFFF && (code < 0xD800 || code > 0xDFFF);
