import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/comment_models.dart';
import 'package:kgka_music_hl/ui/pages/comment_page.dart';

class _FakeCommentService implements MusicCommentService {
  @override
  List<CommentTab> get tabs => const [
    CommentTab(CommentKind.hot, '热门'),
    CommentTab(CommentKind.newest, '最新'),
  ];

  @override
  Future<CommentPageData> fetchComments({
    required CommentSubject subject,
    required CommentKind kind,
    required int page,
    required int pageSize,
  }) async => CommentPageData(
    comments: const [CommentItem(id: 'c1', content: '评论正文')],
    total: 1,
    page: 1,
    pageSize: pageSize,
  );

  @override
  Future<List<CommentItem>> fetchReplies({
    required CommentSubject subject,
    required CommentItem comment,
    required int page,
    required int pageSize,
  }) async => const [];

  @override
  void dispose() {}
}

Future<void> _pump(WidgetTester tester, CommentSubject subject) async {
  await tester.pumpWidget(
    MaterialApp(
      home: CommentPage(
        subject: subject,
        serviceOverride: _FakeCommentService(),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('歌曲评论页页头显示歌曲名与歌手，顶部固定为歌曲评论', (tester) async {
    const song = Song(
      id: '1',
      title: '只有你',
      artist: '许嵩',
      hash: 'H1',
      source: SongSource.kugou,
    );

    await _pump(tester, CommentSubject.song(song));

    expect(find.text('歌曲评论'), findsOneWidget);
    expect(find.text('只有你'), findsOneWidget);
    expect(find.text('许嵩'), findsOneWidget);
    expect(find.text('评论正文'), findsOneWidget);
    // 不再显示「听友评论」小标题、旧的「评论」大标题与平台后缀。
    expect(find.text('听友评论'), findsNothing);
    expect(find.text('评论'), findsNothing);
    expect(find.text('许嵩 · 酷狗'), findsNothing);
    expect(find.textContaining('酷狗'), findsNothing);
  });

  testWidgets('歌单评论页顶部固定为歌单评论，页头显示歌单名与创建者', (tester) async {
    await _pump(
      tester,
      const CommentSubject.playlist(
        id: 'collection_3_1_2_0',
        title: '学习歌单',
        subtitle: '酷乐推荐',
      ),
    );

    expect(find.text('歌单评论'), findsOneWidget);
    expect(find.text('学习歌单'), findsOneWidget);
    expect(find.text('酷乐推荐'), findsOneWidget);
    expect(find.text('听友评论'), findsNothing);
    expect(find.textContaining('酷狗'), findsNothing);
  });

  testWidgets('专辑评论页顶部固定为专辑评论，没有副标题时不显示酷狗占位', (tester) async {
    await _pump(
      tester,
      const CommentSubject.album(id: 'al_1', title: '范特西'),
    );

    expect(find.text('专辑评论'), findsOneWidget);
    expect(find.text('范特西'), findsOneWidget);
    expect(find.text('听友评论'), findsNothing);
    expect(find.textContaining('酷狗'), findsNothing);
  });
}
