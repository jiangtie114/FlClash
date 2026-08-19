import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/manager/windows_mobile_hotspot_detector.dart';
import 'package:path/path.dart';

class WindowsMobileHotspotDiagnostics {
  static const _maxAge = Duration(days: 7);
  static const _maxFiles = 10;
  static const _maxFileBytes = 2 * 1024 * 1024;

  Future<void> _writeQueue = Future.value();
  DateTime? _lastCleanup;

  Future<void> initialize() {
    return _enqueue(() async {
      final directory = await _directory();
      await _cleanup(directory, force: true);
    });
  }

  Future<void> recordProbe(
    WindowsMobileHotspotProbe probe, {
    required String reason,
  }) {
    return recordEvent('hotspot_probe', {
      'reason': reason,
      ...probe.toJson(),
    });
  }

  Future<void> recordEvent(String event, Map<String, dynamic> data) {
    return _enqueue(() async {
      final directory = await _directory();
      final now = DateTime.now();
      final file = await _getWritableFile(directory, now);
      final record = <String, dynamic>{
        'timestamp': now.toIso8601String(),
        'event': event,
        ...data,
      };
      await file.writeAsString(
        '${jsonEncode(record)}\n',
        mode: FileMode.append,
        flush: true,
      );
      await _cleanup(directory);
    });
  }

  Future<File> _getWritableFile(Directory directory, DateTime now) async {
    final current = File(join(directory.path, _fileName(now)));
    if (await current.exists() && await current.length() >= _maxFileBytes) {
      final rotated = File(
        join(
          directory.path,
          'hotspot-diagnostics-${_datePart(now)}-${now.millisecondsSinceEpoch}.jsonl',
        ),
      );
      await current.rename(rotated.path);
    }
    return current;
  }

  Future<Directory> _directory() async {
    final directory = Directory(
      join(await appPath.homeDirPath, 'diagnostics'),
    );
    await directory.create(recursive: true);
    return directory;
  }

  Future<void> _cleanup(Directory directory, {bool force = false}) async {
    final now = DateTime.now();
    if (!force &&
        _lastCleanup != null &&
        now.difference(_lastCleanup!) < const Duration(hours: 1)) {
      return;
    }
    _lastCleanup = now;
    final files = <File>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File &&
          basename(entity.path).startsWith('hotspot-diagnostics-') &&
          entity.path.endsWith('.jsonl')) {
        files.add(entity);
      }
    }
    for (final file in files) {
      if (now.difference(await file.lastModified()) > _maxAge) {
        await file.safeDelete();
      }
    }
    final remaining = <File>[];
    for (final file in files) {
      if (await file.exists()) remaining.add(file);
    }
    remaining.sort(
      (left, right) => right.lastModifiedSync().compareTo(
        left.lastModifiedSync(),
      ),
    );
    for (var index = _maxFiles; index < remaining.length; index++) {
      await remaining[index].safeDelete();
    }
  }

  Future<void> _enqueue(Future<void> Function() task) {
    _writeQueue = _writeQueue.then((_) async {
      try {
        await task();
      } catch (error) {
        commonPrint.log(
          'hotspot diagnostics failed: $error',
          logLevel: LogLevel.warning,
        );
      }
    });
    return _writeQueue;
  }

  String _fileName(DateTime date) {
    return 'hotspot-diagnostics-${_datePart(date)}.jsonl';
  }

  String _datePart(DateTime date) {
    String pad(int value) => value.toString().padLeft(2, '0');
    return '${date.year}${pad(date.month)}${pad(date.day)}';
  }
}

final windowsMobileHotspotDiagnostics = WindowsMobileHotspotDiagnostics();
