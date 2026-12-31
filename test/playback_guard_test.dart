import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/services/audio_route_monitor.dart';
import 'package:kgka_music_hl/services/playback_guard.dart';

const _speaker = AudioRouteSnapshot(
  known: true,
  hasExternalOutput: false,
  hasCallOnlyBluetooth: false,
);

const _bluetooth = AudioRouteSnapshot(
  known: true,
  hasExternalOutput: true,
  hasCallOnlyBluetooth: false,
  externalDeviceIds: {'bt-1'},
);

/// 只连通话通道（SCO/HFP）的蓝牙：媒体必然走手机扬声器。
const _callOnlyBluetooth = AudioRouteSnapshot(
  known: true,
  hasExternalOutput: false,
  hasCallOnlyBluetooth: true,
);

const _unknown = AudioRouteSnapshot.unknown();

void main() {
  group('decide: I3/I4 用户显式播放不被静默吞掉', () {
    test('焦点被永久抢占时 userTap 仍放行（B1 死锁修复）', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.permanent,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(guard.decide(PlayOrigin.userTap, _speaker), PlayDecision.allow);
    });

    test('来电（transient）中 userTap 推迟到焦点归还，不强行起播', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(guard.decide(PlayOrigin.userTap, _bluetooth), PlayDecision.defer);
    });

    test('duck 只压音量不拦用户播放', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.ducked,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(guard.decide(PlayOrigin.userTap, _bluetooth), PlayDecision.allow);
    });

    test('断连暂停后 userTap 仍放行', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      expect(guard.decide(PlayOrigin.userTap, _speaker), PlayDecision.allow);
    });
  });

  group('decide: 焦点约束（I4，只约束非用户来源）', () {
    test('永久焦点丢失：systemMedia/automatic 一律 deny', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.permanent,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.systemMedia, _bluetooth),
        PlayDecision.deny,
      );
      expect(guard.decide(PlayOrigin.automatic, _bluetooth), PlayDecision.deny);
    });

    test('临时打断/duck：非用户来源 defer', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.defer,
      );
      guard.recordInterruptionEnd();
      guard.recordInterruptionBegin(
        InterruptionPhase.ducked,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.defer,
      );
      expect(
        guard.decide(PlayOrigin.externalLink, _bluetooth),
        PlayDecision.defer,
      );
      // 降音期间（导航播报/提示音）车机方控/耳机媒体键仍应放行。
      expect(
        guard.decide(PlayOrigin.systemMedia, _bluetooth),
        PlayDecision.allow,
      );
    });

    test('焦点归还后解除 deny', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.permanent,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      guard.recordInterruptionEnd(permanentLossResolved: true);
      expect(
        guard.decide(PlayOrigin.systemMedia, _bluetooth),
        PlayDecision.allow,
      );
    });
  });

  group('decide: 断连暂停 fail-closed（B2/B6）', () {
    test('断连暂停后路由落回扬声器：automatic defer', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.defer);
    });

    test('断连暂停后外部设备回连：automatic allow', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );
    });

    test('无路由信息平台：断连后 automatic 保持挂起', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _unknown);
      expect(guard.decide(PlayOrigin.automatic, _unknown), PlayDecision.defer);
    });
  });

  group('decide: 用户暂停不被自动恢复（I1 前提）', () {
    test('用户暂停后 automatic defer，systemMedia/externalLink 放行', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.user, _speaker);
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.defer);
      expect(
        guard.decide(PlayOrigin.systemMedia, _speaker),
        PlayDecision.allow,
      );
      expect(
        guard.decide(PlayOrigin.externalLink, _speaker),
        PlayDecision.allow,
      );
    });

    void checkReconnect(PlaybackGuard guard, {required bool disconnected}) {
      expect(
        guard.lastPause,
        disconnected ? PauseCause.disconnect : PauseCause.user,
      );
      expect(
        guard.decide(PlayOrigin.systemMedia, _speaker),
        disconnected ? PlayDecision.defer : PlayDecision.allow,
      );
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.defer);
      expect(guard.recordRouteReady(_bluetooth), disconnected);
      expect(guard.resumeAfterInterruption, disconnected);
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        disconnected ? PlayDecision.allow : PlayDecision.defer,
      );
    }

    test('5 秒内 pause 与 noisy 任一先到都阻止媒体键外放，回连可恢复', () {
      final pauseFirst = PlaybackGuard()
        ..recordPause(PauseCause.user, _bluetooth)
        ..recordPause(PauseCause.disconnect, _speaker);
      final noisyFirst = PlaybackGuard()
        ..recordPause(PauseCause.disconnect, _speaker)
        ..recordPause(PauseCause.user, _speaker);
      checkReconnect(pauseFirst, disconnected: true);
      checkReconnect(noisyFirst, disconnected: true);
    });

    test('相隔超过 5 秒时只保留先到的暂停原因，手动暂停不因回连恢复', () async {
      final pauseFirst = PlaybackGuard()
        ..recordPause(PauseCause.user, _bluetooth);
      final noisyFirst = PlaybackGuard()
        ..recordPause(PauseCause.disconnect, _speaker);
      // recordPause 使用 DateTime.now，两个顺序共用一次真实等待。
      await Future<void>.delayed(const Duration(milliseconds: 5050));
      pauseFirst.recordPause(PauseCause.disconnect, _speaker);
      noisyFirst.recordPause(PauseCause.user, _speaker);
      checkReconnect(pauseFirst, disconnected: false);
      checkReconnect(noisyFirst, disconnected: true);
    });
  });

  group('decide: 疑似外放态（B3/B5）', () {
    test('只连通话通道的蓝牙：非用户自动起播一律 deny，已播会话曲终顺播仍放行', () {
      final guard = PlaybackGuard();
      expect(
        guard.decide(PlayOrigin.systemMedia, _callOnlyBluetooth),
        PlayDecision.deny,
      );
      expect(
        guard.decide(PlayOrigin.automatic, _callOnlyBluetooth),
        PlayDecision.deny,
      );
      expect(
        guard.decide(PlayOrigin.externalLink, _callOnlyBluetooth),
        PlayDecision.deny,
      );
      expect(
        guard.decide(PlayOrigin.userTap, _callOnlyBluetooth),
        PlayDecision.allow,
      );
      // 用户已主动开播且未发生断连时，曲终顺播下一首不应被仅通话蓝牙掐断。
      expect(
        guard.decide(PlayOrigin.trackTransition, _callOnlyBluetooth),
        PlayDecision.allow,
      );
      // 活跃播放会话内的系统切歌（如车机内置功放+手机蓝牙通话共存时的方控）放行，
      // 但空闲态 systemMedia 仍严格拒绝，避免连接 HFP 自动外放。
      expect(
        guard.decide(
          PlayOrigin.systemMedia,
          _callOnlyBluetooth,
          activeSession: true,
        ),
        PlayDecision.allow,
      );
      expect(
        guard.decide(
          PlayOrigin.automatic,
          _callOnlyBluetooth,
          activeSession: true,
        ),
        PlayDecision.deny,
      );
    });

    test('活跃会话内 systemMedia 仍严格受断连、来电与永久失焦约束', () {
      final guard = PlaybackGuard();

      guard.recordPause(PauseCause.disconnect, _bluetooth);
      expect(
        guard.decide(
          PlayOrigin.systemMedia,
          _callOnlyBluetooth,
          activeSession: true,
        ),
        PlayDecision.defer,
      );
      guard.recordUserPlay();

      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _callOnlyBluetooth,
      );
      expect(
        guard.decide(
          PlayOrigin.systemMedia,
          _callOnlyBluetooth,
          activeSession: true,
        ),
        PlayDecision.defer,
      );
      guard.recordInterruptionBegin(
        InterruptionPhase.permanent,
        wasPlaying: true,
        currentRoute: _callOnlyBluetooth,
      );
      expect(
        guard.decide(
          PlayOrigin.systemMedia,
          _callOnlyBluetooth,
          activeSession: true,
        ),
        PlayDecision.deny,
      );
    });

    test('曲终顺播在断连、用户暂停或强焦点丢失时仍严格拦截，降音期间允许连续切歌', () {
      final guard = PlaybackGuard();

      // 降音（提示音/导航）：automatic 挂起，但正在播的曲终顺播继续低音量衔接。
      guard.recordInterruptionBegin(
        InterruptionPhase.ducked,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.defer,
      );
      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.allow,
      );

      // 来电与永久失焦仍严格拦截。
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.defer,
      );
      guard.recordInterruptionBegin(
        InterruptionPhase.permanent,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.deny,
      );
      guard.recordInterruptionEnd(permanentLossResolved: true);

      // 断连后仅剩通话蓝牙或落回扬声器：曲终顺播绝不外放。
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      expect(
        guard.decide(PlayOrigin.trackTransition, _callOnlyBluetooth),
        PlayDecision.defer,
      );
      expect(
        guard.decide(PlayOrigin.trackTransition, _speaker),
        PlayDecision.defer,
      );

      // 用户主动暂停后不得自动顺播。
      guard.recordUserPlay();
      guard.recordPause(PauseCause.user, _bluetooth);
      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.defer,
      );
    });

    test('automatic 路由一致性：暂停前在扬声器上则允许扬声器恢复', () {
      final guard = PlaybackGuard();
      // 用户本来就用手机扬声器外放听歌，通话结束后允许原位恢复。
      guard.recordPause(PauseCause.interruption, _speaker);
      guard.recordInterruptionEnd();
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.allow);
    });

    test('automatic 路由一致性：暂停前在蓝牙上则不得从扬声器恢复（B4/B6）', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.interruption, _bluetooth);
      guard.recordInterruptionEnd();
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.defer);
      // 蓝牙回连后允许恢复。
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );
    });

    test('无路由信息平台不做路由拦截', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _unknown,
      );
      guard.recordInterruptionEnd();
      expect(guard.decide(PlayOrigin.automatic, _unknown), PlayDecision.allow);
      expect(
        guard.decide(PlayOrigin.systemMedia, _unknown),
        PlayDecision.allow,
      );
    });
  });

  group('打断恢复资格', () {
    test('打断开始时在播：结束后获得恢复资格', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(guard.resumeAfterInterruption, isTrue);
      guard.recordInterruptionEnd();
      expect(guard.resumeAfterInterruption, isTrue);
      expect(guard.lastPause, PauseCause.interruption);
    });

    test('打断开始时已被用户暂停：结束后不得恢复（B1 场景）', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.user, _bluetooth);
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: false,
        currentRoute: _bluetooth,
      );
      guard.recordInterruptionEnd();
      expect(guard.resumeAfterInterruption, isFalse);
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.defer,
      );
    });
  });

  group('recordRouteReady', () {
    test('非断连暂停不受 routeReady 影响', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.user, _speaker);
      expect(guard.recordRouteReady(_bluetooth), isFalse);
    });

    test('断连恢复只发唤醒信号，归因保留到真正起播后再清', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      expect(guard.recordRouteReady(_bluetooth), isTrue);
      expect(
        guard.lastPause,
        PauseCause.disconnect,
        reason: '提前清归因会在续播失败时造成内存与磁盘不一致',
      );
      // 路由已回外部输出，automatic 可以尝试续播。
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );
      // 但扬声器上仍必须挂起，直到起播成功（_startPlayback 清归因）。
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.defer);
    });

    test('routeReady 未达成时保留断连挂起', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      // 路由仍是只有通话通道的蓝牙：不是可用媒体输出，保持挂起。
      expect(guard.recordRouteReady(_callOnlyBluetooth), isFalse);
      expect(guard.lastPause, PauseCause.disconnect);
    });
  });

  group('markPlaybackStarted', () {
    test('清除自然播完的陈旧归因，不再拦截后续归因与判定', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.completion, _speaker);
      expect(guard.lastPause, PauseCause.completion);

      guard.markPlaybackStarted();

      expect(guard.lastPause, isNull);
      // 旧实现在此处保留 completion，导致断连探测与打断恢复永久失效。
      expect(guard.recordRouteReady(_bluetooth), isFalse);
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.allow);
    });

    test('清除打断归因与恢复资格（成功起播即已恢复）', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(guard.resumeAfterInterruption, isTrue);

      guard.markPlaybackStarted();

      expect(guard.lastPause, isNull);
      expect(guard.resumeAfterInterruption, isFalse);
    });

    test('保留用户暂停与断连挂起（各有独立解锁路径）', () {
      final userGuard = PlaybackGuard();
      userGuard.recordPause(PauseCause.user, _speaker);
      userGuard.markPlaybackStarted();
      expect(userGuard.lastPause, PauseCause.user);
      expect(
        userGuard.decide(PlayOrigin.automatic, _speaker),
        PlayDecision.defer,
      );

      final disconnectGuard = PlaybackGuard();
      disconnectGuard.recordPause(PauseCause.disconnect, _bluetooth);
      disconnectGuard.markPlaybackStarted();
      expect(disconnectGuard.lastPause, PauseCause.disconnect);
      expect(
        disconnectGuard.decide(PlayOrigin.automatic, _speaker),
        PlayDecision.defer,
      );
    });
  });

  group('recordUserPlay', () {
    test('清除用户/断连暂停状态（但不清除打断恢复资格）', () {
      final guard = PlaybackGuard();
      guard.recordPause(PauseCause.disconnect, _bluetooth);
      guard.recordUserPlay();
      expect(guard.lastPause, isNull);
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );
    });

    test('来电中用户点歌：打断恢复资格保留，焦点归还后可接管意图', () {
      final guard = PlaybackGuard();
      guard.recordInterruptionBegin(
        InterruptionPhase.transient,
        wasPlaying: false,
        currentRoute: _bluetooth,
      );
      // 用户点歌不清除打断状态（区别于用户暂停）。
      guard.recordUserPlay();
      expect(guard.lastPause, isNull);
    });
  });

  group('AudioRouteSnapshot', () {
    test('matches：同一设备视为一致', () {
      const a = AudioRouteSnapshot(
        known: true,
        hasExternalOutput: true,
        externalDeviceIds: {'bt-1', 'bt-2'},
      );
      const b = AudioRouteSnapshot(
        known: true,
        hasExternalOutput: true,
        externalDeviceIds: {'bt-2'},
      );
      expect(a.matches(b), isTrue);
    });

    test('matches：外部→扬声器不一致', () {
      expect(_bluetooth.matches(_speaker), isFalse);
      expect(_speaker.matches(_bluetooth), isFalse);
    });

    test('matches：unknown 宽松一致', () {
      expect(_unknown.matches(_bluetooth), isTrue);
    });
  });

  group('decide: 日志去重', () {
    List<String> captureGateDecideLogs() {
      final logs = <String>[];
      final previous = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null && message.startsWith('[KA Music][gate] decide(')) {
          logs.add(message);
        }
      };
      addTearDown(() => debugPrint = previous);
      return logs;
    }

    test('连续相同的 allow 决策只记录一次日志', () {
      final logs = captureGateDecideLogs();
      final guard = PlaybackGuard();

      for (var i = 0; i < 5; i++) {
        expect(
          guard.decide(PlayOrigin.trackTransition, _bluetooth),
          PlayDecision.allow,
        );
      }

      expect(logs, hasLength(1));
    });

    test('origin、route 或焦点状态变化时重新记录 allow 日志', () {
      final logs = captureGateDecideLogs();
      final guard = PlaybackGuard();

      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.allow,
      );
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.allow);
      // 再次连续相同 allow 不重复输出。
      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.allow);

      // 焦点状态变化后（ducked 下 trackTransition 仍 allow）重新记录。
      guard.recordInterruptionBegin(
        InterruptionPhase.ducked,
        wasPlaying: true,
        currentRoute: _bluetooth,
      );
      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.allow,
      );

      // 焦点恢复后再次记录。
      guard.recordInterruptionEnd();
      expect(
        guard.decide(PlayOrigin.trackTransition, _bluetooth),
        PlayDecision.allow,
      );

      expect(logs, hasLength(5));
    });

    test('非 allow 决策每次都记录，恢复到 allow 后也会重新记录', () {
      final logs = captureGateDecideLogs();
      final guard = PlaybackGuard();

      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );

      guard.recordPause(PauseCause.user, _bluetooth);
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.defer,
      );
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.defer,
      );

      guard.recordInterruptionBegin(
        InterruptionPhase.permanent,
        wasPlaying: false,
        currentRoute: _bluetooth,
      );
      expect(guard.decide(PlayOrigin.automatic, _bluetooth), PlayDecision.deny);
      expect(guard.decide(PlayOrigin.automatic, _bluetooth), PlayDecision.deny);

      guard.recordInterruptionEnd(permanentLossResolved: true);
      guard.recordUserPlay();
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );
      // 紧接着重复相同 allow 折叠。
      expect(
        guard.decide(PlayOrigin.automatic, _bluetooth),
        PlayDecision.allow,
      );

      expect(logs, hasLength(6));
    });

    test('状态发生切换并回到相同 allow 状态时重新记录日志', () {
      final logs = captureGateDecideLogs();
      final guard = PlaybackGuard();

      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.allow);

      // 中间未调用 decide，但经历了暂停与用户播放状态切换。
      guard.recordPause(PauseCause.user, _speaker);
      guard.recordUserPlay();

      expect(guard.decide(PlayOrigin.automatic, _speaker), PlayDecision.allow);
      expect(logs, hasLength(2));
    });
  });
}
