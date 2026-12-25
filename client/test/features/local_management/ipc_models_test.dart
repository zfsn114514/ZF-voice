import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/local_management/local_management.dart';

void main() {
  group('IpcError', () {
    test('error codes mirror Go server/internal/ipc/errors.go', () {
      expect(IpcErrorCodes.badRequest, 'bad_request');
      expect(IpcErrorCodes.unsupportedVersion, 'unsupported_version');
      expect(IpcErrorCodes.unauthorized, 'unauthorized');
      expect(IpcErrorCodes.forbidden, 'forbidden');
      expect(IpcErrorCodes.replayRejected, 'replay_rejected');
      expect(IpcErrorCodes.expired, 'expired');
      expect(IpcErrorCodes.rateLimited, 'rate_limited');
      expect(IpcErrorCodes.requestTimeout, 'request_timeout');
      expect(IpcErrorCodes.unknownAction, 'unknown_action');
      expect(IpcErrorCodes.handlerError, 'handler_error');
    });

    test('round-trips code and message', () {
      const IpcError error = IpcError(
        IpcErrorCodes.badRequest,
        'status actions accept no parameters',
      );
      expect(IpcError.fromJson(error.toJson()).code, 'bad_request');
      expect(IpcError.fromJson(error.toJson()).message,
          'status actions accept no parameters');
      expect(error.toString(),
          'bad_request: status actions accept no parameters');
    });

    test('rejects malformed error JSON', () {
      expect(() => IpcError.fromJson(<String, Object?>{'code': 'bad_request'}),
          throwsA(isA<FormatException>()));
      expect(() => IpcError.fromJson('bad'), throwsA(isA<FormatException>()));
    });
  });

  group('IPC frame models', () {
    test('IpcHelloRequest / IpcHelloResponse round-trip', () {
      const IpcHelloRequest hello = IpcHelloRequest(
        version: 1,
        type: 'hello',
        client: 'zfvoice-flutter',
        nonce: 'a1b2c3d4',
      );
      expect(IpcHelloRequest.fromJson(hello.toJson()).toJson(), hello.toJson());

      final Map<String, Object?> responseJson = <String, Object?>{
        'version': 1,
        'type': 'hello',
        'ok': true,
        'session': 'session_hex',
        'server_nonce': 'server_nonce_hex',
        'client_nonce': 'a1b2c3d4',
        'server_time': '2026-12-25T08:00:00Z',
        'min_version': 1,
        'max_version': 1,
      };
      final IpcHelloResponse response =
          IpcHelloResponse.fromJson(responseJson);
      expect(response.ok, isTrue);
      expect(response.session, 'session_hex');
      expect(response.toJson(), equals(responseJson));
    });

    test('IpcRequest / IpcResponse round-trip with params and error', () {
      const IpcRequest request = IpcRequest(
        version: 1,
        type: 'request',
        id: 'req-1',
        session: 'session_hex',
        seq: 1,
        timestamp: '2026-12-25T08:00:00Z',
        action: 'host.status',
        params: <String, Object?>{},
      );
      expect(IpcRequest.fromJson(request.toJson()).toJson(), request.toJson());

      final Map<String, Object?> responseJson = <String, Object?>{
        'version': 1,
        'type': 'response',
        'id': 'req-1',
        'ok': false,
        'error': <String, Object?>{
          'code': 'bad_request',
          'message': 'status actions accept no parameters',
        },
      };
      final IpcResponse response = IpcResponse.fromJson(responseJson);
      expect(response.ok, isFalse);
      expect(response.error?.code, 'bad_request');
      expect(response.toJson(), equals(responseJson));
    });
  });
}
