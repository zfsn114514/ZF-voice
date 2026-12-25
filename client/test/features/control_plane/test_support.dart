import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:zfvoice_client/features/control_plane/control_plane.dart';

/// 读取 `docs/contracts/examples/<name>.example.json`（测试在 `client/` 目录运行）。
Map<String, Object?> loadExampleJson(String name) {
  for (final String base in <String>['../docs/contracts/examples', 'docs/contracts/examples']) {
    final File file = File('$base/$name.example.json');
    if (file.existsSync()) {
      final Object? decoded = jsonDecode(file.readAsStringSync());
      return expectJsonMap(decoded, name);
    }
  }
  throw StateError('未找到契约示例 $name.example.json，请在 client/ 目录运行测试');
}

/// 读取 `docs/contracts/` 下的任意 JSON 文件。
Object? loadContractJson(String relativePath) {
  for (final String base in <String>['../docs/contracts', 'docs/contracts']) {
    final File file = File('$base/$relativePath');
    if (file.existsSync()) {
      return jsonDecode(file.readAsStringSync());
    }
  }
  throw StateError('未找到契约文件 $relativePath，请在 client/ 目录运行测试');
}

/// 构造 JSON 响应（自动编码 UTF-8）。
ApiHttpResponse jsonResponse(
  Object? body, {
  int statusCode = 200,
  Map<String, String> headers = const <String, String>{},
}) {
  final Uint8List bytes = body == null
      ? Uint8List(0)
      : Uint8List.fromList(utf8.encode(jsonEncode(body)));
  return ApiHttpResponse(
    statusCode: statusCode,
    headers: <String, String>{
      'content-type': 'application/json; charset=utf-8',
      ...headers,
    },
    bodyBytes: bytes,
  );
}

/// 构造纯文本/HTML 响应。
ApiHttpResponse textResponse(
  String body, {
  int statusCode = 200,
  Map<String, String> headers = const <String, String>{},
}) {
  return ApiHttpResponse(
    statusCode: statusCode,
    headers: <String, String>{'content-type': 'text/plain', ...headers},
    bodyBytes: Uint8List.fromList(utf8.encode(body)),
  );
}

/// 构造流式响应（用于下载测试）。
ApiHttpStreamResponse streamResponse({
  int statusCode = 200,
  Map<String, String> headers = const <String, String>{},
  List<List<int>> chunks = const <List<int>>[],
  void Function()? onCancel,
}) {
  return ApiHttpStreamResponse(
    statusCode: statusCode,
    headers: headers,
    body: Stream<List<int>>.fromIterable(chunks),
    cancel: () async {
      onCancel?.call();
    },
  );
}

typedef SendHandler = FutureOr<ApiHttpResponse> Function(ApiHttpRequest request);
typedef OpenHandler = FutureOr<ApiHttpStreamResponse> Function(ApiHttpRequest request);

/// 记录每次请求并返回预设响应的假传输层（不访问真实网络）。
class FakeTransport implements ApiTransport {
  FakeTransport({required this.onSend, this.onOpen});

  final SendHandler onSend;
  final OpenHandler? onOpen;
  final List<ApiHttpRequest> requests = <ApiHttpRequest>[];
  bool closed = false;

  ApiHttpRequest get lastRequest => requests.last;

  @override
  Future<ApiHttpResponse> send(ApiHttpRequest request) async {
    requests.add(request);
    return onSend(request);
  }

  @override
  Future<ApiHttpStreamResponse> open(ApiHttpRequest request) async {
    requests.add(request);
    final OpenHandler? handler = onOpen;
    if (handler == null) {
      throw StateError('FakeTransport 未配置 onOpen');
    }
    return handler(request);
  }

  @override
  void close() {
    closed = true;
  }
}

/// 解析请求体 JSON。
JsonMap decodeJsonBody(ApiHttpRequest request) {
  final List<int>? body = request.bodyBytes;
  if (body == null) {
    throw StateError('请求没有正文');
  }
  return expectJsonMap(jsonDecode(utf8.decode(body)), 'body');
}

/// 将路径中的 UUIDv7 片段替换为 `{id}`，便于路由断言。
String normalizePath(String path) {
  return path.replaceAll(
    RegExp(r'[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}'),
    '{id}',
  );
}
