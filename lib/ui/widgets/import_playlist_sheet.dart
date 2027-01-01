import 'dart:async';

import 'package:flutter/material.dart';

import '../../controllers/auth_controller.dart';
import '../../models/music_models.dart';
import '../../services/music_api.dart';
import '../../services/playlist_import_service.dart';
import '../design_tokens.dart';
import 'app_section.dart';
import 'playlist_feedback.dart';
import 'toast.dart';

Future<void> showImportPlaylistSheet({
  required BuildContext context,
  required MusicApi api,
  required AuthController auth,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  showDragHandle: true,
  backgroundColor: Theme.of(context).colorScheme.surface,
  builder: (_) => ImportPlaylistSheet(api: api, auth: auth),
);

class ImportPlaylistSheet extends StatefulWidget {
  const ImportPlaylistSheet({super.key, required this.api, required this.auth});
  final MusicApi api;
  final AuthController auth;

  @override
  State<ImportPlaylistSheet> createState() => _ImportPlaylistSheetState();
}

enum _ImportStep { input, parsing, parsed, importing, complete }

class _ImportPlaylistSheetState extends State<ImportPlaylistSheet> {
  static const _newPlaylist = '__new__';
  final _controller = TextEditingController();
  final _nameController = TextEditingController();
  _ImportStep _step = _ImportStep.input;
  ExternalPlaylistParseResult? _result;
  String? _error;
  ({int account, String listId})? _selection;
  bool _cancelRequested = false;
  Completer<void>? _cancelCompleter;
  PlaylistImportProgress _progress = const PlaylistImportProgress();

  List<PlaylistSummary> get _targetPlaylists {
    final seenIds = <String>{};
    return widget.auth.playlists
        .where(
          (p) =>
              p.isCreatedPlaylist &&
              p.listId?.isNotEmpty == true &&
              seenIds.add(p.listId!),
        )
        .toList();
  }

  bool get _busy => _step == _ImportStep.importing;
  bool get _stopped => _cancelRequested;

  void _cancelBatch() {
    _cancelRequested = true;
    final completer = _cancelCompleter;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _requestCancel() {
    if (!_cancelRequested) setState(_cancelBatch);
  }

  @override
  void initState() {
    super.initState();
    widget.auth.addListener(_onAuthChanged);
  }

  void _onAuthChanged() {
    final auth = widget.auth;
    final selection = _selection;
    if (selection == null && _result == null) {
      // 切号通知先于新账号的歌单摘要，摘要到达后更新可选目标。
      if (_step == _ImportStep.parsed) setState(() {});
      return;
    }
    if (selection == null) return;
    if (selection.account == auth.accountGeneration && auth.isLoggedIn) return;
    final importing = _busy;
    if (importing) {
      // 停止本面板的等待，已发 POST 仍由原批次收尾。
      _cancelBatch();
      _cancelCompleter = null;
    }
    setState(() {
      _selection = null;
      _result = null;
      _controller.clear();
      _nameController.clear();
      _progress = const PlaylistImportProgress();
      _step = _ImportStep.input;
      _error = importing ? '登录状态已变化，导入已停止，请核对原歌单' : '登录状态已变化，请重新粘贴歌单';
    });
  }

  @override
  void dispose() {
    widget.auth.removeListener(_onAuthChanged);
    _cancelBatch();
    _controller.dispose();
    _nameController.dispose();
    super.dispose();
  }

  Future<void> _parse() async {
    final text = _controller.text.trim();
    if (text.isEmpty) {
      Toast.info('请先粘贴 QQ 音乐 / 网易云歌单分享链接');
      return;
    }
    FocusScope.of(context).unfocus();
    final account = widget.auth.accountGeneration;
    setState(() {
      _step = _ImportStep.parsing;
      _error = null;
    });
    try {
      final result = await widget.api
          .parseExternalPlaylist(text)
          .timeout(const Duration(minutes: 2));
      if (!mounted) return;
      if (account != widget.auth.accountGeneration) {
        setState(() {
          _step = _ImportStep.input;
          _error = '登录状态已变化，请重新粘贴歌单';
        });
        return;
      }
      if (result.importTracks.isEmpty) {
        throw const FormatException('歌单为空或不可见，请确认歌单已公开');
      }
      setState(() {
        _result = result;
        _nameController.text = result.playlistName;
        _selection = (
          account: widget.auth.accountGeneration,
          listId: _newPlaylist,
        );
        _step = _ImportStep.parsed;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _step = _ImportStep.input;
        _error = '解析失败：$e';
      });
    }
  }

  Future<void> _import() async {
    final selection = _selection;
    if (_busy || selection == null) return;
    final result = _result;
    if (result == null) return;
    final auth = widget.auth;
    if (selection.account != auth.accountGeneration) {
      _onAuthChanged();
      return;
    }
    if (!auth.isLoggedIn) {
      setState(() => _error = '请先登录 KA Music 的酷狗账号，再导入歌单');
      return;
    }
    if (selection.listId == _newPlaylist &&
        _nameController.text.trim().isEmpty) {
      setState(() => _error = '请输入新歌单名称');
      return;
    }
    final cancelCompleter = Completer<void>();
    final account = selection.account;
    bool accountChanged() =>
        auth.accountGeneration != account || !auth.isLoggedIn;
    _cancelCompleter = cancelCompleter;
    setState(() {
      _step = _ImportStep.importing;
      _error = null;
      _cancelRequested = false;
      _progress = const PlaylistImportProgress();
    });
    PlaylistSummary? target;
    try {
      await Future.any([auth.preparePlaylistImport(), cancelCompleter.future]);
      if (!mounted) return;
      if (accountChanged()) throw StateError('登录状态已变化，请重新导入');
      if (_cancelRequested) {
        setState(() => _step = _ImportStep.complete);
        return;
      }
      if (selection.listId == _newPlaylist) {
        final previousIds = _targetPlaylists.map((p) => p.listId).toSet();
        final name = _nameController.text.trim();
        final creation = await auth.createPlaylistWithResult(name);
        final createdId = creation.createdId;
        if (!mounted) return;
        if (accountChanged()) throw StateError('登录状态已变化，请重新导入');
        if (creation.error != null || creation.refreshFailed) {
          setState(() {
            _step = _ImportStep.parsed;
            _error = creation.error ?? '歌单已创建，但歌单刷新失败。请在「我的」下拉刷新后选择已有歌单导入。';
          });
          return;
        }
        final matches = _targetPlaylists.where(
          (playlist) =>
              !previousIds.contains(playlist.listId) &&
              (createdId != null
                  ? playlist.listId == createdId
                  : playlist.title.trim() == name),
        );
        target = matches.singleOrNull;
        if (target != null) {
          _selection = (account: account, listId: target.listId!);
        }
      } else {
        for (final playlist in _targetPlaylists) {
          if (playlist.listId == selection.listId) target = playlist;
        }
      }
      if (_cancelRequested) {
        if (target != null) {
          try {
            await widget.auth
                .refreshImportedPlaylist(target)
                .timeout(const Duration(seconds: 15));
          } catch (_) {}
        }
        if (mounted && !accountChanged()) {
          setState(() => _step = _ImportStep.complete);
        }
        return;
      }
      if (target == null) {
        setState(() {
          _step = _ImportStep.parsed;
          _error = selection.listId == _newPlaylist
              ? '歌单已创建，但无法确认目标。请刷新「我的」后选择已有歌单导入。'
              : '未找到目标歌单，请刷新后重新选择';
        });
        return;
      }
      final service = auth.beginPlaylistImport();
      final existingFuture = widget.api
          .playlistSongs(target.id, fetchAll: true)
          .timeout(const Duration(seconds: 30));
      final cancelSentinel = Object();
      final Object? existingResult;
      try {
        existingResult = await Future.any<Object?>([
          existingFuture,
          cancelCompleter.future.then<Object?>((_) => cancelSentinel),
        ]);
      } catch (error) {
        if (!mounted) return;
        if (accountChanged()) throw StateError('登录状态已变化，请重新导入');
        final reason = playlistReadMessage(error);
        setState(() {
          _step = _ImportStep.parsed;
          _error = reason.startsWith('歌单')
              ? '导入出错：目标$reason'
              : '导入出错：目标歌单读取失败，请重试';
        });
        return;
      }
      if (identical(existingResult, cancelSentinel) || _cancelRequested) {
        unawaited(existingFuture.then<void>((_) {}, onError: (_) {}));
        if (mounted && !accountChanged()) {
          setState(() => _step = _ImportStep.complete);
        }
        return;
      }
      final existing = existingResult as List<Song>;
      if (accountChanged()) throw StateError('登录状态已变化，请重新导入');
      final progress = await service.import(
        listId: target.listId!,
        tracks: result.importTracks,
        existingHashes: existing.map((song) => song.hash).toSet(),
        shouldCancel: () => !mounted || _cancelRequested || accountChanged(),
        cancelSignal: cancelCompleter.future,
        onProgress: (progress) {
          if (mounted && !accountChanged()) {
            setState(() => _progress = progress);
          }
        },
      );
      if (accountChanged()) return;
      LibraryRefreshIssue? issue;
      try {
        issue = await auth
            .refreshImportedPlaylist(target)
            .timeout(const Duration(seconds: 15));
      } catch (_) {
        issue = LibraryRefreshIssue.playlists;
      }
      if (!mounted || accountChanged()) return;
      setState(() {
        if (issue != null) _error = '${issue.message}。请在「我的」下拉刷新';
        _progress = progress;
        _step = _ImportStep.complete;
      });
    } catch (e) {
      if (!mounted || !identical(_cancelCompleter, cancelCompleter)) return;
      setState(() {
        _step = _ImportStep.parsed;
        _error = e is StateError ? e.message : '导入出错：$e';
      });
    } finally {
      if (identical(_cancelCompleter, cancelCompleter)) {
        // 退出登录清理缓存期间，回执可能先于控制器的变更通知到达。
        if (mounted && accountChanged()) _onAuthChanged();
        _cancelCompleter = null;
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final result = _result;
    final tracks = result?.importTracks ?? const <ExternalPlaylistTrack>[];
    final targets = _targetPlaylists;
    final account = widget.auth.accountGeneration;
    final selectedId = _selection?.listId;
    final effectiveSelectedId =
        selectedId == null || targets.any((p) => p.listId == selectedId)
        ? selectedId
        : _newPlaylist;
    return PopScope(
      canPop: true,
      child: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(
            20,
            0,
            20,
            20 + MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: .10),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      Icons.playlist_add_rounded,
                      size: 21,
                      color: colors.primary,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '导入歌单',
                          style: Theme.of(context).textTheme.titleLarge,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '在 QQ 音乐或网易云分享歌单，复制链接粘贴到这里。QQ 歌单需设为公开。',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(
                                color: colors.onSurfaceVariant,
                                height: 1.4,
                              ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              if (_step == _ImportStep.input ||
                  _step == _ImportStep.parsing) ...[
                const AppSectionHeader(title: '分享链接'),
                const SizedBox(height: 10),
                TextField(
                  controller: _controller,
                  enabled: _step != _ImportStep.parsing,
                  maxLines: 4,
                  minLines: 3,
                  decoration: const InputDecoration(
                    hintText: '粘贴歌单分享链接或整段分享文本',
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.all(
                        Radius.circular(AppRadius.lg),
                      ),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton.icon(
                  onPressed: _step == _ImportStep.parsing ? null : _parse,
                  icon: const Icon(Icons.link_rounded),
                  label: Text(_step == _ImportStep.parsing ? '解析中…' : '解析歌单'),
                ),
              ] else if (result != null) ...[
                AppPanel(
                  padding: const EdgeInsets.all(14),
                  borderRadius: AppRadius.lg,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        result.playlistName,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '${tracks.length} 首歌曲 · ${result.sourcePlatform}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if ((result.totalSongCount ?? tracks.length) >
                          tracks.length) ...[
                        const SizedBox(height: 6),
                        Text(
                          '原歌单共 ${result.totalSongCount} 首，其中部分歌曲不可读取。',
                          style: TextStyle(color: colors.error),
                        ),
                      ],
                      if (result.skippedCount > 0) ...[
                        const SizedBox(height: 4),
                        Text(
                          '已跳过 ${result.skippedCount} 首无标题歌曲。',
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colors.onSurfaceVariant),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  '按歌名、歌手和时长匹配曲库，跳过目标歌单中已有歌曲；未匹配项会列出。',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 14),
                if (_step == _ImportStep.parsed) ...[
                  DropdownButtonFormField<String>(
                    key: ValueKey(
                      '${account}_${effectiveSelectedId}_${targets.map((p) => p.listId).join(',')}',
                    ),
                    initialValue: effectiveSelectedId,
                    hint: const Text('请选择目标歌单'),
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '导入到'),
                    items: [
                      const DropdownMenuItem(
                        value: _newPlaylist,
                        child: Text('新建歌单'),
                      ),
                      for (final playlist in targets)
                        DropdownMenuItem(
                          value: playlist.listId,
                          child: Text(playlist.title),
                        ),
                    ],
                    onChanged: (id) {
                      if (id == null ||
                          widget.auth.accountGeneration != account) {
                        return;
                      }
                      setState(() {
                        if (_selection == null) _error = null;
                        _selection = (account: account, listId: id);
                      });
                    },
                  ),
                  if (effectiveSelectedId == _newPlaylist) ...[
                    const SizedBox(height: 8),
                    TextField(
                      controller: _nameController,
                      decoration: const InputDecoration(labelText: '新歌单名称'),
                    ),
                  ],
                  const SizedBox(height: 16),
                  FilledButton.icon(
                    onPressed: _selection == null ? null : _import,
                    icon: const Icon(Icons.playlist_add_rounded),
                    label: const Text('开始导入'),
                  ),
                  TextButton(
                    onPressed: () => setState(() {
                      _step = _ImportStep.input;
                      _selection = null;
                      _error = null;
                    }),
                    child: const Text('更换分享链接'),
                  ),
                ],
                if (_busy || _step == _ImportStep.complete) ...[
                  if (_busy)
                    LinearProgressIndicator(
                      value: tracks.isEmpty
                          ? null
                          : _progress.processed / tracks.length,
                    ),
                  const SizedBox(height: 8),
                  Text(
                    '${_busy ? '正在导入' : (_stopped ? '已停止' : '导入完成')}：'
                    '${_progress.processed}/${tracks.length} 首',
                  ),
                  Text(
                    '新增 ${_progress.added} · 已存在 ${_progress.duplicates} · '
                    '未匹配 ${_progress.unmatched.length} · '
                    '失败 ${_progress.failed.length}'
                    '${_progress.unconfirmed.isNotEmpty ? ' · 待确认 ${_progress.unconfirmed.length}' : ''}',
                  ),
                  if (_busy && _cancelRequested)
                    const Text('可以先关闭，当前请求结束后会停止。'),
                  if (_busy)
                    TextButton(
                      onPressed: _cancelRequested ? null : _requestCancel,
                      child: Text(_cancelRequested ? '当前请求结束后停止…' : '停止导入'),
                    ),
                  if (_step == _ImportStep.complete) ...[
                    if (_progress.unmatched.isNotEmpty)
                      ExpansionTile(
                        title: const Text('未匹配的歌曲'),
                        children: [
                          SelectableText(_progress.unmatched.join('\n')),
                        ],
                      ),
                    if (_progress.unconfirmed.isNotEmpty)
                      ExpansionTile(
                        title: const Text('结果待确认的歌曲（请核对歌单后再重试）'),
                        children: [
                          SelectableText(_progress.unconfirmed.join('\n')),
                        ],
                      ),
                    if (_progress.failures.isNotEmpty ||
                        _progress.failed.isNotEmpty)
                      ExpansionTile(
                        title: const Text('请求失败的歌曲（可重新导入）'),
                        children: [
                          SelectableText(
                            (_progress.failures.isNotEmpty
                                    ? _progress.failures.map(
                                        (f) => f.displayText,
                                      )
                                    : _progress.failed)
                                .join('\n'),
                          ),
                        ],
                      ),
                    if (_progress.failed.isNotEmpty ||
                        _progress.unconfirmed.isNotEmpty ||
                        _stopped)
                      TextButton(
                        onPressed: _import,
                        child: const Text('重新导入（跳过已有歌曲）'),
                      ),
                    FilledButton(
                      onPressed: () => Navigator.of(context).pop(),
                      child: const Text('完成'),
                    ),
                  ],
                ],
              ],
              if (_error case final message?) ...[
                const SizedBox(height: 10),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colors.error.withValues(alpha: .08),
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    border: Border.all(
                      color: colors.error.withValues(alpha: .22),
                    ),
                  ),
                  child: Text(
                    message,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colors.error,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
