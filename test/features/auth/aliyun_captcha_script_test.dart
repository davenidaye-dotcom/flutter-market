import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:letou_app/features/auth/aliyun_captcha_script.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ETag 去掉强弱标记和引号', () {
    expect(AliyunCaptchaScript.cleanEtag('"CC06"'), 'CC06');
    expect(AliyunCaptchaScript.cleanEtag('W/"CC06"'), 'CC06');
    expect(AliyunCaptchaScript.cleanEtag(' CC06 '), 'CC06');
  });

  test('脚本内联进占位，坏文本拒绝', () {
    const html = '<html><!-- captcha-sdk --></html>';
    final page = AliyunCaptchaScript.inline(
      html,
      'window.initAliyunCaptcha = function () {};',
    );
    expect(page.contains('window.initAliyunCaptcha = function () {};'), isTrue);
    expect(page.contains(AliyunCaptchaScript.marker), isFalse);
    expect(
      () => AliyunCaptchaScript.inline('<html></html>', 'var x = 1;'),
      throwsStateError,
    );
    expect(
      () => AliyunCaptchaScript.inline(html, 'var x = "</script>";'),
      throwsStateError,
    );
  });

  test('安装包里的验证页不再引用远程脚本', () async {
    final html = await rootBundle.loadString(AliyunCaptchaScript.htmlAsset);
    expect(html.contains(AliyunCaptchaScript.marker), isTrue);
    expect(html.contains('captcha-frontend'), isFalse);
    expect(html.contains('resetCaptcha'), isTrue);
    final data = await rootBundle.load(AliyunCaptchaScript.seedAsset);
    final bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    expect(bytes.length, greaterThan(50000));
    expect(
      md5.convert(bytes).toString(),
      AliyunCaptchaScript.seedEtag.toLowerCase(),
    );
    final page = AliyunCaptchaScript.inline(
      html,
      'window.initAliyunCaptcha = function () {};',
    );
    expect(page.contains('captcha-frontend'), isFalse);
  });
}
