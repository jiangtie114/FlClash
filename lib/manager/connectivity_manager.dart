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
  static const _transitionDiagnosticDelays = [
    Duration(seconds: 3),
    Duration(seconds: 10),
    Duration(seconds: 30),
  ];

  late StreamSubscription subscription;
  Timer? _hotspotTimer;
  final List<Timer> _transitionDiagnosticTimers = [];
  bool? _hotspotActive;
  bool? _hotspotCandidate;
  int _hotspotCandidateCount = 0;
  bool _hotspotProbeRunning = false;
  DateTime? _lastDiagnosticProbeAt;
  final _hotspotDetector = const WindowsMobileHotspotDetector();
  Future<void> _diagnosticProbeQueue = Future<void>.value();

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
      final hadConfirmedState = _hotspotActive != null;
      _hotspotActive = active;
      if (hadConfirmedState) {
        _scheduleTransitionDiagnostics(active);
      }
      await widget.onWindowsMobileHotspotChanged?.call(active);
    } finally {
      _hotspotProbeRunning = false;
    }
  }

  Future<void> _recordHotspotProbe(
    WindowsMobileHotspotProbe probe, {
    required String reason,
  }) {
    return _enqueueDiagnosticProbe(
      reason: reason,
      fallbackProbe: probe,
    );
  }

  void _scheduleTransitionDiagnostics(bool active) {
    for (final timer in _transitionDiagnosticTimers) {
      timer.cancel();
    }
    _transitionDiagnosticTimers.clear();
    for (final delay in _transitionDiagnosticDelays) {
      _transitionDiagnosticTimers.add(
        Timer(delay, () {
          if (!mounted) return;
          unawaited(
            _recordHotspotSnapshot(
              reason:
                  'transition_${active ? 'active' : 'inactive'}_${delay.inSeconds}s',
            ),
          );
        }),
      );
    }
  }

  Future<void> _recordHotspotSnapshot({required String reason}) {
    return _enqueueDiagnosticProbe(reason: reason);
  }

  Future<void> _enqueueDiagnosticProbe({
    required String reason,
    WindowsMobileHotspotProbe? fallbackProbe,
  }) {
    _diagnosticProbeQueue = _diagnosticProbeQueue
        .catchError((Object _) {})
        .then((_) async {
          if (!mounted) return;
          final detailedProbe = await _hotspotDetector.probe(
            includeDiagnostics: true,
          );
          await windowsMobileHotspotDiagnostics.recordProbe(
            detailedProbe.error == null
                ? detailedProbe
                : fallbackProbe ?? detailedProbe,
            reason: reason,
          );
        });
    return _diagnosticProbeQueue;
  }

  @override
  void dispose() {
    subscription.cancel();
    _hotspotTimer?.cancel();
    for (final timer in _transitionDiagnosticTimers) {
      timer.cancel();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
