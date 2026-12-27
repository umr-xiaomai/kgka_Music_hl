import '../../controllers/auth_controller.dart';
import '../../core/api_client.dart';
import 'toast.dart';

String playlistReadMessage(Object error) {
  if (error is ApiException && error.statusCode == null) return error.message;
  return '歌单读取失败，请重试';
}

extension LibraryRefreshMessage on LibraryRefreshIssue {
  String get message => switch (this) {
    LibraryRefreshIssue.playlists => '歌单刷新失败',
    LibraryRefreshIssue.likes => '喜欢未能同步，红心仍显示上次的状态',
  };
}

void showPlaylistWriteFeedback(PlaylistWriteResult result, String success) {
  if (result.error case final error?) {
    Toast.error(error);
  } else if (result.refreshFailed) {
    Toast.info(
      '$success，但歌单刷新失败。请在「我的」下拉刷新',
      duration: const Duration(seconds: 4),
    );
  } else {
    Toast.success(success);
  }
}
