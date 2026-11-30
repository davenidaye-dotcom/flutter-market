import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:letou_app/core/network/api_exception.dart';

void main() {
  test('连接超时显示网络超时', () {
    final error = DioException(
      requestOptions: RequestOptions(path: '/x'),
      type: DioExceptionType.connectionTimeout,
    );
    final ex = ApiException.fromDio(error);
    expect(ex.message, '网络超时');
    expect(ex.bizCode, 'TIMEOUT');
    expect(ex.isNetwork, isTrue);
  });

  test('502 显示服务暂不可用', () {
    final error = DioException(
      requestOptions: RequestOptions(path: '/x'),
      response: Response(
        requestOptions: RequestOptions(path: '/x'),
        statusCode: 502,
      ),
      type: DioExceptionType.badResponse,
    );
    final ex = ApiException.fromDio(error);
    expect(ex.message, '服务暂不可用');
    expect(ex.isNetwork, isTrue);
  });

  test('真维护文案仍是系统维护中', () {
    expect(
      loginFailureText(
        const ApiException(message: '系统维护中', bizCode: 'MAINT_MODE'),
      ),
      '系统维护中',
    );
  });
}
