import 'package:flutter/foundation.dart';

/// App environment — switch via --dart-define=APP_ENV=dev|test|pro
enum AppEnvironment {
  dev('dev', '瑞丰Dev'),
  test('test', '瑞丰Test'),
  pro('pro', '瑞丰');

  const AppEnvironment(this.key, this.appName);

  final String key;
  final String appName;

  static AppEnvironment fromKey(String? key) {
    return AppEnvironment.values.firstWhere(
      (e) => e.key == key,
      orElse: () => AppEnvironment.dev,
    );
  }
}

/// Environment config（业务 API/WS 可由 OSS 引导覆盖，包内不长期依赖写死源站）
class EnvConfig {
  EnvConfig._();

  static const _envKey = String.fromEnvironment('APP_ENV', defaultValue: 'dev');
  static const _localApi = String.fromEnvironment('LOCAL_API', defaultValue: '');
  static const _localWs = String.fromEnvironment('LOCAL_WS', defaultValue: '');

  static final AppEnvironment environment = AppEnvironment.fromKey(_envKey);

  /// OSS 引导成功后覆盖内置地址。生产环境拉不到 OSS 时保持空。
  static String? _apiBaseUrlOverride;
  static String? _wsBaseUrlOverride;
  static String? _authBaseUrlOverride;

  /// 本次启动已从 OSS 拿到 https/wss 线路。
  static bool get hasEndpoint =>
      _apiBaseUrlOverride != null && _wsBaseUrlOverride != null;

  /// 开发/测试拉不到 OSS 时仍走内置测试地址。正式包不拉 OSS。
  static bool get requestsAllowed => apiBaseUrl.isNotEmpty && wsBaseUrl.isNotEmpty;

  // 开发、测试走测试机。正式包只连盾返回的本机端口，这里的主机不是源站。
  static String get builtinApiBaseUrl {
    if (environment != AppEnvironment.pro && _localApi.isNotEmpty) {
      return _localApi;
    }
    return switch (environment) {
      AppEnvironment.dev => 'https://207.148.105.182/api/v1/b7rr3yvrvpu7j278j5',
      AppEnvironment.test => 'https://207.148.105.182/api/v1/b7rr3yvrvpu7j278j5',
      AppEnvironment.pro => 'https://127.0.0.1/api/v1/eybyqamwedxng8shw5vn',
    };
  }

  /// 正式包登录、注册、换证直连 Web 防火墙。不走游戏盾，不带客户端证。
  static String get builtinAuthBaseUrl => switch (environment) {
        AppEnvironment.pro =>
          'https://login.rfexample.com/api/v1/eybyqamwedxng8shw5vn',
        _ => builtinApiBaseUrl,
      };

  static String get builtinWsBaseUrl {
    if (environment != AppEnvironment.pro && _localWs.isNotEmpty) {
      return _localWs;
    }
    return switch (environment) {
      AppEnvironment.dev => 'wss://207.148.105.182/ws/v1/b7rr3yvrvpu7j278j5',
      AppEnvironment.test => 'wss://207.148.105.182/ws/v1/b7rr3yvrvpu7j278j5',
      AppEnvironment.pro => 'wss://127.0.0.1/ws/v1/eybyqamwedxng8shw5vn',
    };
  }

  /// HTTP API prefix (no trailing slash).
  static String get apiBaseUrl => _apiBaseUrlOverride ?? _fallbackApiBaseUrl;

  /// WebSocket prefix (no trailing slash).
  static String get wsBaseUrl => _wsBaseUrlOverride ?? _fallbackWsBaseUrl;

  /// 登录 / 换证。正式包固定走防火墙域名，不跟业务线路走。
  static String get authBaseUrl => environment == AppEnvironment.pro
      ? builtinAuthBaseUrl
      : _authBaseUrlOverride ?? _apiBaseUrlOverride ?? _fallbackApiBaseUrl;

  static String get _fallbackApiBaseUrl => builtinApiBaseUrl;

  static String get _fallbackWsBaseUrl => builtinWsBaseUrl;

  /// 下发的地址不是 https / wss 一律丢弃。生产不回退到包内地址。
  static void applyEndpoint({
    required String apiBaseUrl,
    required String wsBaseUrl,
    String? authBaseUrl,
  }) {
    _apiBaseUrlOverride = _secure(apiBaseUrl, 'https');
    _wsBaseUrlOverride = _secure(wsBaseUrl, 'wss');
    _authBaseUrlOverride = _secure(authBaseUrl, 'https');
  }

  static String? _secure(String? raw, String scheme) {
    final v = raw?.trim().replaceAll(RegExp(r'/+$'), '');
    if (v == null || v.isEmpty) return null;
    return v.toLowerCase().startsWith('$scheme://') ? v : null;
  }

  static void clearEndpointOverride() {
    _apiBaseUrlOverride = null;
    _wsBaseUrlOverride = null;
    _authBaseUrlOverride = null;
  }

  static const clientId = 'flyroom';

  static String get dingxiangAppId => switch (environment) {
        AppEnvironment.dev => 'dx_dev_app_id',
        AppEnvironment.test => 'dx_test_app_id',
        AppEnvironment.pro => 'dx_pro_app_id',
      };

  static bool get isDebug => environment != AppEnvironment.pro;

  /// 内置版本。是否要更新只和发布版本号按段比较，不看版本序号。
  static String get appVersion => '1.2';

  /// 与 pubspec 的构建号一致。更新判断不用它。
  static const int appVersionCode = 2;

  static const _gameWebUrl = String.fromEnvironment('GAME_WEB_URL', defaultValue: '');
  static const _gameApiUrl = String.fromEnvironment('GAME_API_URL', defaultValue: '');
  static String? _gameWebUrlOverride;
  static String? _gameHallCookie;
  static String? _gameHallCookieDomain;

  static const gameHallCookieName = 'vga';
  static String get gameHallCookie => _gameHallCookie?.trim() ?? '';
  static String get gameHallCookieDomain => _gameHallCookieDomain?.trim() ?? '';

  /// Cocos / 游戏 H5 地址。正式包由服务端 hallUrl 下发，不要 dart-define 写死源站。
  static String get gameWebUrl {
    final fromServer = _gameWebUrlOverride?.trim().replaceAll(RegExp(r'/+$'), '') ?? '';
    if (fromServer.isNotEmpty) return fromServer;
    return _gameWebUrl.trim().replaceAll(RegExp(r'/+$'), '');
  }

  static void applyGameHallUrl(String? raw) {
    final v = raw?.trim().replaceAll(RegExp(r'/+$'), '') ?? '';
    if (v.isEmpty) return;
    final uri = Uri.tryParse(v);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) return;
    // WebView 走 https 大厅，接口仍是本机 http；避免 ATS / 明文策略拦公网 http。
    _gameWebUrlOverride = uri.scheme == 'http'
        ? uri.replace(scheme: 'https').toString().replaceAll(RegExp(r'/+$'), '')
        : v;
  }

  static void applyGameHallAccess({
    String? url,
    String? cookie,
    String? cookieDomain,
  }) {
    applyGameHallUrl(url);
    final c = cookie?.trim() ?? '';
    var d = cookieDomain?.trim() ?? '';
    if (d.startsWith('.')) d = d.substring(1);
    if (c.isEmpty || d.isEmpty) {
      debugPrint('[vg-hall] grant skip ${hallAccessTrace()} rawUrl=$url rawDomain=$cookieDomain cookieLen=${c.length}');
      return;
    }
    _gameHallCookie = c;
    _gameHallCookieDomain = d;
    debugPrint('[vg-hall] grant ${hallAccessTrace()}');
  }

  /// 只打长度和过期时间，不打 HMAC。
  static String hallAccessTrace() {
    final c = gameHallCookie;
    final i = c.indexOf('.');
    final exp = i > 0 ? c.substring(0, i) : '';
    final builtin = _gameWebUrl.trim();
    final host = Uri.tryParse(gameWebUrl)?.host ?? '';
    return 'env=${environment.key} url=$gameWebUrl host=$host '
        'override=${_gameWebUrlOverride ?? ''} builtin=${builtin.isEmpty ? 'EMPTY' : builtin} '
        'cookieLen=${c.length} exp=$exp domain=$gameHallCookieDomain';
  }

  /// 游戏机 HTTP。WebView 注入为 __RF_API__。正式包走盾本机口，不用这个。
  static String get gameApiUrl {
    final v = _gameApiUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (v.isNotEmpty) return v;
    return isDebug ? 'http://127.0.0.1:8081' : '';
  }
}
