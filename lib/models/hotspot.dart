import 'clash_config.dart';

Tun applyWindowsMobileHotspotDnsPolicy(
  Tun tun, {
  required bool hotspotActive,
  required bool isWindows,
}) {
  if (!isWindows || !hotspotActive || !tun.enable || tun.dnsHijack.isEmpty) {
    return tun;
  }

  return tun.copyWith(dnsHijack: const []);
}