import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:kazumi/request/config/api_endpoints.dart';
import 'package:kazumi/request/core/dio_factory.dart';
import 'package:kazumi/request/core/ech_adapter.dart';
import 'package:kazumi/request/core/network_error_mapper.dart';
import 'package:kazumi/services/network/bangumi_acceleration.dart';
import 'package:kazumi/utils/bangumi_mirror_credentials.dart';
import 'package:kazumi/utils/constants.dart';
import 'package:kazumi/utils/crypto.dart';

class BangumiClient {
  BangumiClient({Dio? dio, BangumiAcceleration Function()? acceleration})
      : _dio = dio,
        _acceleration = acceleration ?? (() => BangumiAcceleration.current);

  static final BangumiClient instance = BangumiClient();
  final Dio? _dio;
  final BangumiAcceleration Function() _acceleration;

  Future<dynamic> get(
    String url, {
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
  }) => _request(
    'GET',
    url,
    queryParameters: queryParameters,
    cancelToken: cancelToken,
  );

  Future<dynamic> post(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
  }) => _request(
    'POST',
    url,
    data: data,
    queryParameters: queryParameters,
    cancelToken: cancelToken,
  );

  Future<dynamic> _request(
    String method,
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
  }) async {
    final uri = Uri.parse(url);
    final route = _route(uri);
    try {
      final response = await (_dio ?? DioFactory.bangumiDio).request(
        route == BangumiAcceleration.mirror
            ? ApiEndpoints.bangumiMirrorDomain +
                  uri.path +
                  (uri.hasQuery ? '?${uri.query}' : '')
            : url,
        data: data,
        queryParameters: queryParameters,
        options: Options(
          method: method,
          headers: _headers(
            route: route,
            method: method,
            path: uri.path,
            data: data,
          ),
          extra: route == BangumiAcceleration.ech ? echExtra : null,
        ),
        cancelToken: cancelToken,
      );
      return response.data;
    } on DioException catch (e) {
      throw await NetworkErrorMapper.mapException(e);
    }
  }

  /// Only unauthenticated browsing is accelerated here; every user-scoped
  /// request lives in the tracking layer with its own authenticated client.
  BangumiAcceleration _route(Uri uri) {
    if (!ApiEndpoints.bangumiPublicApiHosts.contains(uri.host)) {
      return BangumiAcceleration.direct;
    }
    return _acceleration();
  }

  Map<String, dynamic> _headers({
    required BangumiAcceleration route,
    required String method,
    required String path,
    Object? data,
  }) {
    final headers = <String, dynamic>{...bangumiHTTPHeader};
    if (route == BangumiAcceleration.mirror &&
        _isProtectedMirrorPath(method, path)) {
      final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final body = data == null ? '' : jsonEncode(data);
      headers['X-AppId'] = bangumiMirrorCredentials['id'];
      headers['X-Timestamp'] = timestamp;
      headers['X-Signature'] = generateBangumiMirrorSearchSignature(
        method: method,
        path: path,
        body: body,
        timestamp: timestamp,
      );
    }
    return headers;
  }

  bool _isProtectedMirrorPath(String method, String path) {
    if (method == 'POST' && path == '/v0/search/subjects') {
      return true;
    }
    if (method != 'GET') {
      return false;
    }
    return path.startsWith('/p1/subjects/') && path.endsWith('/comments') ||
        path.startsWith('/p1/episodes/') && path.endsWith('/comments') ||
        path.startsWith('/p1/characters/') && path.endsWith('/comments');
  }
}
