import 'dart:async';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';

class WindowsHotspotIcsResponse {
  const WindowsHotspotIcsResponse({
    required this.success,
    required this.state,
    this.leaseId,
    this.tunGuid,
    this.tunInterfaceIndex,
    this.hotspotGuid,
    this.hotspotInterfaceIndex,
    this.error,
  });

  final bool success;
  final String state;
  final String? leaseId;
  final String? tunGuid;
  final int? tunInterfaceIndex;
  final String? hotspotGuid;
  final int? hotspotInterfaceIndex;
  final String? error;

  factory WindowsHotspotIcsResponse.fromJson(Map<String, dynamic> json) {
    return WindowsHotspotIcsResponse(
      success: json['success'] == true,
      state: json['state']?.toString() ?? 'unknown',
      leaseId: json['leaseId']?.toString(),
      tunGuid: json['tunGuid']?.toString(),
      tunInterfaceIndex: (json['tunInterfaceIndex'] as num?)?.toInt(),
      hotspotGuid: json['hotspotGuid']?.toString(),
      hotspotInterfaceIndex: (json['hotspotInterfaceIndex'] as num?)?.toInt(),
      error: json['error']?.toString(),
    );
  }
}

abstract interface class WindowsHotspotIcsClient {
  Future<Map<String, dynamic>> apply({required int appPid});

  Future<Map<String, dynamic>> heartbeat({required String leaseId});

  Future<Map<String, dynamic>> restore();
}

class RequestWindowsHotspotIcsClient implements WindowsHotspotIcsClient {
  const RequestWindowsHotspotIcsClient();

  @override
  Future<Map<String, dynamic>> apply({required int appPid}) {
    return request.applyWindowsHotspotIcs(appPid: appPid);
  }

  @override
  Future<Map<String, dynamic>> heartbeat({required String leaseId}) {
    return request.heartbeatWindowsHotspotIcs(leaseId: leaseId);
  }

  @override
  Future<Map<String, dynamic>> restore() {
    return request.restoreWindowsHotspotIcs();
  }
}

class WindowsHotspotIcsManager {
  WindowsHotspotIcsManager({
    WindowsHotspotIcsClient client = const RequestWindowsHotspotIcsClient(),
    Duration heartbeatInterval = const Duration(seconds: 5),
    Duration restoreRetryInterval = const Duration(seconds: 5),
    bool? isWindows,
  }) : _client = client,
       _heartbeatInterval = heartbeatInterval,
       _restoreRetryInterval = restoreRetryInterval,
       _isWindows = isWindows ?? Platform.isWindows;

  final WindowsHotspotIcsClient _client;
  final Duration _heartbeatInterval;
  final Duration _restoreRetryInterval;
  final bool _isWindows;
  Future<void> _queue = Future<void>.value();
  Timer? _heartbeatTimer;
  Timer? _applyRetryTimer;
  Timer? _restoreRetryTimer;
  String? _leaseId;
  bool _desiredActive = false;

  bool get active => _leaseId != null;

  Future<WindowsHotspotIcsResponse> apply() {
    return _enqueue(() async {
      _desiredActive = true;
      _applyRetryTimer?.cancel();
      _applyRetryTimer = null;
      _restoreRetryTimer?.cancel();
      _restoreRetryTimer = null;
      if (!_isWindows) {
        return const WindowsHotspotIcsResponse(
          success: true,
          state: 'unsupported',
        );
      }
      final response = WindowsHotspotIcsResponse.fromJson(
        await _client.apply(appPid: pid),
      );
      if (!response.success || response.leaseId == null) {
        _stopHeartbeat();
        _scheduleApplyRetry();
        return response;
      }
      _leaseId = response.leaseId;
      _startHeartbeat();
      return response;
    });
  }

  Future<WindowsHotspotIcsResponse> restore() {
    _desiredActive = false;
    _applyRetryTimer?.cancel();
    _applyRetryTimer = null;
    _stopHeartbeat();
    return _enqueue(_restoreOnce);
  }

  Future<WindowsHotspotIcsResponse> _restoreOnce() async {
    if (!_isWindows) {
      return const WindowsHotspotIcsResponse(
        success: true,
        state: 'unsupported',
      );
    }
    try {
      final response = WindowsHotspotIcsResponse.fromJson(
        await _client.restore(),
      );
      if (response.success && response.state == 'inactive') {
        _leaseId = null;
        _restoreRetryTimer?.cancel();
        _restoreRetryTimer = null;
      } else {
        _scheduleRestoreRetry();
      }
      return response;
    } catch (error) {
      _scheduleRestoreRetry();
      return WindowsHotspotIcsResponse(
        success: false,
        state: 'error',
        error: error.toString(),
      );
    }
  }

  void _startHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _scheduleHeartbeat();
  }

  void _scheduleHeartbeat() {
    if (_heartbeatTimer != null || !_desiredActive || _leaseId == null) return;
    _heartbeatTimer = Timer(_heartbeatInterval, () {
      _heartbeatTimer = null;
      unawaited(
        _enqueue(() async {
          await _heartbeat();
          _scheduleHeartbeat();
        }),
      );
    });
  }

  Future<WindowsHotspotIcsResponse> _heartbeat() async {
    final leaseId = _leaseId;
    if (leaseId == null) {
      return const WindowsHotspotIcsResponse(
        success: true,
        state: 'inactive',
      );
    }
    try {
      final response = WindowsHotspotIcsResponse.fromJson(
        await _client.heartbeat(leaseId: leaseId),
      );
      if (!response.success) {
        commonPrint.log(
          'windows hotspot ICS heartbeat failed: ${response.error}',
          logLevel: LogLevel.warning,
        );
        return await _reapplyAfterLeaseLoss(response);
      }
      return response;
    } catch (error) {
      commonPrint.log(
        'windows hotspot ICS heartbeat error: $error',
        logLevel: LogLevel.warning,
      );
      return WindowsHotspotIcsResponse(
        success: false,
        state: 'error',
        error: error.toString(),
      );
    }
  }

  Future<WindowsHotspotIcsResponse> _reapplyAfterLeaseLoss(
    WindowsHotspotIcsResponse heartbeatResponse,
  ) async {
    if (!_desiredActive) return heartbeatResponse;
    try {
      final response = WindowsHotspotIcsResponse.fromJson(
        await _client.apply(appPid: pid),
      );
      if (response.success && response.leaseId != null) {
        _leaseId = response.leaseId;
        _applyRetryTimer?.cancel();
        _applyRetryTimer = null;
      }
      return response;
    } catch (error) {
      commonPrint.log(
        'windows hotspot ICS lease reacquire error: $error',
        logLevel: LogLevel.warning,
      );
      return WindowsHotspotIcsResponse(
        success: false,
        state: 'error',
        error: error.toString(),
      );
    }
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
  }

  void _scheduleRestoreRetry() {
    _restoreRetryTimer ??= Timer(_restoreRetryInterval, () {
      _restoreRetryTimer = null;
      unawaited(_enqueue(_restoreOnce));
    });
  }

  void _scheduleApplyRetry() {
    if (!_desiredActive) return;
    _applyRetryTimer ??= Timer(_restoreRetryInterval, () {
      _applyRetryTimer = null;
      unawaited(_enqueue(_retryApplyOnce));
    });
  }

  Future<void> _retryApplyOnce() async {
    if (!_desiredActive) return;
    try {
      final response = WindowsHotspotIcsResponse.fromJson(
        await _client.apply(appPid: pid),
      );
      if (response.success && response.leaseId != null) {
        _leaseId = response.leaseId;
        _startHeartbeat();
        return;
      }
    } catch (error) {
      commonPrint.log(
        'windows hotspot ICS apply retry error: $error',
        logLevel: LogLevel.warning,
      );
    }
    _scheduleApplyRetry();
  }

  Future<T> _enqueue<T>(Future<T> Function() operation) async {
    final previous = _queue;
    final completer = Completer<void>();
    _queue = completer.future;
    try {
      await previous.catchError((Object _) {});
      return await operation();
    } finally {
      completer.complete();
    }
  }

  void dispose() {
    _desiredActive = false;
    _stopHeartbeat();
    _applyRetryTimer?.cancel();
    _applyRetryTimer = null;
    _restoreRetryTimer?.cancel();
    _restoreRetryTimer = null;
  }
}

final windowsHotspotIcsManager = WindowsHotspotIcsManager();
