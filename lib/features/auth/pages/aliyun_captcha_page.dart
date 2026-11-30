import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../aliyun_captcha_script.dart';

/// 登录和注册共用的阿里云验证。通过返回 captchaVerifyParam，取消返回 null。
///
/// 脚本来自安装包或本地磁盘，网页不再访问验证 CDN。
/// 点登录或注册后铺满屏幕，再由代码点一次开始按钮。
/// 用完留着这一页，清掉拼图后重新 init。init 失败才用内存里的网页重载。
class AliyunCaptchaPage extends StatefulWidget {
  const AliyunCaptchaPage({super.key});

  static OverlayEntry? _entry;
  static Completer<String?>? _wait;
  static WebViewController? _controller;
  static Timer? _showTimer;
  static Future<void>? _loading;
  static Future<void>? _settle;
  static Completer<void>? _readyWait;
  static String? _loadedScript;
  static var _session = 0;
  static var _showGen = 0;
  static var _loadGen = 0;
  static var _resetGen = 0;
  static var _visible = false;
  static var _shown = false;
  static var _ready = false;
  static var _resetting = false;
  static var _needReload = false;
  static var _scriptMissing = false;
  static String? _notice;

  static final Set<Factory<OneSequenceGestureRecognizer>> _gestures = {
    Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
  };

  static const _pageBase = 'https://o.alicdn.com/';

  static String? takeNotice() {
    final value = _notice;
    _notice = null;
    return value;
  }

  /// 登录页打开时把网页放到屏幕外。脚本已经在本地，这里只做解析。
  static void prewarm(BuildContext context) {
    final current = _entry;
    if (current != null && current.mounted) return;
    if (current != null) {
      _entry = null;
      try {
        current.remove();
      } catch (_) {}
    }
    final overlay = Overlay.maybeOf(context);
    if (overlay == null) return;
    _ensureController();
    final entry = OverlayEntry(builder: _buildOverlay);
    _entry = entry;
    overlay.insert(entry);
  }

  static void release() {
    final entry = _entry;
    final wait = _wait;
    _showTimer?.cancel();
    _showTimer = null;
    _showGen++;
    _loadGen++;
    _resetGen++;
    _entry = null;
    _wait = null;
    _controller = null;
    _loadedScript = null;
    _loading = null;
    _settle = null;
    _readyWait = null;
    _visible = false;
    _shown = false;
    _ready = false;
    _resetting = false;
    _needReload = false;
    _scriptMissing = false;
    _notice = null;
    AliyunCaptchaScript.releasePage();
    if (entry != null) {
      try {
        entry.remove();
      } catch (_) {}
    }
    if (wait != null && !wait.isCompleted) wait.complete(null);
  }

  static Future<String?> open(BuildContext context) {
    prewarm(context);
    final entry = _entry;
    if (entry == null || !entry.mounted) return _openDialog(context);
    if (_scriptMissing) {
      _scriptMissing = false;
      _needReload = false;
      _controller = null;
    }
    if (_controller == null) _ensureController();
    if (_wait != null && !_wait!.isCompleted) {
      _notice = '已取消安全验证';
      _finish(null);
    }
    _notice = null;
    _visible = false;
    _shown = false;
    entry.markNeedsBuild();
    final wait = Completer<String?>();
    _wait = wait;
    final gen = ++_showGen;
    _armTimer(gen);
    unawaited(_prepareAndShow(wait, gen));
    return wait.future;
  }

  static Future<String?> _openDialog(BuildContext context) {
    return showGeneralDialog<String>(
      context: context,
      barrierDismissible: true,
      barrierLabel: '安全验证',
      barrierColor: const Color(0x73000000),
      pageBuilder: (_, _, _) => const AliyunCaptchaPage(),
    );
  }

  static void _armTimer(int gen) {
    _showTimer?.cancel();
    _showTimer = Timer(const Duration(seconds: 8), () {
      if (gen != _showGen || _shown) return;
      final wait = _wait;
      if (wait == null || wait.isCompleted) return;
      _notice = '安全验证加载失败';
      _visible = true;
      _finish(null);
    });
  }

  static Future<void> _prepareAndShow(Completer<String?> wait, int gen) async {
    final settle = _settle;
    if (settle != null) await settle;
    if (!identical(_wait, wait)) return;
    final loading = _loading;
    if (loading != null) await loading;
    if (!identical(_wait, wait)) return;
    if (_needReload && _loadedScript != null) await _reloadMemory();
    if (!identical(_wait, wait)) return;
    if (_scriptMissing || _controller == null || _loadedScript == null) {
      _notice = '安全验证加载失败';
      _visible = true;
      _finish(null);
      return;
    }
    _visible = true;
    _entry?.markNeedsBuild();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Future<void>.delayed(const Duration(milliseconds: 60), () {
        if (!identical(_wait, wait) || !_visible || gen != _showGen) return;
        _pokeShow(gen);
      });
    });
  }

  static void _pokeShow(int gen) {
    if (gen != _showGen || !_visible) return;
    final controller = _controller;
    if (controller == null) return;
    unawaited(
      controller
          .runJavaScript('window.openByJs && window.openByJs()')
          .catchError((Object _) {}),
    );
  }

  static void _ensureController() {
    if (_controller != null) return;
    _session++;
    final session = _session;
    final controller = WebViewController();
    _controller = controller;
    controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.transparent)
      ..addJavaScriptChannel(
        'AliyunCaptchaBridge',
        onMessageReceived: (message) {
          if (session != _session || !identical(_controller, controller)) {
            return;
          }
          _onWarm(message.message);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onWebResourceError: (error) {
            if (error.isForMainFrame != true) return;
            _needReload = true;
            if (!_visible) return;
            _notice = '安全验证加载失败';
            _finish(null);
          },
        ),
      );
    _loading = _load(controller);
    _entry?.markNeedsBuild();
  }

  static Future<void> _load(WebViewController controller) async {
    final gen = ++_loadGen;
    try {
      final script = await AliyunCaptchaScript.ensure();
      if (gen != _loadGen || !identical(_controller, controller)) return;
      AliyunCaptchaScript.holdPage();
      _loadedScript = script;
      final html = await AliyunCaptchaScript.compose(script);
      if (gen != _loadGen || !identical(_controller, controller)) return;
      await controller.loadHtmlString(html, baseUrl: _pageBase);
    } catch (_) {
      if (gen != _loadGen || !identical(_controller, controller)) return;
      _scriptMissing = true;
      return;
    }
    if (gen != _loadGen || !identical(_controller, controller) || !_visible) {
      return;
    }
    _pokeShow(_showGen);
  }

  static Future<void> _reloadMemory() async {
    final controller = _controller;
    final script = _loadedScript;
    _needReload = false;
    _ready = false;
    _resetGen++;
    _resetting = false;
    if (controller == null || script == null) {
      _controller = null;
      _ensureController();
      final loading = _loading;
      if (loading != null) await loading;
      return;
    }
    final gen = ++_loadGen;
    try {
      final html = await AliyunCaptchaScript.compose(script);
      if (gen != _loadGen || !identical(_controller, controller)) return;
      await controller.loadHtmlString(html, baseUrl: _pageBase);
    } catch (_) {
      if (gen != _loadGen || !identical(_controller, controller)) return;
      _scriptMissing = true;
    }
  }

  static void _onWarm(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    if (decoded['shown'] == true && _visible && !_resetting) {
      _shown = true;
      _showTimer?.cancel();
    }
    if (decoded['ready'] == true) {
      _ready = true;
      _needReload = false;
      _signalReadyWait();
      if (_visible && !_shown) _pokeShow(_showGen);
    }
    if (decoded['reset'] == false) {
      _needReload = true;
      _ready = false;
      _signalReadyWait();
      return;
    }
    if (decoded['closed'] == true) {
      final msg = decoded['msg']?.toString();
      if (_resetting) {
        if (msg != null && msg.isNotEmpty) {
          _needReload = true;
          _ready = false;
          _signalReadyWait();
        }
        return;
      }
      if (!_visible) {
        if (msg != null && msg.isNotEmpty) _needReload = true;
        return;
      }
      _notice = (msg != null && msg.isNotEmpty) ? msg : '已取消安全验证';
      _finish(null);
      return;
    }
    if (decoded['ok'] == true) {
      if (!_visible) return;
      final param = decoded['param']?.toString() ?? '';
      if (param.isEmpty) return;
      _notice = null;
      _finish(param);
    }
  }

  static void _signalReadyWait() {
    final ready = _readyWait;
    if (ready != null && !ready.isCompleted) ready.complete();
  }

  static void _finish(String? value) {
    final wait = _wait;
    if (!_visible && (wait == null || wait.isCompleted)) return;
    _showTimer?.cancel();
    _showGen++;
    _visible = false;
    _shown = false;
    _ready = false;
    _wait = null;
    _entry?.markNeedsBuild();
    if (wait != null && !wait.isCompleted) wait.complete(value);
    _settle = _resetHidden();
  }

  static Future<void> _resetHidden() async {
    final controller = _controller;
    if (controller == null || _needReload || _scriptMissing) return;
    final gen = ++_resetGen;
    _resetting = true;
    _ready = false;
    final ready = Completer<void>();
    _readyWait = ready;
    var failed = false;
    try {
      await controller.runJavaScript(
        'window.resetCaptcha && window.resetCaptcha()',
      );
      await ready.future.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      // 两秒内没有新实例，交给内存里的网页重载。
    } catch (_) {
      failed = true;
    } finally {
      if (gen == _resetGen) {
        _resetting = false;
        if (identical(_readyWait, ready)) {
          if (!ready.isCompleted) ready.complete();
          _readyWait = null;
        }
        if (failed || !_ready) _needReload = true;
      }
    }
  }

  static Widget _buildOverlay(BuildContext context) {
    final controller = _controller;
    if (controller == null) return const SizedBox.shrink();
    final web = WebViewWidget(
      key: ValueKey(_session),
      controller: controller,
      gestureRecognizers: _gestures,
    );
    final size = MediaQuery.sizeOf(context);
    if (!_visible) {
      return Positioned(
        left: -size.width - 20,
        top: 0,
        width: size.width,
        height: size.height,
        child: web,
      );
    }
    return Positioned.fill(child: web);
  }

  @override
  State<AliyunCaptchaPage> createState() => _AliyunCaptchaPageState();
}

class _AliyunCaptchaPageState extends State<AliyunCaptchaPage> {
  late final WebViewController _controller;
  var _finished = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.transparent)
      ..addJavaScriptChannel(
        'AliyunCaptchaBridge',
        onMessageReceived: (message) => _onBridge(message.message),
      );
    _load();
  }

  Future<void> _load() async {
    try {
      final script = await AliyunCaptchaScript.ensure();
      final html = await AliyunCaptchaScript.compose(script);
      if (!mounted || _finished) return;
      await _controller.loadHtmlString(
        html,
        baseUrl: AliyunCaptchaPage._pageBase,
      );
      if (!mounted || _finished) return;
      await _controller.runJavaScript('window.openByJs && window.openByJs()');
    } catch (_) {
      if (!mounted || _finished) return;
      AliyunCaptchaPage._notice = '安全验证加载失败';
      _finished = true;
      Navigator.of(context).pop();
    }
  }

  void _onBridge(String raw) {
    if (_finished || !mounted) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    if (decoded['closed'] == true) {
      final msg = decoded['msg']?.toString();
      AliyunCaptchaPage._notice = (msg != null && msg.isNotEmpty)
          ? msg
          : '已取消安全验证';
      _finished = true;
      Navigator.of(context).pop();
      return;
    }
    if (decoded['ok'] == true) {
      final param = decoded['param']?.toString() ?? '';
      if (param.isEmpty) return;
      AliyunCaptchaPage._notice = null;
      _finished = true;
      Navigator.of(context).pop(param);
    }
  }

  @override
  Widget build(BuildContext context) {
    return WebViewWidget(
      controller: _controller,
      gestureRecognizers: AliyunCaptchaPage._gestures,
    );
  }
}
