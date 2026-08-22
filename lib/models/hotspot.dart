import 'clash_config.dart';

enum WindowsMobileHotspotConfigUpdateDecision {
  updateConfig,
  unchanged,
  unsupportedPlatform,
  tunDisabled,
  coreNotStarted,
}

WindowsMobileHotspotConfigUpdateDecision
decideWindowsMobileHotspotConfigUpdate({
  required bool previous,
  required bool active,
  required bool isWindows,
  required bool realTunEnabled,
  required bool isStart,
}) {
  if (previous == active) {
    return WindowsMobileHotspotConfigUpdateDecision.unchanged;
  }
  if (!isWindows) {
    return WindowsMobileHotspotConfigUpdateDecision.unsupportedPlatform;
  }
  if (!realTunEnabled) {
    return WindowsMobileHotspotConfigUpdateDecision.tunDisabled;
  }
  if (!isStart) {
    return WindowsMobileHotspotConfigUpdateDecision.coreNotStarted;
  }
  return WindowsMobileHotspotConfigUpdateDecision.updateConfig;
}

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
