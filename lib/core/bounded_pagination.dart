import 'dart:async';

/// 默认分页波次并发上限，避免单次列表加载触发上游限流。
const int kDefaultPaginationConcurrency = 5;

/// 按固定波次并发拉取已知页码列表，严格按原始页序逐波回调。
///
/// - 每波并发不超过 [concurrency]（自动收敛到至少 1）；
/// - 每波派发前调用 [beforeWave]（可用于校验会话切换）；
/// - 每波完成后按页序将 `(wavePages, waveResults)` 交给 [onWave]；
///   若 [onWave] 返回 `false` 或抛出异常，立即停止后续波次。
Future<void> runBoundedPageWaves<T>({
  required List<int> pages,
  int concurrency = kDefaultPaginationConcurrency,
  required Future<T> Function(int page) fetchPage,
  void Function()? beforeWave,
  required FutureOr<bool> Function(List<int> wavePages, List<T> waveResults)
  onWave,
}) async {
  if (pages.isEmpty) return;
  final waveSize = concurrency < 1 ? 1 : concurrency;
  for (var start = 0; start < pages.length; start += waveSize) {
    beforeWave?.call();
    final end = (start + waveSize).clamp(0, pages.length);
    final wavePages = pages.sublist(start, end);
    final waveResults = await Future.wait<T>([
      for (final page in wavePages) fetchPage(page),
    ]);
    final shouldContinue = await onWave(wavePages, waveResults);
    if (!shouldContinue) return;
  }
}

/// 按固定波次并发探测未知总页数的分页序列，直到 [onWave] 返回 `false` 或达到 [maxPage]。
Future<void> runOpenEndedPageWaves<T>({
  required int startPage,
  int? maxPage,
  int concurrency = kDefaultPaginationConcurrency,
  required Future<T> Function(int page) fetchPage,
  void Function()? beforeWave,
  required FutureOr<bool> Function(List<int> wavePages, List<T> waveResults)
  onWave,
}) async {
  final waveSize = concurrency < 1 ? 1 : concurrency;
  var currentPage = startPage;
  while (maxPage == null || currentPage <= maxPage) {
    beforeWave?.call();
    final remaining = maxPage == null ? waveSize : (maxPage - currentPage + 1);
    final count = remaining < waveSize ? remaining : waveSize;
    if (count <= 0) return;
    final wavePages = [for (var i = 0; i < count; i++) currentPage + i];
    final waveResults = await Future.wait<T>([
      for (final page in wavePages) fetchPage(page),
    ]);
    final shouldContinue = await onWave(wavePages, waveResults);
    if (!shouldContinue) return;
    currentPage += count;
  }
}
