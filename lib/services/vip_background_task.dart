import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/api_client.dart';
import '../models/music_models.dart';
import 'music_api.dart';

enum VipClaimStatus {
  idle,
  running,
  claimed,
  alreadyClaimed,
  verificationRequired,
  failed,
}

class VipBackgroundTask extends ChangeNotifier {
  VipBackgroundTask(this._api) {
    _prefsReady = _restorePreferences();
  }

  static const verificationRequiredMessage =
      '酷狗触发安全验证（20028），请前往官方酷狗概念版手动验证或领取后再试';
  static const upgradeVerificationRequiredMessage =
      '已领取畅听 VIP，但升级概念版触发酷狗安全验证（20028），请前往官方酷狗概念版手动验证后再试';

  final MusicApi _api;
  late final Future<void> _prefsReady;

  static const _autoEnabledKey = 'settings.auto_claim_vip_enabled';
  static const _lastRunKeyPref = 'settings.auto_claim_vip_last_run_key';
  static const _lastMessagePref = 'settings.auto_claim_vip_last_message';
  static const _lastStatusPref = 'settings.auto_claim_vip_last_status';
  static const _lastTimePref = 'settings.auto_claim_vip_last_time';

  bool _autoEnabled = true;
  bool _userModifiedAutoEnabled = false;
  bool get autoEnabled => _autoEnabled;

  VipClaimStatus _lastStatus = VipClaimStatus.idle;
  VipClaimStatus get lastStatus => _lastStatus;

  String? _lastMessage;
  String? get lastMessage => _lastMessage;

  int? _lastErrorCode;
  int? get lastErrorCode => _lastErrorCode;

  bool get needsVerification =>
      _lastStatus == VipClaimStatus.verificationRequired;

  DateTime? _lastClaimTime;
  DateTime? get lastClaimTime => _lastClaimTime;

  bool _isRunning = false;
  bool get isRunning => _isRunning;

  String? _lastCompletedRunKey;
  int _accountGeneration = 0;

  VoidCallback? onClaimSuccess;

  /// 等待本地偏好恢复完成（供测试与内部调度使用）。
  Future<void> get ready => _prefsReady;

  /// 账号切换或登出时调用：递增代次隔离在途请求，防止旧账号结果串写到新账号。
  void onAccountChanged() {
    _accountGeneration++;
    _isRunning = false;
    _lastStatus = VipClaimStatus.idle;
    _lastMessage = null;
    _lastErrorCode = null;
    _lastClaimTime = null;
    notifyListeners();
  }

  /// 用户在外部（如官方酷狗概念版）完成领取并刷新后，清除残留的验证拦截状态。
  void clearVerificationRequired({bool claimedToday = false}) {
    if (_lastStatus != VipClaimStatus.verificationRequired) return;
    _lastErrorCode = null;
    if (claimedToday) {
      _lastStatus = VipClaimStatus.alreadyClaimed;
      _lastMessage = '今日概念版 VIP 已领取';
    } else {
      _lastStatus = VipClaimStatus.idle;
      _lastMessage = null;
    }
    notifyListeners();
  }

  Future<void> _restorePreferences() async {
    final prefs = await SharedPreferences.getInstance();
    if (!_userModifiedAutoEnabled) {
      _autoEnabled = prefs.getBool(_autoEnabledKey) ?? true;
    }
    _lastCompletedRunKey = prefs.getString(_lastRunKeyPref);
    if (_accountGeneration == 0 && !_isRunning) {
      _lastMessage = prefs.getString(_lastMessagePref);
      final statusName = prefs.getString(_lastStatusPref);
      if (statusName != null) {
        for (final value in VipClaimStatus.values) {
          if (value.name == statusName) {
            _lastStatus = value;
            break;
          }
        }
      }
      final timeRaw = prefs.getString(_lastTimePref);
      if (timeRaw != null) {
        _lastClaimTime = DateTime.tryParse(timeRaw);
      }
    }
    notifyListeners();
  }

  Future<void> setAutoEnabled(bool enabled, {LoginSession? session}) async {
    _userModifiedAutoEnabled = true;
    if (_autoEnabled == enabled) return;
    _autoEnabled = enabled;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoEnabledKey, enabled);
    if (enabled && session != null) {
      schedule(session);
    }
  }

  void schedule(LoginSession? session) {
    final generation = _accountGeneration;
    unawaited(_scheduleWhenReady(session, generation));
  }

  Future<void> _scheduleWhenReady(LoginSession? session, int generation) async {
    await _prefsReady;
    if (generation != _accountGeneration || !_autoEnabled) return;
    final runKey = _buildRunKey(session);
    if (runKey == null || _isRunning || _lastCompletedRunKey == runKey) {
      return;
    }

    _isRunning = true;
    await _run(runKey, generation: generation);
  }

  Future<bool> claimNow(LoginSession? session) async {
    await _prefsReady;
    if (session?.isValid != true) {
      _updateStatus(VipClaimStatus.failed, '请先登录酷狗账号');
      return false;
    }
    if (_isRunning) return false;
    final generation = _accountGeneration;
    final runKey =
        _buildRunKey(session) ??
        'manual@${DateTime.now().toIso8601String().split('T').first}';
    _isRunning = true;
    return _run(runKey, generation: generation, force: true);
  }

  String? _buildRunKey(LoginSession? session) {
    if (session?.isValid != true) {
      return null;
    }

    final candidates = [session?.userId, session?.sessionId, session?.token];
    String identity = '';
    for (final item in candidates) {
      if (item != null && item.trim().isNotEmpty && item.trim() != '0') {
        identity = item.trim();
        break;
      }
    }
    if (identity.isEmpty) {
      return null;
    }

    final today = DateTime.now().toIso8601String().split('T').first;
    return '$identity@$today';
  }

  Future<bool> _run(
    String runKey, {
    required int generation,
    bool force = false,
  }) async {
    _lastErrorCode = null;
    _updateStatus(VipClaimStatus.running, '正在签到领取概念版 VIP...');
    try {
      final history = await _api.vipReceiveHistory();
      if (generation != _accountGeneration) return false;
      if (history.status != 1 && !force) {
        _debugLog(
          'skip, vip history status=${history.status} error=${history.errorCode}',
        );
        if (history.errorCode == MusicApi.verificationRequiredErrorCode) {
          _markVerificationRequired();
          return false;
        }
        _lastErrorCode = history.errorCode;
        _updateStatus(
          VipClaimStatus.failed,
          '查询签到记录失败（错误码：${history.errorCode ?? '未知'}）',
        );
        return false;
      }

      final today = DateTime.now().toIso8601String().split('T').first;
      VipReceiveItem? todayRecord;
      for (final item in history.items) {
        if (item.day == today) {
          todayRecord = item;
          break;
        }
      }

      if (todayRecord == null) {
        await _api.ensureDeviceRegistered();
        if (generation != _accountGeneration) return false;
        final result = await _api.dailyVip();
        if (generation != _accountGeneration) return false;
        if (result.status != 1) {
          _debugLog('daily vip failed, error=${result.errorCode}');
          if (result.errorCode == MusicApi.verificationRequiredErrorCode) {
            _markVerificationRequired();
            return false;
          }
          _lastErrorCode = result.errorCode;
          _updateStatus(
            VipClaimStatus.failed,
            '领取畅听 VIP 失败（错误码：${result.errorCode ?? '未知'}）',
          );
          return false;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
        if (generation != _accountGeneration) return false;
        final upgrade = await _upgradeVipReward();
        if (generation != _accountGeneration) return false;
        if (upgrade.verificationRequired) {
          _markVerificationRequired(
            message: upgradeVerificationRequiredMessage,
          );
          onClaimSuccess?.call();
          return false;
        }
        await _markCompleted(
          runKey,
          VipClaimStatus.claimed,
          upgrade.upgraded ? '今日已签到并升级概念版 VIP' : '今日已签到领取畅听 VIP',
          generation: generation,
        );
        if (generation != _accountGeneration) return false;
        onClaimSuccess?.call();
        return true;
      } else if (todayRecord.vipType == 'tvip' || force) {
        await _api.ensureDeviceRegistered();
        if (generation != _accountGeneration) return false;
        final upgrade = await _upgradeVipReward();
        if (generation != _accountGeneration) return false;
        if (upgrade.verificationRequired && todayRecord.vipType == 'tvip') {
          _markVerificationRequired(
            message: upgradeVerificationRequiredMessage,
          );
          return false;
        }
        await _markCompleted(
          runKey,
          upgrade.upgraded
              ? VipClaimStatus.claimed
              : VipClaimStatus.alreadyClaimed,
          upgrade.upgraded ? '今日已升级为概念版 VIP' : '今日概念版 VIP 已领取',
          generation: generation,
        );
        if (generation != _accountGeneration) return false;
        onClaimSuccess?.call();
        return true;
      } else {
        _debugLog('today vip already fully claimed');
        await _markCompleted(
          runKey,
          VipClaimStatus.alreadyClaimed,
          '今日概念版 VIP 已领取',
          generation: generation,
        );
        if (generation != _accountGeneration) return false;
        onClaimSuccess?.call();
        return true;
      }
    } catch (error, stackTrace) {
      if (generation != _accountGeneration) return false;
      _debugLog('vip background task failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      final errorCode = MusicApi.extractErrorCode(error);
      if (errorCode == MusicApi.verificationRequiredErrorCode) {
        _markVerificationRequired();
        return false;
      }
      _lastErrorCode = errorCode;
      _updateStatus(VipClaimStatus.failed, _formatFailureMessage(error));
      return false;
    } finally {
      if (generation == _accountGeneration) {
        _isRunning = false;
        notifyListeners();
      }
    }
  }

  Future<({bool upgraded, bool verificationRequired})>
  _upgradeVipReward() async {
    try {
      final result = await _api.upgradeVipReward();
      if (result.status != 1) {
        _debugLog('upgrade vip failed, error=${result.errorCode}');
        return (
          upgraded: false,
          verificationRequired:
              result.errorCode == MusicApi.verificationRequiredErrorCode,
        );
      }
      return (upgraded: true, verificationRequired: false);
    } catch (error) {
      _debugLog('upgrade vip exception: $error');
      return (
        upgraded: false,
        verificationRequired: MusicApi.isVerificationRequiredError(error),
      );
    }
  }

  void _markVerificationRequired({String? message}) {
    _lastErrorCode = MusicApi.verificationRequiredErrorCode;
    _updateStatus(
      VipClaimStatus.verificationRequired,
      message ?? verificationRequiredMessage,
    );
  }

  String _formatFailureMessage(Object error) {
    final code = MusicApi.extractErrorCode(error);
    final msg = MusicApi.extractErrorMessage(error);
    if (msg != null && code != null) {
      return '签到失败：$msg（错误码：$code）';
    }
    if (msg != null) {
      return '签到失败：$msg';
    }
    if (code != null) {
      return '签到失败（错误码：$code）';
    }
    if (error is ApiException && error.statusCode == null) {
      return '签到失败：${error.message}';
    }
    return '签到失败：$error';
  }

  void _updateStatus(VipClaimStatus status, String message) {
    _lastStatus = status;
    _lastMessage = message;
    notifyListeners();
  }

  Future<void> _markCompleted(
    String runKey,
    VipClaimStatus status,
    String message, {
    required int generation,
  }) async {
    if (generation != _accountGeneration) return;
    _lastCompletedRunKey = runKey;
    _lastStatus = status;
    _lastMessage = message;
    _lastClaimTime = DateTime.now();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    if (generation != _accountGeneration) return;
    await prefs.setString(_lastRunKeyPref, runKey);
    await prefs.setString(_lastStatusPref, status.name);
    await prefs.setString(_lastMessagePref, message);
    await prefs.setString(_lastTimePref, _lastClaimTime!.toIso8601String());
  }

  void _debugLog(String message) {
    if (!kDebugMode) {
      return;
    }
    debugPrint('[KA Music][vip-task] $message');
  }
}
