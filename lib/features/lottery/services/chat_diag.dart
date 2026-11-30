import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:path_provider/path_provider.dart';

/// 发布包也能看的聊天诊断。logcat 搜 `[lt]`，同时追加到
/// 应用支持目录 `chat_diag/lt.log`。
class ChatDiag {
  ChatDiag._();

  static const _maxBytes = 1500 * 1024;
  static final List<String> _pending = [];
  static Timer? _flushTimer;
  static Future<void> _writing = Future<void>.value();
  static String? _filePath;
  static bool _framesOn = false;
  static DateTime _lastFrameAt = DateTime.now();
  static int _frameLogsThisSecond = 0;
  static int _frameLogSecond = 0;
  static String _lastLine = '';
  static DateTime _lastLineAt = DateTime.fromMillisecondsSinceEpoch(0);

  static String? get filePath => _filePath;

  /// 界面线程被堵住时，下一帧回调的间隔会变大。只记慢帧。
  static void startFrames() {
    if (_framesOn) return;
    _framesOn = true;
    _lastFrameAt = DateTime.now();
    SchedulerBinding.instance.addTimingsCallback(_onTimings);
    event('diag-on');
  }

  static void event(String name, [Map<String, Object?> fields = const {}]) {
    final now = DateTime.now();
    final clock = now.toIso8601String();
    final hhmmss = clock.length >= 23 ? clock.substring(11, 23) : clock;
    final buf = StringBuffer('[lt] ')
      ..write(hhmmss)
      ..write(' ')
      ..write(name);
    fields.forEach((key, value) {
      buf
        ..write(' ')
        ..write(key)
        ..write('=')
        ..write(value);
    });
    final line = buf.toString();
    if (name != 'frame' &&
        line == _lastLine &&
        now.difference(_lastLineAt).inMilliseconds < 500) {
      return;
    }
    if (name == 'frame') {
      final sec = now.millisecondsSinceEpoch ~/ 1000;
      if (sec != _frameLogSecond) {
        _frameLogSecond = sec;
        _frameLogsThisSecond = 0;
      }
      _frameLogsThisSecond++;
      if (_frameLogsThisSecond > 8) return;
    }
    _lastLine = line;
    _lastLineAt = now;
    debugPrint(line);
    _pending.add(line);
    _flushTimer ??= Timer(const Duration(milliseconds: 400), _flush);
  }

  static void _onTimings(List<FrameTiming> timings) {
    final now = DateTime.now();
    final gapMs = now.difference(_lastFrameAt).inMilliseconds;
    _lastFrameAt = now;
    var worstMs = 0;
    for (final timing in timings) {
      final ms = timing.totalSpan.inMilliseconds;
      if (ms > worstMs) worstMs = ms;
    }
    if (gapMs < 280 && worstMs < 48) return;
    event('frame', {'gapMs': gapMs, 'frameMs': worstMs, 'n': timings.length});
  }

  static void _flush() {
    _flushTimer = null;
    if (_pending.isEmpty) return;
    final batch = List<String>.of(_pending);
    _pending.clear();
    _writing = _writing.then((_) => _write(batch));
  }

  static Future<void> _write(List<String> batch) async {
    try {
      final file = await _logFile();
      if (file == null) return;
      final text = '${batch.join('\n')}\n';
      await file.writeAsString(text, mode: FileMode.append, flush: false);
      final length = await file.length();
      if (length <= _maxBytes) return;
      final raw = await file.readAsString();
      final keepFrom = raw.length > 400 * 1024 ? raw.length - 400 * 1024 : 0;
      final cut = raw.indexOf('\n', keepFrom);
      await file.writeAsString(raw.substring(cut < 0 ? keepFrom : cut + 1));
    } catch (error) {
      debugPrint('[lt] file-fail $error');
    }
  }

  static Future<File?> _logFile() async {
    if (_filePath != null) return File(_filePath!);
    try {
      final root = await getApplicationSupportDirectory();
      final dir = Directory('${root.path}/chat_diag');
      if (!await dir.exists()) await dir.create(recursive: true);
      final file = File('${dir.path}/lt.log');
      _filePath = file.path;
      event('diag-file', {'path': file.path});
      return file;
    } catch (error) {
      debugPrint('[lt] file-open $error');
      return null;
    }
  }
}
