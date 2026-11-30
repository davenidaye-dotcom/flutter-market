import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../../config/env/env_config.dart';
import '../../../core/network/session_store.dart';
import '../../../core/security/shield_gate.dart';

/// 网页里的 fetch 不能带 Host，云盾入口按 www.vg-game.com 分发，OPTIONS 会 405。
/// 登录和 WebSocket 改由 App 发出，和划转页同一条通道。
class HallChannel {
  HallChannel(this._controller, this._apiBase, {this.onBoot});

  final WebViewController _controller;
  final String _apiBase;
  final void Function(int pct, bool ready, [String? fail])? onBoot;
  final Dio _dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 8),
      receiveTimeout: const Duration(seconds: 12),
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
    ),
  );
  WebSocket? _ws;
  StreamSubscription<dynamic>? _sub;
  var _closed = false;
  var _wsEnded = false;

  Future<void> attach() {
    return _controller.addJavaScriptChannel(
      'VgHall',
      onMessageReceived: (message) {
        unawaited(_onMessage(message.message));
      },
    );
  }

  void close() {
    _closed = true;
    unawaited(_sub?.cancel());
    unawaited(_ws?.close());
    _ws = null;
  }

  Future<void> _onMessage(String raw) async {
    if (_closed) return;
    Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final kind = '${decoded['k'] ?? ''}';
    if (kind == 'fail') {
      onBoot?.call(0, false, '${decoded['msg'] ?? ''}');
      return;
    }
    if (kind == 'boot' || kind == 'ready') {
      final pct = int.tryParse('${decoded['pct']}') ?? 0;
      onBoot?.call(pct, kind == 'ready');
      return;
    }
    if (kind == 'http') {
      await _http(decoded);
    } else if (kind == 'ws-open') {
      await _openSocket();
    } else if (kind == 'ws-send') {
      _sendSocket('${decoded['data'] ?? ''}');
    } else if (kind == 'ws-close') {
      await _ws?.close();
    }
  }

  Future<void> _http(Map<dynamic, dynamic> msg) async {
    final id = '${msg['id'] ?? ''}';
    final method = '${msg['method'] ?? 'GET'}'.toUpperCase();
    final path = '${msg['path'] ?? ''}';
    if (id.isEmpty || !_allowed(path) || (method != 'GET' && method != 'POST')) {
      await _reply(id, 0, '');
      return;
    }
    final token = '${msg['token'] ?? ''}'.trim().isNotEmpty
        ? '${msg['token']}'.trim()
        : (SessionStore.instance.accessToken?.trim() ?? '');
    final room = SessionStore.instance.roomId?.trim() ?? '';
    final headers = <String, dynamic>{
      if (method == 'POST') 'Content-Type': 'application/json',
      if (token.isNotEmpty) 'Authorization': token.startsWith('Bearer ') ? token : 'Bearer $token',
      if (room.isNotEmpty) 'X-Room-Id': room,
    };
    ShieldGate.attachGameRuleHost(headers);
    try {
      final res = await _dio.request<String>(
        '$_apiBase$path',
        data: method == 'POST' ? msg['body'] : null,
        options: Options(method: method, headers: headers),
      );
      final body = res.data ?? '';
      var code = '';
      var bizMsg = '';
      try {
        final parsed = jsonDecode(body);
        if (parsed is Map) {
          code = '${parsed['code'] ?? ''}';
          bizMsg = '${parsed['msg'] ?? ''}';
        }
      } catch (_) {}
      debugPrint('[vg-hall] bridge $method $path http=${res.statusCode} code=$code msg=$bizMsg');
      await _reply(id, res.statusCode ?? 0, body);
    } catch (e) {
      debugPrint('[vg-hall] bridge $method $path fail $e');
      await _reply(id, 0, '');
    }
  }

  bool _allowed(String path) => path.startsWith('/api/') && !path.contains('..');

  Future<void> _openSocket() async {
    await _sub?.cancel();
    await _ws?.close();
    _sub = null;
    _ws = null;
    _wsEnded = false;
    final api = Uri.tryParse(_apiBase);
    if (api == null || api.port == 0) {
      await _emit('close');
      return;
    }
    try {
      final WebSocket ws;
      if (EnvConfig.environment == AppEnvironment.pro) {
        final client = HttpClient();
        client.findProxy = (_) => 'DIRECT';
        client.connectionFactory = (uri, proxyHost, proxyPort) {
          final host = api.host == 'localhost' || api.host == '127.0.0.1'
              ? InternetAddress.loopbackIPv4
              : InternetAddress(api.host);
          return Socket.startConnect(host, api.port);
        };
        ws = await WebSocket.connect('ws://${ShieldGate.gameRuleHost}/ws', customClient: client);
      } else {
        final scheme = api.scheme == 'https' ? 'wss' : 'ws';
        ws = await WebSocket.connect('$scheme://${api.host}:${api.port}/ws');
      }
      if (_closed) {
        await ws.close();
        return;
      }
      _ws = ws;
      _sub = ws.listen(
        (data) {
          final bytes = data is String ? utf8.encode(data) : (data as List<int>);
          unawaited(_emit('message', base64Encode(bytes)));
        },
        onError: (Object e) {
          debugPrint('[vg-hall] ws fail $e');
          unawaited(_endSocket());
        },
        onDone: () {
          unawaited(_endSocket());
        },
      );
      debugPrint('[vg-hall] ws open');
      await _emit('open');
    } catch (e) {
      debugPrint('[vg-hall] ws fail $e');
      await _endSocket();
    }
  }

  void _sendSocket(String data) {
    final ws = _ws;
    if (ws == null || data.isEmpty) return;
    try {
      ws.add(base64Decode(data));
    } catch (e) {
      debugPrint('[vg-hall] ws send fail $e');
    }
  }

  Future<void> _endSocket() async {
    if (_wsEnded) return;
    _wsEnded = true;
    await _emit('close');
  }

  Future<void> _reply(String id, int status, String body) async {
    final script = 'window.__vgReply&&window.__vgReply(${jsonEncode(id)},$status,${jsonEncode(body)})';
    try {
      await _controller.runJavaScript(script);
    } catch (e) {
      debugPrint('[vg-hall] bridge reply fail $e');
    }
  }

  Future<void> _emit(String event, [String data = '']) {
    if (_closed) return Future<void>.value();
    final script = data.isEmpty
        ? 'window.__vgWs&&window.__vgWs(${jsonEncode(event)})'
        : 'window.__vgWs&&window.__vgWs(${jsonEncode(event)},${jsonEncode(data)})';
    return _controller.runJavaScript(script);
  }
}
