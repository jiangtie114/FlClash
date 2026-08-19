import 'dart:async';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/manager/windows_mobile_hotspot_detector.dart';
import 'package:fl_clash/manager/windows_mobile_hotspot_diagnostics.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/material.dart';
import 'package:wifi_ssid/wifi_ssid.dart';

class ConnectivityManager extends StatefulWidget {
  final Function(List<ConnectivityResult> results)? onConnectivityChanged;
  final FutureOr<void> Function(bool active)?
      onWindowsMobileHotspotChanged;
  final Widget child;

  const ConnectivityManager({
    super.key,
    this.onConnectivityChanged,
    this.onWindowsMobileHotspotChanged,
    required this.child,
  });

  @override
  State<ConnectivityManager> createState() => _ConnectivityManagerState();
}

class _ConnectivityManagerState extends State<ConnectivityManager> {
  late StreamSubscription subscription;
  Timer? _hotspotTimer;
  bool? _hotspotActive;
  bool? _hotspotCandidate;
  int _hotspotCandidateCount = 0;
  bool _hotspotProbeRunning = false;
  DateTime? _lastDiagnosticProbeAt;
  final _hotspotDetector = const WindowsMobileHotspotDetector();

  @override
  void initState() {
    super.initState();
    subscription = Connectivity().onConnectivityChanged.listen((results) {
      if (results.contains(ConnectivityResult.wifi)) {
        WifiSsidManager.instance.getSsid().then((ssid) {
          globalState.container.read(currentSSIDProvider.notifier).value = ssid;
          commonPrint.log('Wi-fi SSID: $ssid ', logLevel: LogLevel.info);
        });
      } else {
        globalState.container.read(currentSSIDProvider.notifier).value = null;
      }
      if (widget.onConnectivityChanged != null) {
        widget.onConnectivityChanged!(results);
      }
    });
    if (Platform.isWindows) {
      unawaited(windowsMobileHotspotDiagnostics.initialize());
      unawaited(_pollWindowsMobileHotspot());
      _hotspotTimer = Timer.periodic(
        const Duration(seconds: 3),
        (_) => unawaited(_pollWindowsMobileHotspot()),
      );
    }
  }

  Future<void> _pollWindowsMobileHotspot() async {
    if (_hotspotProbeRunning || !mounted) return;
    _hotspotProbeRunning = true;
    try {
      final probe = await _hotspotDetector.probe();
      final active = probe.active;
      final now = DateTime.now();
      final candidateChanged = _hotspotCandidate != active;
      if (candidateChanged ||
          (active &&
              (_lastDiagnosticProbeAt == null ||
                  now.difference(_lastDiagnosticProbeAt!) >=
                      const Duration(seconds: 30)))) {
        _lastDiagnosticProbeAt = now;
        unawaited(_recordHotspotProbe(
          probe,
          reason: candidateChanged ? 'candidate_changed' : 'periodic',
        ));
      }
      if (candidateChanged) {
        _hotspotCandidate = active;
        _hotspotCandidateCount = 1;
        return;
      }
      _hotspotCandidateCount++;
      if (_hotspotCandidateCount < 2 || _hotspotActive == active) return;
      _hotspotActive = active;
      await widget.onWindowsMobileHotspotChanged?.call(active);
    } finally {
      _hotspotProbeRunning = false;
    }
  }

  Future<void> _recordHotspotProbe(
    WindowsMobileHotspotProbe probe, {
    required String reason,
  }) async {
    final detailedProbe = await _hotspotDetector.probe(
      includeDiagnostics: true,
    );
    await windowsMobileHotspotDiagnostics.recordProbe(
      detailedProbe.error == null ? detailedProbe : probe,
      reason: reason,
    );
  }

  @override
  void dispose() {
    subscription.cancel();
    _hotspotTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
