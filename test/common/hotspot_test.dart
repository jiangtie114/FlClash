import 'package:fl_clash/manager/windows_mobile_hotspot_detector.dart';
import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Windows hotspot config update decision', () {
    test('uses a targeted config update for both transition directions', () {
      for (final transition in [(false, true), (true, false)]) {
        final decision = decideWindowsMobileHotspotConfigUpdate(
          previous: transition.$1,
          active: transition.$2,
          isWindows: true,
          realTunEnabled: true,
          isStart: true,
        );

        expect(
          decision,
          WindowsMobileHotspotConfigUpdateDecision.updateConfig,
        );
      }
    });

    test('skips updates that cannot affect a running Windows TUN', () {
      expect(
        decideWindowsMobileHotspotConfigUpdate(
          previous: false,
          active: false,
          isWindows: true,
          realTunEnabled: true,
          isStart: true,
        ),
        WindowsMobileHotspotConfigUpdateDecision.unchanged,
      );
      expect(
        decideWindowsMobileHotspotConfigUpdate(
          previous: false,
          active: true,
          isWindows: false,
          realTunEnabled: true,
          isStart: true,
        ),
        WindowsMobileHotspotConfigUpdateDecision.unsupportedPlatform,
      );
      expect(
        decideWindowsMobileHotspotConfigUpdate(
          previous: false,
          active: true,
          isWindows: true,
          realTunEnabled: false,
          isStart: true,
        ),
        WindowsMobileHotspotConfigUpdateDecision.tunDisabled,
      );
      expect(
        decideWindowsMobileHotspotConfigUpdate(
          previous: false,
          active: true,
          isWindows: true,
          realTunEnabled: true,
          isStart: false,
        ),
        WindowsMobileHotspotConfigUpdateDecision.coreNotStarted,
      );
    });
  });

  test('disables DNS hijacking only while Windows hotspot is active', () {
    const tun = Tun(enable: true, dnsHijack: ['any:53']);

    final active = applyWindowsMobileHotspotDnsPolicy(
      tun,
      hotspotActive: true,
      isWindows: true,
    );
    expect(active.dnsHijack, isEmpty);

    final inactive = applyWindowsMobileHotspotDnsPolicy(
      tun,
      hotspotActive: false,
      isWindows: true,
    );
    expect(inactive.dnsHijack, ['any:53']);

    final otherPlatform = applyWindowsMobileHotspotDnsPolicy(
      tun,
      hotspotActive: true,
      isWindows: false,
    );
    expect(otherPlatform.dnsHijack, ['any:53']);
  });

  _diagnosticProbeTests();

  test('does not change DNS hijacking for a disabled TUN', () {
    const tun = Tun(enable: false, dnsHijack: ['any:53']);
    final result = applyWindowsMobileHotspotDnsPolicy(
      tun,
      hotspotActive: true,
      isWindows: true,
    );
    expect(result.dnsHijack, ['any:53']);
  });
}

void _diagnosticProbeTests() {
  test('parses hotspot probe diagnostics', () {
    final probe = WindowsMobileHotspotProbe.fromJson({
      'active': true,
      'serviceStatus': 'Running',
      'hotspotAdapters': [
        {'name': 'Local Area Connection* 10', 'status': 'Up'},
      ],
      'hotspotAddresses': [
        {'address': '192.168.137.1', 'ifIndex': 20},
      ],
      'tcpStateCounts': {'Established': 3, 'SynSent': 2},
      'synSent': [
        {'remoteAddress': '203.0.113.10', 'remotePort': 443},
      ],
    });

    expect(probe.active, isTrue);
    expect(probe.serviceStatus, 'Running');
    expect(probe.addresses.single['address'], '192.168.137.1');
    expect(probe.tcpStateCounts['SynSent'], 2);
    expect(probe.synSent.single['remotePort'], 443);
  });
}
