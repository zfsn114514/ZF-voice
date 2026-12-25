import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/host_status/host_status.dart';
import 'package:zfvoice_client/features/local_management/local_management.dart';

void main() {
  group('validateEmptyParams', () {
    test('accepts null and empty map like Go validateEmptyParams', () {
      expect(validateEmptyParams(null), isNull);
      expect(validateEmptyParams(<String, Object?>{}), isNull);
    });

    test('rejects extra fields with bad_request', () {
      final IpcError? error = validateEmptyParams(<String, Object?>{
        'action': 'host.status',
      });
      expect(error, isNotNull);
      expect(error!.code, IpcErrorCodes.badRequest);
      expect(error.message, 'status actions accept no parameters');
    });

    test('rejects non-object params with bad_request', () {
      final IpcError? error = validateEmptyParams('null');
      expect(error?.code, IpcErrorCodes.badRequest);
      expect(validateEmptyParams(<Object?>[]), isNotNull);
    });
  });

  group('status request / response helpers', () {
    test('builds empty-param requests for both status actions', () {
      final IpcRequest host = buildStatusRequest(
        action: IpcActions.hostStatus,
        id: 'req-1',
        session: 'session_hex',
        seq: 1,
        timestamp: '2026-12-25T08:00:00Z',
      );
      expect(host.action, 'host.status');
      expect(host.params, equals(<String, Object?>{}));
      expect(validateEmptyParams(host.params), isNull);
      expect(host.version, IpcProtocol.version);

      final IpcRequest liveKit = buildStatusRequest(
        action: IpcActions.liveKitStatus,
        id: 'req-2',
        session: 'session_hex',
        seq: 2,
        timestamp: '2026-12-25T08:00:01Z',
      );
      expect(liveKit.action, 'livekit.status');
      expect(liveKit.seq, 2);
      expect(validateEmptyParams(liveKit.params), isNull);
    });

    test('parses host.status and livekit.status results', () {
      final Map<String, Object?> snapshotJson = <String, Object?>{
        'schema_version': 1,
        'timestamp': '2026-12-25T08:00:00Z',
        'management': <String, Object?>{
          'ok': true,
          'state': 'running',
          'version': '0.1.0',
          'service_mode': 'windows-service',
          'protocol_version': 1,
          'uptime_seconds': 1,
        },
        'livekit': <String, Object?>{
          'managed': false,
          'process': <String, Object?>{
            'state': 'stopped',
            'running': false,
            'pid': 0,
            'restart_count': 0,
            'max_restarts': 0,
          },
          'health': <String, Object?>{
            'state': 'unknown',
            'ready': false,
            'consecutive_failures': 0,
          },
        },
        'registration': <String, Object?>{
          'state': 'unconfigured',
          'registered': false,
        },
        'public_reachability': <String, Object?>{
          'state': 'unverified',
          'reachable': false,
        },
      };
      final IpcResponse hostResponse = IpcResponse(
        version: 1,
        type: 'response',
        id: 'req-1',
        ok: true,
        result: snapshotJson,
      );
      final StatusSnapshot snapshot = parseHostStatusResponse(hostResponse);
      expect(snapshot.registration.state, RegistrationState.unconfigured);
      expect(snapshot.publicReachability.state, ReachabilityState.unverified);

      final IpcResponse liveKitResponse = IpcResponse(
        version: 1,
        type: 'response',
        id: 'req-2',
        ok: true,
        result: snapshotJson['livekit'],
      );
      final LiveKitStatus liveKit = parseLiveKitStatusResponse(liveKitResponse);
      expect(liveKit.managed, isFalse);
      expect(liveKit.process.state, ProcessState.stopped);
      expect(liveKit.health.state, HealthState.unknown);
    });

    test('surfaces bad_request error without closing an implicit session', () {
      final IpcResponse response = IpcResponse(
        version: 1,
        type: 'response',
        id: 'req-3',
        ok: false,
        error: const IpcError(
          IpcErrorCodes.badRequest,
          'status actions accept no parameters',
        ),
      );
      expect(
        () => parseHostStatusResponse(response),
        throwsA(isA<IpcError>()
            .having((IpcError e) => e.code, 'code', 'bad_request')),
      );
      expect(
        () => parseLiveKitStatusResponse(response),
        throwsA(isA<IpcError>()),
      );
    });
  });
}
