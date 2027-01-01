import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../core/api_client.dart';
import '../models/music_models.dart';
import 'local_song_matcher.dart';
import 'music_api.dart';

enum PlaylistImportFailureReason { timeout, network, apiRejected, unknown }

class PlaylistImportFailure {
  const PlaylistImportFailure({
    required this.trackName,
    required this.reason,
    this.detail,
  });

  final String trackName;
  final PlaylistImportFailureReason reason;
  final String? detail;

  String get reasonLabel => switch (reason) {
    PlaylistImportFailureReason.timeout => '请求超时',
    PlaylistImportFailureReason.network => '网络异常',
    PlaylistImportFailureReason.apiRejected => '接口拒绝',
    PlaylistImportFailureReason.unknown => '未知错误',
  };

  String get displayText => '$trackName（$reasonLabel）';
}

class PlaylistImportProgress {
  const PlaylistImportProgress({
    this.processed = 0,
    this.added = 0,
    this.duplicates = 0,
    this.unmatched = const [],
    this.failed = const [],
    this.unconfirmed = const [],
    this.failures = const [],
  });

  final int processed;
  final int added;
  final int duplicates;
  final List<String> unmatched;
  final List<String> failed;
  final List<String> unconfirmed;
  final List<PlaylistImportFailure> failures;
}

/// Keeps the existing controller entry point while each import owns only its
/// current batch state.
class PlaylistImportWrites {
  PlaylistImportService begin(MusicApi api, int _) =>
      PlaylistImportService(api);
}

class PlaylistImportService {
  PlaylistImportService(
    this._api, {
    this.maxSearchConcurrency = defaultMaxSearchConcurrency,
    this.writeBatchSize = defaultWriteBatchSize,
  }) : assert(maxSearchConcurrency >= 1),
       assert(writeBatchSize >= 1);

  static const int defaultMaxSearchConcurrency = 4;
  static const int defaultWriteBatchSize = 20;

  final MusicApi _api;
  final int maxSearchConcurrency;
  final int writeBatchSize;

  static PlaylistImportFailureReason classifyError(Object error) {
    if (error is TimeoutException) {
      return PlaylistImportFailureReason.timeout;
    }
    if (error is SocketException || error is http.ClientException) {
      return PlaylistImportFailureReason.network;
    }
    if (error is ApiException) {
      return PlaylistImportFailureReason.apiRejected;
    }
    return PlaylistImportFailureReason.unknown;
  }

  Future<Song?> match(ExternalPlaylistTrack track) async {
    final identity = LocalSongIdentity(
      track.title,
      track.artist,
      track.duration,
    );
    final songs = await _api
        .searchSongs(identity.query, pageSize: 20)
        .timeout(const Duration(seconds: 20));
    if (track.artist.isNotEmpty || track.duration != null) {
      final candidates = identity.matchCandidates(songs);
      return candidates.isEmpty ? null : candidates.first;
    }
    // Older NetEase parser responses only contain titles. Require an exact title
    // instead of silently importing the first unrelated search result.
    final target = track.title.trim().toLowerCase();
    for (final song in songs) {
      if (song.source == SongSource.kugou &&
          song.hash.isNotEmpty &&
          song.title.trim().toLowerCase() == target) {
        return song;
      }
    }
    return null;
  }

  Future<PlaylistImportProgress> import({
    required String listId,
    required List<ExternalPlaylistTrack> tracks,
    required Set<String> existingHashes,
    required void Function(PlaylistImportProgress) onProgress,
    required bool Function() shouldCancel,
    Future<void>? cancelSignal,
  }) async {
    final knownHashes = existingHashes
        .map((hash) => hash.toLowerCase())
        .toSet();
    final addedHashes = <String>{};
    final pendingHashes = <String>{};
    final reservedHashes = <String>{};
    final unmatched = <String>[];
    final failed = <String>[];
    final unconfirmed = <String>[];
    final failures = <PlaylistImportFailure>[];
    var processed = 0;
    var added = 0;
    var duplicates = 0;

    PlaylistImportProgress snapshot() => PlaylistImportProgress(
      processed: processed,
      added: added,
      duplicates: duplicates,
      unmatched: List.unmodifiable(unmatched),
      failed: List.unmodifiable(failed),
      unconfirmed: List.unmodifiable(unconfirmed),
      failures: List.unmodifiable(failures),
    );

    if (tracks.isEmpty) return snapshot();

    final buffer = <({ExternalPlaylistTrack track, Song song, String hash})>[];
    Future<void> writeChain = Future<void>.value();

    bool isClient4xxError(Object error) {
      if (error is PlaylistWriteUnconfirmed) return false;
      if (error is ApiException) {
        final status = error.statusCode;
        return status != null && status >= 400 && status < 500;
      }
      return false;
    }

    Future<void> writeChunk(
      List<({ExternalPlaylistTrack track, Song song, String hash})> chunk,
    ) async {
      if (chunk.isEmpty || shouldCancel()) return;
      // Non-idempotent playlist writes rely on MusicApi's hard timeout and
      // PlaylistWriteUnconfirmed handling for ambiguous states; do not auto-retry
      // ambiguous errors. For explicit 4xx rejections on multi-item batches,
      // bisect to isolate invalid tracks without dropping valid songs.
      try {
        await _api.addSongsToPlaylist(
          listId,
          chunk.map((item) => item.song).toList(),
        );
        for (final item in chunk) {
          addedHashes.add(item.hash);
        }
        added += chunk.length;
        processed += chunk.length;
        onProgress(snapshot());
      } on PlaylistWriteUnconfirmed {
        for (final item in chunk) {
          pendingHashes.add(item.hash);
          unconfirmed.add(item.track.displayName);
        }
        processed += chunk.length;
        onProgress(snapshot());
      } catch (error) {
        if (chunk.length > 1 && isClient4xxError(error)) {
          final mid = chunk.length ~/ 2;
          await writeChunk(chunk.sublist(0, mid));
          if (shouldCancel()) return;
          await writeChunk(chunk.sublist(mid));
          return;
        }
        final reason = classifyError(error);
        for (final item in chunk) {
          reservedHashes.remove(item.hash);
          final entry = PlaylistImportFailure(
            trackName: item.track.displayName,
            reason: reason,
            detail: error.toString(),
          );
          failures.add(entry);
          failed.add(entry.displayText);
        }
        processed += chunk.length;
        onProgress(snapshot());
      }
    }

    void enqueueChunk(
      List<({ExternalPlaylistTrack track, Song song, String hash})> chunk,
    ) {
      if (chunk.isEmpty) return;
      final next = writeChain.then((_) => writeChunk(chunk));
      writeChain = next.catchError((_) {});
    }

    var nextIndex = 0;
    final cancelledSentinel = Object();
    final cancelWinnerFuture = cancelSignal?.then<Object?>(
      (_) => cancelledSentinel,
    );

    Future<void> worker() async {
      while (true) {
        if (shouldCancel()) return;
        final index = nextIndex;
        if (index >= tracks.length) return;
        nextIndex = index + 1;
        final track = tracks[index];

        try {
          final matchFuture = match(track);
          final Song? song;
          if (cancelWinnerFuture != null) {
            // Searching is read-only, so stopping wakes all workers immediately
            // without waiting for the 20s search timeout.
            final winner = await Future.any<Object?>([
              matchFuture,
              cancelWinnerFuture,
            ]);
            if (identical(winner, cancelledSentinel) || shouldCancel()) {
              unawaited(matchFuture.then<void>((_) {}, onError: (_) {}));
              return;
            }
            song = winner as Song?;
          } else {
            song = await matchFuture;
          }
          if (shouldCancel()) return;

          if (song == null) {
            unmatched.add(track.displayName);
            processed++;
            onProgress(snapshot());
            continue;
          }

          final hash = song.hash.toLowerCase();
          if (knownHashes.contains(hash) ||
              addedHashes.contains(hash) ||
              pendingHashes.contains(hash) ||
              reservedHashes.contains(hash)) {
            duplicates++;
            processed++;
            onProgress(snapshot());
            continue;
          }

          // Reserve the hash immediately so concurrent workers never submit
          // duplicate songs in this import run.
          reservedHashes.add(hash);
          buffer.add((track: track, song: song, hash: hash));
          if (buffer.length >= writeBatchSize) {
            final chunk = List.of(buffer);
            buffer.clear();
            enqueueChunk(chunk);
          }
        } catch (error) {
          if (shouldCancel()) return;
          final entry = PlaylistImportFailure(
            trackName: track.displayName,
            reason: classifyError(error),
            detail: error.toString(),
          );
          failures.add(entry);
          failed.add(entry.displayText);
          processed++;
          onProgress(snapshot());
        }
      }
    }

    final workerCount = tracks.length < maxSearchConcurrency
        ? tracks.length
        : maxSearchConcurrency;
    await Future.wait([for (var i = 0; i < workerCount; i++) worker()]);

    if (!shouldCancel() && buffer.isNotEmpty) {
      final chunk = List.of(buffer);
      buffer.clear();
      enqueueChunk(chunk);
    }

    await writeChain;
    return snapshot();
  }
}
