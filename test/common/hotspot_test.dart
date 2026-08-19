import 'package:fl_clash/models/models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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