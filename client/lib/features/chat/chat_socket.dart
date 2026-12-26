/// 房间聊天信令传输层（对齐站点 DO WebSocket：`/api/voice/room/<id>/ws?ticket=`）。
///
/// 连接地址由 join 响应的 `wsUrl` 直接给出（ticket 已在查询串），不在客户端
/// 拼接 Bearer 头；消息协议沿用站点 `voice-room.js` 下行事件，不自造字段。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// 传输抽象：测试可注入假实现，真实链路用 [IOChatTransport]。
abstract class ChatTransport {
  /// 下行原始事件（解码后的 JSON Map）。
  Stream<Map<String, Object?>> get events;

  /// 底层连接关闭/出错完成；控制器据此断连。
  Future<void> get done;

  void send(Map<String, Object?> payload);
  void close([int? code]);
}

/// 基于 `dart:io` WebSocket 的真实链路（Windows / Android）。
class IOChatTransport implements ChatTransport {
  IOChatTransport._(this._socket, this._done) {
    _socket.listen(
      (Object? data) {
        try {
          final Object? decoded = jsonDecode(data.toString());
          if (decoded is Map<String, Object?>) _controller.add(decoded);
        } catch (_) {
          // 非法帧直接忽略，不影响主流程。
        }
      },
      onDone: _controller.close,
      onError: (_) => _controller.close(),
    );
  }

  final WebSocket _socket;
  final Completer<void> _done;
  final StreamController<Map<String, Object?>> _controller =
      StreamController<Map<String, Object?>>.broadcast();

  /// 建立连接；[url] 为 join 返回的完整 `wsUrl`（含 ticket）。
  ///
  /// 鉴权回退：票据握手失败（4401/401）时，若带了 [bearerToken]（互信 JWT），
  /// 改用 `Authorization: Bearer` 头重试一次；两条链路都失败才抛出。
  static Future<IOChatTransport> connect(
    String url, {
    String? bearerToken,
  }) async {
    WebSocket socket;
    final String? token = bearerToken;
    try {
      socket = await WebSocket.connect(url);
    } on Object {
      if (token == null || token.isEmpty) rethrow;
      socket = await WebSocket.connect(
        url,
        headers: <String, String>{'Authorization': 'Bearer $token'},
      );
    }
    final Completer<void> done = Completer<void>();
    socket.done.whenComplete(() {
      if (!done.isCompleted) done.complete();
    });
    return IOChatTransport._(socket, done);
  }

  @override
  Stream<Map<String, Object?>> get events => _controller.stream;

  @override
  Future<void> get done => _done.future;

  @override
  void send(Map<String, Object?> payload) {
    if (_done.isCompleted) return;
    _socket.add(jsonEncode(payload));
  }

  @override
  void close([int? code]) {
    try {
      _socket.close(code ?? WebSocketStatus.normalClosure);
    } catch (_) {}
    if (!_done.isCompleted) _done.complete();
  }
}
