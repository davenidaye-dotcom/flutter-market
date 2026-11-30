import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'hall_channel.dart';
import '../../../config/env/env_config.dart';
import '../../../config/theme/app_colors.dart';
import '../../../core/network/session_store.dart';
import '../../../core/security/shield_gate.dart';
import '../../../shared/widgets/app_back.dart';

/// 打开 Cocos / 游戏 H5。Token 只走请求头和 JS 注入，不进 URL。
class GameWebViewPage extends StatefulWidget {
  const GameWebViewPage({super.key, required this.roomId});

  final String roomId;

  @override
  State<GameWebViewPage> createState() => _GameWebViewPageState();
}

class _GameWebViewPageState extends State<GameWebViewPage> {
  WebViewController? _controller;
  HallChannel? _hall;
  var _ready = false;
  var _cover = true;
  var _pct = 0;
  var _sawChannel = false;
  var _hallScene = false;
  String? _error;
  Timer? _creep;

  void _onBoot(int pct, bool ready, [String? fail]) {
    _sawChannel = true;
    if (fail != null && fail.isNotEmpty) {
      _creep?.cancel();
      debugPrint('[vg-hall] boot fail $fail');
      if (!mounted) return;
      setState(() => _error = fail);
      return;
    }
    _bump(pct, ready: ready);
  }

  void _bump(int pct, {bool ready = false}) {
    if (!mounted || !_cover) return;
    final next = ready ? 100 : pct.clamp(0, 99);
    if (!ready && next <= _pct) return;
    debugPrint('[vg-hall] pace $next ready=$ready');
    setState(() => _pct = next);
    if (!ready) return;
    _creep?.cancel();
    Future<void>.delayed(const Duration(milliseconds: 280), () {
      if (mounted) setState(() => _cover = false);
    });
  }

  void _onConsoleLine(String line) {
    if (line.contains('LoadScene') && line.contains('Boot')) _bump(58);
    if (line.contains('[vg-boot] frames')) _bump(86);
    if (line.contains('[vg-boot] hall ready') || line.contains('[vg-boot] fail')) return;
    if (!line.contains('LoadScene Hall')) return;
    _hallScene = true;
    _bump(80);
  }

  String get _token => SessionStore.instance.accessToken?.trim() ?? '';

  String get _roomId {
    final id = SessionStore.instance.roomId?.trim();
    if (id != null && id.isNotEmpty) return id;
    return widget.roomId.trim();
  }

  String get _gameUrl => EnvConfig.gameWebUrl;

  Future<String> _apiUrl() async {
    if (EnvConfig.environment == AppEnvironment.pro) {
      return ShieldGate.gameHttpUrl(await ShieldGate.gameLocalEndpoint()) ?? '';
    }
    return EnvConfig.gameApiUrl;
  }

  @override
  void initState() {
    super.initState();
    _creep = Timer.periodic(const Duration(milliseconds: 900), (_) {
      if (!mounted || !_cover || _sawChannel) return;
      final cap = _hallScene ? 96 : 68;
      if (_pct < cap) _bump(_pct + 2);
    });
    _lockLandscape();
    _boot();
  }

  @override
  void dispose() {
    _creep?.cancel();
    _hall?.close();
    _unlockPortrait();
    super.dispose();
  }

  Future<void> _lockLandscape() async {
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
  }

  Future<void> _unlockPortrait() async {
    await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    await SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
    ]);
  }

  Future<void> _boot() async {
    debugPrint('[vg-hall] boot ${EnvConfig.hallAccessTrace()} tokenLen=${_token.length}');
    if (_token.isEmpty) {
      debugPrint('[vg-hall] abort no-token');
      setState(() => _error = '请重新进入房间后再开始游戏');
      return;
    }
    if (_gameUrl.isEmpty) {
      debugPrint('[vg-hall] abort empty-url');
      setState(() => _error = '游戏地址未配置');
      return;
    }
    final uri = Uri.tryParse(_gameUrl);
    if (uri == null || !uri.hasScheme) {
      debugPrint('[vg-hall] abort bad-url $_gameUrl');
      setState(() => _error = '游戏地址不正确');
      return;
    }
    if (EnvConfig.environment == AppEnvironment.pro) {
      final cookie = EnvConfig.gameHallCookie;
      final domain = EnvConfig.gameHallCookieDomain;
      if (cookie.isEmpty || domain.isEmpty) {
        debugPrint('[vg-hall] abort no-cookie ${EnvConfig.hallAccessTrace()}');
        setState(() => _error = '游戏地址未配置');
        return;
      }
      await WebViewCookieManager().setCookie(
        WebViewCookie(
          name: EnvConfig.gameHallCookieName,
          value: cookie,
          domain: domain,
        ),
      );
      debugPrint('[vg-hall] cookie-set domain=$domain path=/');
    }
    final api = await _apiUrl();
    if (api.isEmpty) {
      debugPrint('[vg-hall] abort no-api');
      setState(() => _error = '游戏通道未就绪');
      return;
    }
    debugPrint('[vg-hall] api=$api load=$uri');
    final js = _injectJs(token: _token, roomId: _roomId, api: api);
    final controller = WebViewController();
    if (defaultTargetPlatform == TargetPlatform.android) {
      final android = controller.platform;
      if (android is AndroidWebViewController) {
        await android.setMixedContentMode(MixedContentMode.alwaysAllow);
      }
    }
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    final hall = HallChannel(controller, api, onBoot: _onBoot);
    await hall.attach();
    _hall = hall;
    await controller.setBackgroundColor(const Color(0xFF0B1C33));
    await controller.setOnConsoleMessage((msg) {
      final line = msg.message.replaceAll('\n', ' ');
      _onConsoleLine(line);
      if (line.length > 240) {
        debugPrint('[vg-hall] console ${msg.level.name} ${line.substring(0, 240)}');
      } else {
        debugPrint('[vg-hall] console ${msg.level.name} $line');
      }
    });
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: (req) {
          debugPrint('[vg-hall] nav main=${req.isMainFrame} ${req.url}');
          return NavigationDecision.navigate;
        },
        onUrlChange: (change) {
          debugPrint('[vg-hall] url ${change.url}');
        },
        onProgress: (progress) {
          _bump((progress * 0.3).round());
        },
        onPageStarted: (url) {
          debugPrint('[vg-hall] started $url');
          _run(controller, js);
        },
        onPageFinished: (url) {
          debugPrint('[vg-hall] finished $url');
          _run(controller, js);
          _inspect(controller, '0s');
          Future<void>.delayed(const Duration(seconds: 2), () {
            if (mounted) _inspect(controller, '2s');
          });
          Future<void>.delayed(const Duration(seconds: 6), () {
            if (mounted) _inspect(controller, '6s');
          });
        },
        onHttpError: (err) {
          debugPrint('[vg-hall] http ${err.response?.statusCode} ${err.request?.uri ?? err.response?.uri}');
        },
        onWebResourceError: (err) {
          debugPrint(
            '[vg-hall] resource code=${err.errorCode} type=${err.errorType} '
            'main=${err.isForMainFrame} url=${err.url} ${err.description}',
          );
        },
      ),
    );
    final load = uri.replace(
      queryParameters: {
        ...uri.queryParameters,
        'vg': DateTime.now().millisecondsSinceEpoch.toString(),
      },
    );
    await controller.loadRequest(load);
    debugPrint('[vg-hall] loadRequest $load');
    if (!mounted) return;
    setState(() {
      _controller = controller;
      _ready = true;
    });
    await _run(controller, js);
  }

  Future<void> _run(WebViewController controller, String js) async {
    try {
      await controller.runJavaScript(js);
    } catch (e) {
      debugPrint('[vg-hall] inject fail $e');
    }
  }

  Future<void> _inspect(WebViewController controller, String tag) async {
    const probe =
        '(function(){var canv=document.querySelectorAll("canvas");var sizes=[];'
        'for(var i=0;i<canv.length;i++)sizes.push(canv[i].width+"x"+canv[i].height);'
        'var fails=(window.__RF_FAILS__||[]).slice(0,24).join("|");'
        'var t=(document.body&&(document.body.innerText||document.body.textContent)||"").replace(/\\s+/g," ").slice(0,120);'
        'return "api="+(window.__RF_API__||"")+" tokLen="+((window.__RF_TOKEN__||"").length)'
        '+" cc="+(typeof cc)+" canv="+sizes.join(",")+" view="+innerWidth+"x"+innerHeight'
        '+" fails="+fails+" body="+t;})()';
    try {
      final raw = await controller.runJavaScriptReturningResult(probe);
      debugPrint('[vg-hall] page $tag $raw');
    } catch (e) {
      debugPrint('[vg-hall] inspect $tag fail $e');
    }
  }

  static String _injectJs({
    required String token,
    required String roomId,
    required String api,
  }) {
    final payload = jsonEncode({
      'token': token,
      'roomId': roomId,
      'api': api,
    });
    final b = StringBuffer();
    b.write('(function(){var p=');
    b.write(payload);
    b.write(';window.__RF_TOKEN__=p.token||"";');
    b.write('window.__RF_ROOM_ID__=p.roomId||"";');
    b.write('window.__RF_API__=p.api||"";');
    b.write('window.__RF_FAILS__=window.__RF_FAILS__||[];');
    b.write('function note(s){try{window.__RF_FAILS__.push(String(s).slice(0,180));}catch(e){}');
    b.write('try{console.log("[vg-fail] "+String(s).slice(0,180));}catch(e2){}}');
    b.write('if(!window.__RF_HOOKED__){window.__RF_HOOKED__=true;');
    b.write('window.addEventListener("error",function(e){note("err "+(e.filename||"")+" "+(e.message||""));},true);');
    b.write('window.addEventListener("unhandledrejection",function(e){note("rej "+e.reason);});');
    b.write('function isApi(u){if(!u)return false;u=String(u);');
    b.write('if(p.api&&u.indexOf(p.api)===0)return true;');
    b.write('return u.indexOf("/api/")>=0||u.indexOf("/ws")>=0;}');
    b.write('var orig=window.fetch;');
    b.write('if(typeof orig==="function"){window.fetch=function(input,init){');
    b.write('var u=typeof input==="string"?input:(input&&input.url)||"";');
    b.write('init=init||{};var headers=new Headers(init.headers||{});');
    b.write('if(isApi(u)){');
    b.write('if(p.token)headers.set("Authorization","Bearer "+p.token);');
    b.write('if(p.roomId)headers.set("X-Room-Id",p.roomId);}');
    b.write('init.headers=headers;');
    b.write('return orig.call(this,input,init).then(function(res){');
    b.write('if(!res.ok)note(res.status+" "+u);return res;');
    b.write('}).catch(function(e){note("net "+u+" "+e);throw e;});};}');
    b.write('var XO=window.XMLHttpRequest;if(XO&&XO.prototype){');
    b.write('var open=XO.prototype.open,send=XO.prototype.send;');
    b.write('XO.prototype.open=function(m,u){this.__rfU=u;return open.apply(this,arguments);};');
    b.write('XO.prototype.send=function(){var x=this,u=x.__rfU||"";try{');
    b.write('if(isApi(u)){');
    b.write('if(p.token)x.setRequestHeader("Authorization","Bearer "+p.token);');
    b.write('if(p.roomId)x.setRequestHeader("X-Room-Id",p.roomId);}');
    b.write('}catch(e){}x.addEventListener("load",function(){if(x.status>=400)note(x.status+" "+u);});');
    b.write('x.addEventListener("error",function(){note("xhr "+u);});');
    b.write('return send.apply(this,arguments);};}');
    b.write('}');
    b.write('})();');
    return b.toString();
  }

  /// Android 默认把 WebView 画进 SurfaceTexture，WebGL 只剩清屏色。混合合成才能看到 Cocos。
  Widget _hallView(WebViewController controller) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      return WebViewWidget.fromPlatformCreationParams(
        params: AndroidWebViewWidgetCreationParams(
          controller: controller.platform,
          displayWithHybridComposition: true,
        ),
      );
    }
    return WebViewWidget(controller: controller);
  }

  Widget _loadingCover() {
    const dots = 18;
    final lit = (_pct.clamp(0, 100) / 100 * dots).round();
    return ColoredBox(
      color: const Color(0xFF081C3A),
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 36.w),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  for (var i = 0; i < dots; i++)
                    Container(
                      width: 7,
                      height: 7,
                      margin: const EdgeInsets.symmetric(horizontal: 2.5),
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: i < lit ? const Color(0xFFE8C36A) : const Color(0xFF3A4E6A),
                      ),
                    ),
                  SizedBox(width: 8.w),
                  Text('$_pct%', style: TextStyle(color: const Color(0xFFE8C36A), fontSize: 14.sp)),
                ],
              ),
              SizedBox(height: 16.h),
              Text(
                '抵制不良游戏 拒绝盗版游戏 注意自我保护 谨防受骗上当\n适度游戏益脑 沉迷游戏伤身 合理安排时间 享受健康生活',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontSize: 12.sp, height: 1.6),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AppBackScope(
      child: Scaffold(
        backgroundColor: const Color(0xFF0B1C33),
        body: Stack(
          children: [
            Positioned.fill(
              child: _error != null
                  ? Center(
                      child: Padding(
                        padding: EdgeInsets.symmetric(horizontal: 24.w),
                        child: Text(
                          _error!,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: AppColors.cardWhite, fontSize: 15.sp),
                        ),
                      ),
                    )
                  : _controller == null
                      ? const ColoredBox(color: Color(0xFF081C3A))
                      : _hallView(_controller!),
            ),
            if (_cover && _error == null) Positioned.fill(child: _loadingCover()),
            Positioned(
              top: MediaQuery.paddingOf(context).top + 8,
              left: 8,
              child: IconButton(
                onPressed: () => appHandleBack(context),
                icon: const Icon(Icons.arrow_back_ios_new, color: Colors.white, size: 18),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
