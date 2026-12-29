import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import 'quality_policy.dart';

/// 网络类型探测（带短 TTL 缓存）。
///
/// 每次起播都查一次系统网络类型代价不高，但连续切歌会重复查询，
/// 因此缓存 [ttl]；[current] 传 `forceRefresh: true` 可强制刷新。
class NetworkProbe {
  NetworkProbe({
    Connectivity? connectivity,
    this.ttl = const Duration(seconds: 15),
  }) : _connectivity = connectivity ?? Connectivity();

  final Connectivity _connectivity;
  final Duration ttl;

  QualityNetworkKind? _cached;
  DateTime? _cachedAt;

  /// 当前网络类型；查询失败一律返回 [QualityNetworkKind.unknown]，
  /// 让策略按用户设置原样请求，不因探测失败而误降档。
  Future<QualityNetworkKind> current({bool forceRefresh = false}) async {
    final now = DateTime.now();
    final cachedAt = _cachedAt;
    if (!forceRefresh &&
        _cached != null &&
        cachedAt != null &&
        now.difference(cachedAt) < ttl) {
      return _cached!;
    }
    QualityNetworkKind kind;
    try {
      kind = classify(await _connectivity.checkConnectivity());
    } catch (error) {
      debugPrint('[KA Music][network] probe failed: $error');
      kind = QualityNetworkKind.unknown;
    }
    _cached = kind;
    _cachedAt = now;
    return kind;
  }

  /// 把 connectivity_plus 的结果归一到策略关心的网络类型。
  ///
  /// 同时连 Wi-Fi 和移动网络时以 Wi-Fi 为准（系统会优先走 Wi-Fi）。
  static QualityNetworkKind classify(List<ConnectivityResult> results) {
    if (results.contains(ConnectivityResult.wifi) ||
        results.contains(ConnectivityResult.ethernet) ||
        results.contains(ConnectivityResult.vpn)) {
      return QualityNetworkKind.wifi;
    }
    if (results.contains(ConnectivityResult.mobile)) {
      return QualityNetworkKind.mobile;
    }
    if (results.isEmpty || results.contains(ConnectivityResult.none)) {
      return QualityNetworkKind.none;
    }
    return QualityNetworkKind.unknown;
  }
}
