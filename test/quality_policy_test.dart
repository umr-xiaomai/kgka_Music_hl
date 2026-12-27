import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/models/music_models.dart';
import 'package:kgka_music_hl/services/network_probe.dart';
import 'package:kgka_music_hl/services/quality_policy.dart';

/// P1 音质能力：网络/蓝牙感知降档的策略矩阵。
void main() {
  group('decideQuality 策略矩阵', () {
    QualityDecision decide({
      required AudioQuality requested,
      QualityNetworkKind network = QualityNetworkKind.wifi,
      bool bluetooth = false,
      bool adaptive = true,
      bool allowLosslessOnBluetooth = false,
    }) => decideQuality(
      requested: requested,
      network: network,
      bluetoothOutput: bluetooth,
      adaptiveEnabled: adaptive,
      allowLosslessOnBluetooth: allowLosslessOnBluetooth,
    );

    test('关闭自适应时任何网络/路由都按用户设置', () {
      for (final network in QualityNetworkKind.values) {
        for (final bt in [true, false]) {
          final d = decide(
            requested: AudioQuality.lossless,
            network: network,
            bluetooth: bt,
            adaptive: false,
          );
          expect(d.effective, AudioQuality.lossless);
          expect(d.downgraded, isFalse);
        }
      }
    });

    test('用户本来就没选无损时不受影响', () {
      for (final requested in [AudioQuality.high, AudioQuality.standard]) {
        final d = decide(
          requested: requested,
          network: QualityNetworkKind.mobile,
          bluetooth: true,
        );
        expect(d.effective, requested);
        expect(d.downgraded, isFalse);
      }
    });

    test('无损 + Wi-Fi + 非蓝牙：保持无损', () {
      final d = decide(requested: AudioQuality.lossless);
      expect(d.effective, AudioQuality.lossless);
      expect(d.reason, isNull);
      expect(d.note, isNull);
    });

    test('无损 + 移动网络：降到 320K', () {
      final d = decide(
        requested: AudioQuality.lossless,
        network: QualityNetworkKind.mobile,
      );
      expect(d.effective, AudioQuality.high);
      expect(d.reason, QualityDowngradeReason.cellular);
      expect(d.note, contains('移动网络'));
      expect(d.note, contains('320K'));
    });

    test('无损 + 蓝牙：默认降到 320K', () {
      final d = decide(requested: AudioQuality.lossless, bluetooth: true);
      expect(d.effective, AudioQuality.high);
      expect(d.reason, QualityDowngradeReason.bluetooth);
      expect(d.note, contains('蓝牙'));
    });

    test('无损 + 蓝牙 + 允许蓝牙无损：保持无损', () {
      final d = decide(
        requested: AudioQuality.lossless,
        bluetooth: true,
        allowLosslessOnBluetooth: true,
      );
      expect(d.effective, AudioQuality.lossless);
      expect(d.downgraded, isFalse);
    });

    test('蓝牙与移动网络同时命中时，报告蓝牙优先', () {
      final d = decide(
        requested: AudioQuality.lossless,
        network: QualityNetworkKind.mobile,
        bluetooth: true,
      );
      expect(d.effective, AudioQuality.high);
      expect(d.reason, QualityDowngradeReason.bluetooth);
    });

    test('蓝牙放宽但仍在移动网络：按移动网络降档', () {
      final d = decide(
        requested: AudioQuality.lossless,
        network: QualityNetworkKind.mobile,
        bluetooth: true,
        allowLosslessOnBluetooth: true,
      );
      expect(d.effective, AudioQuality.high);
      expect(d.reason, QualityDowngradeReason.cellular);
    });

    test('无网络/未知网络不额外降档', () {
      for (final network in [
        QualityNetworkKind.none,
        QualityNetworkKind.unknown,
      ]) {
        final d = decide(requested: AudioQuality.lossless, network: network);
        expect(d.effective, AudioQuality.lossless);
      }
    });
  });

  group('NetworkProbe.classify', () {
    test('Wi-Fi/有线/VPN 归为 wifi', () {
      expect(
        NetworkProbe.classify([ConnectivityResult.wifi]),
        QualityNetworkKind.wifi,
      );
      expect(
        NetworkProbe.classify([ConnectivityResult.ethernet]),
        QualityNetworkKind.wifi,
      );
      expect(
        NetworkProbe.classify([ConnectivityResult.vpn]),
        QualityNetworkKind.wifi,
      );
    });

    test('移动网络归为 mobile', () {
      expect(
        NetworkProbe.classify([ConnectivityResult.mobile]),
        QualityNetworkKind.mobile,
      );
    });

    test('Wi-Fi 与移动网络并存时以 Wi-Fi 为准', () {
      expect(
        NetworkProbe.classify([
          ConnectivityResult.mobile,
          ConnectivityResult.wifi,
        ]),
        QualityNetworkKind.wifi,
      );
    });

    test('none 或空列表归为 none', () {
      expect(
        NetworkProbe.classify([ConnectivityResult.none]),
        QualityNetworkKind.none,
      );
      expect(NetworkProbe.classify([]), QualityNetworkKind.none);
    });
  });
}
