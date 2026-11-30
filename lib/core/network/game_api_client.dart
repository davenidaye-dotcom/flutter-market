import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

import '../../config/env/env_config.dart';
import '../security/shield_gate.dart';
import 'api_exception.dart';
import 'session_store.dart';

/// 游戏机 HTTP。Token 走 Authorization，房间走 X-Room-Id，不进 URL。
class GameApiClient {
  GameApiClient._() {
    _dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 8),
        receiveTimeout: const Duration(seconds: 12),
        headers: {'Content-Type': 'application/json'},
      ),
    );
  }

  static final GameApiClient instance = GameApiClient._();
  late final Dio _dio;

  Future<String> _base() async {
    if (EnvConfig.environment == AppEnvironment.pro) {
      final url = ShieldGate.gameHttpUrl(await ShieldGate.gameLocalEndpoint());
      if (url == null) {
        throw const ApiException(message: '游戏通道未就绪');
      }
      return url;
    }
    final v = EnvConfig.gameApiUrl.trim();
    if (v.isEmpty) {
      throw const ApiException(message: '游戏地址未配置');
    }
    return v;
  }

  Future<dynamic> get(String path, {String? roomId}) => _send('GET', path, roomId: roomId);

  Future<dynamic> post(String path, Map<String, dynamic> data, {String? roomId}) =>
      _send('POST', path, data: data, roomId: roomId);

  Future<dynamic> _send(String method, String path, {Map<String, dynamic>? data, String? roomId}) async {
    var token = SessionStore.instance.accessToken?.trim() ?? '';
    if (token.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      token = SessionStore.instance.accessToken?.trim() ?? '';
    }
    final requested = (roomId ?? SessionStore.instance.roomId ?? '').trim();
    final room = SessionStore.instance.numericForRoute(requested)
            ?? SessionStore.instance.roomId?.trim()
            ?? requested;
    if (token.isEmpty) {
      debugPrint('[vg-hall] wallet $method $path no-token room=$room');
      throw const ApiException(message: '请重新进入', bizCode: 'NO_TOKEN');
    }
    final base = await _base();
    final headers = <String, dynamic>{
      'Authorization': token.startsWith('Bearer ') ? token : 'Bearer $token',
      if (room.isNotEmpty) 'X-Room-Id': room,
    };
    ShieldGate.attachGameRuleHost(headers);
    try {
      final res = await _dio.request<dynamic>(
        '$base$path',
        data: data,
        options: Options(
          method: method,
          headers: headers,
        ),
      );
      return _unwrap(res.data, method, path, token.length, room);
    } on DioException catch (e) {
      debugPrint('[vg-hall] wallet $method $path dio ${e.response?.statusCode} ${e.message} room=$room tokenLen=${token.length}');
      final data = e.response?.data;
      if (data is Map) {
        final msg = '${data['msg'] ?? data['message'] ?? ''}'.trim();
        final code = data['code'];
        if (msg.isNotEmpty) {
          throw ApiException(
            message: msg,
            code: code is int ? code : int.tryParse('$code'),
          );
        }
      }
      throw ApiException.fromDio(e);
    }
  }

  dynamic _unwrap(dynamic data, String method, String path, int tokenLen, String room) {
    if (data is! Map) return data;
    final code = data['code'];
    final ok = code == 0 || code == 200;
    if (!ok) {
      final msg = '${data['msg'] ?? '游戏机拒绝'}';
      debugPrint('[vg-hall] wallet $method $path code=$code msg=$msg room=$room tokenLen=$tokenLen');
      throw ApiException(
        message: msg,
        code: code is int ? code : int.tryParse('$code'),
      );
    }
    return data['data'];
  }
}
