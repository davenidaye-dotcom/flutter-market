import 'dart:async';
import 'dart:isolate';

import '../../../data/models/chat_message_model.dart';
import '../utils/chat_timeline.dart';
import 'chat_timeline_codec.dart';

/// 超过 [syncLimit] 条时，用一条常驻 isolate 跑 [buildChatTimeline]。
/// 40 条及以下仍在调用方同步排，避免小列表多一次线程切换。
class ChatTimelineSorter {
  ChatTimelineSorter._();

  static const syncLimit = 40;
  static final ChatTimelineSorter instance = ChatTimelineSorter._();

  final _host = _TimelineSortHost();

  static Future<List<ChatMessageModel>> sort(
    List<ChatMessageModel> messages, {
    required String gameId,
  }) {
    if (messages.length <= syncLimit) {
      return Future<List<ChatMessageModel>>.value(
        buildChatTimeline(
          messages,
          gameId: gameId,
          syntheticSeals: true,
        ),
      );
    }
    return instance._host.sort(messages, gameId: gameId);
  }
}

class _TimelineSortHost {
  SendPort? _port;
  SendPort? _replyPort;
  Future<void>? _starting;
  int _next = 0;
  final _pending = <int, Completer<List<Map<String, dynamic>>>>{};

  Future<List<ChatMessageModel>> sort(
    List<ChatMessageModel> messages, {
    required String gameId,
  }) async {
    await _ensure();
    final id = _next++;
    final done = Completer<List<Map<String, dynamic>>>();
    _pending[id] = done;
    final encoded = await _encodeMessages(messages);
    _port!.send(<String, Object?>{
      'id': id,
      'gameId': gameId,
      'messages': encoded,
      'reply': _replyPort,
    });
    final maps = await done.future;
    return _decodeMessages(maps);
  }

  /// 整表编码让出界面线程，切彩种和翻历史时倒计时还能走。
  Future<List<Map<String, dynamic>>> _encodeMessages(
    List<ChatMessageModel> messages,
  ) async {
    if (messages.length <= ChatTimelineSorter.syncLimit) {
      return <Map<String, dynamic>>[
        for (final message in messages) timelineMessageToJson(message),
      ];
    }
    final out = <Map<String, dynamic>>[];
    const step = 12;
    for (var i = 0; i < messages.length; i += step) {
      final end = i + step < messages.length ? i + step : messages.length;
      for (var j = i; j < end; j++) {
        out.add(timelineMessageToJson(messages[j]));
      }
      await Future<void>.delayed(Duration.zero);
    }
    return out;
  }

  Future<List<ChatMessageModel>> _decodeMessages(
    List<Map<String, dynamic>> maps,
  ) async {
    if (maps.length <= ChatTimelineSorter.syncLimit) {
      return <ChatMessageModel>[
        for (final json in maps) ?messageFromTimelineJson(json),
      ];
    }
    final out = <ChatMessageModel>[];
    const step = 12;
    for (var i = 0; i < maps.length; i += step) {
      final end = i + step < maps.length ? i + step : maps.length;
      for (var j = i; j < end; j++) {
        final message = messageFromTimelineJson(maps[j]);
        if (message != null) out.add(message);
      }
      await Future<void>.delayed(Duration.zero);
    }
    return out;
  }

  Future<void> _ensure() {
    if (_port != null && _replyPort != null) return Future<void>.value();
    return _starting ??= _boot();
  }

  Future<void> _boot() async {
    final ready = ReceivePort();
    try {
      await Isolate.spawn(timelineSortMain, ready.sendPort);
      final send = await ready.first as SendPort;
      final replies = ReceivePort();
      replies.listen((message) {
        if (message is! Map) return;
        final map = Map<String, dynamic>.from(message);
        final id = map['id'];
        if (id is! int) return;
        final waiter = _pending.remove(id);
        if (waiter == null) return;
        final items = map['messages'];
        if (items is! List) {
          waiter.complete(const <Map<String, dynamic>>[]);
          return;
        }
        waiter.complete(<Map<String, dynamic>>[
          for (final item in items)
            if (item is Map) Map<String, dynamic>.from(item),
        ]);
      });
      _replyPort = replies.sendPort;
      _port = send;
    } catch (error, stack) {
      for (final waiter in _pending.values) {
        if (!waiter.isCompleted) waiter.completeError(error, stack);
      }
      _pending.clear();
      _starting = null;
      rethrow;
    } finally {
      ready.close();
    }
  }
}

/// 常驻 isolate：只跑时间线排序，不碰期次帧。
void timelineSortMain(SendPort host) {
  final incoming = ReceivePort();
  host.send(incoming.sendPort);
  incoming.listen((message) {
    if (message is! Map) return;
    final map = Map<String, dynamic>.from(message);
    final reply = map['reply'];
    if (reply is! SendPort) return;
    final sorted = buildTimelinePayload(<String, dynamic>{
      'gameId': map['gameId'],
      'messages': map['messages'],
    });
    reply.send(<String, Object?>{
      'id': map['id'],
      'messages': sorted,
    });
  });
}
