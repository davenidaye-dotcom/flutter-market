import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// 阿里验证脚本的本地副本。页面用这份文本，点登录不再访问 o.alicdn.com。
///
/// 种子是 2026-10-29 的 AliyunCaptcha.js，ETag 与文件 MD5 一致。
/// 启动后先用磁盘，没有磁盘就用种子，再在后台按 ETag 更新。
class AliyunCaptchaScript {
  AliyunCaptchaScript._();

  static const seedAsset = 'assets/captcha/AliyunCaptcha.js';
  static const htmlAsset = 'assets/captcha/aliyun_captcha.html';
  static const seedEtag = 'CC06D529586A189B47CB49485D89C281';
  static const marker = '<!-- captcha-sdk -->';
  static const _url =
      'https://o.alicdn.com/captcha-frontend/aliyunCaptcha/AliyunCaptcha.js';
  static const _minBytes = 50000;
  static const _maxBytes = 2 * 1024 * 1024;

  static String? _memory;
  static String? _pending;
  static String? _html;
  static Future<String>? _loading;
  static Future<void>? _checking;
  static Future<void> _diskQueue = Future<void>.value();
  static var _pageHeld = false;

  /// 这一页已经用上脚本。更新先落盘，等页面释放再换内存里的文本。
  static void holdPage() => _pageHeld = true;

  static void releasePage() {
    _pageHeld = false;
    final pending = _pending;
    if (pending != null && pending.isNotEmpty) {
      _memory = pending;
      _pending = null;
    }
  }

  static Future<void> warm() async {
    try {
      await ensure();
    } catch (_) {}
  }

  static Future<String> ensure() {
    final memory = _memory;
    if (memory != null && memory.length >= _minBytes) {
      return Future<String>.value(memory);
    }
    return _loading ??= _load().whenComplete(() => _loading = null);
  }

  static String inline(String html, String script) {
    if (script.toLowerCase().contains('</script')) {
      throw StateError('captcha script broken');
    }
    if (!html.contains(marker)) throw StateError('captcha html marker missing');
    return html.replaceFirst(marker, '<script>\n$script\n</script>');
  }

  static Future<String> compose(String script) async {
    _html ??= await rootBundle.loadString(htmlAsset);
    return inline(_html!, script);
  }

  static String cleanEtag(String raw) {
    var value = raw.trim();
    if (value.startsWith('W/') || value.startsWith('w/')) {
      value = value.substring(2).trim();
    }
    if (value.length >= 2 && value.startsWith('"') && value.endsWith('"')) {
      value = value.substring(1, value.length - 1);
    }
    return value;
  }

  static Future<String> _load() async {
    final disk = await _readDisk();
    if (disk != null) {
      _memory = disk;
      unawaited(_revalidate());
      return disk;
    }
    final seed = await rootBundle.loadString(seedAsset);
    if (!_usable(seed)) throw StateError('captcha seed missing');
    _memory = seed;
    unawaited(_writeDisk(seed, seedEtag));
    unawaited(_revalidate());
    return seed;
  }

  static bool _usable(String text) {
    return text.length >= _minBytes &&
        text.contains('initAliyunCaptcha') &&
        !text.toLowerCase().contains('</script');
  }

  static Future<void> _revalidate() {
    return _checking ??= _check().whenComplete(() => _checking = null);
  }

  static Future<void> _check() async {
    final stored = cleanEtag(await _readEtag() ?? '');
    final etag = stored.isEmpty ? seedEtag : stored;
    final client = HttpClient();
    client.connectionTimeout = const Duration(seconds: 8);
    try {
      final request = await client
          .getUrl(Uri.parse(_url))
          .timeout(const Duration(seconds: 8));
      request.headers.set(HttpHeaders.ifNoneMatchHeader, '"$etag"');
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      if (response.statusCode == HttpStatus.notModified) {
        await response.drain<void>();
        return;
      }
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return;
      }
      final builder = BytesBuilder(copy: false);
      var tooBig = false;
      await for (final chunk in response) {
        if (builder.length + chunk.length > _maxBytes) {
          tooBig = true;
          break;
        }
        builder.add(chunk);
      }
      if (tooBig) {
        await response.drain<void>();
        return;
      }
      final body = utf8.decode(builder.takeBytes());
      if (!_usable(body)) return;
      final nextRaw = response.headers.value(HttpHeaders.etagHeader) ?? '';
      final next = cleanEtag(nextRaw);
      final savedEtag = next.isEmpty ? etag : next;
      await _writeDisk(body, savedEtag);
      if (body == _memory) return;
      if (_pageHeld) {
        _pending = body;
      } else {
        _memory = body;
      }
    } catch (_) {
      // 手头的种子或磁盘副本继续用。
    } finally {
      client.close(force: true);
    }
  }

  static Future<File> _file(String name) async {
    final root = await getApplicationSupportDirectory();
    final dir = Directory('${root.path}/captcha');
    if (!await dir.exists()) await dir.create(recursive: true);
    return File('${dir.path}/$name');
  }

  static Future<String?> _readDisk() async {
    try {
      final file = await _file('AliyunCaptcha.js');
      if (!await file.exists()) return null;
      final text = await file.readAsString();
      if (!_usable(text)) return null;
      return text;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> _readEtag() async {
    try {
      final file = await _file('AliyunCaptcha.etag');
      if (!await file.exists()) return null;
      final text = cleanEtag(await file.readAsString());
      if (text.isEmpty) return null;
      return text;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _writeDisk(String body, String etag) {
    final run = _diskQueue.catchError((_) {}).then((_) async {
      final script = await _file('AliyunCaptcha.js');
      final tag = await _file('AliyunCaptcha.etag');
      final tmp = File('${script.path}.tmp');
      await tmp.writeAsString(body);
      await tmp.rename(script.path);
      await tag.writeAsString(etag);
    });
    _diskQueue = run;
    return run;
  }
}
