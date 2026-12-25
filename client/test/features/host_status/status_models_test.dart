import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/host_status/host_status.dart';

Map<String, Object?> fullSnapshotJson() => <String, Object?>{
      'schema_version': 1,
      'timestamp': '2026-12-25T08:00:00.000000000Z',
      'management': <String, Object?>{
        'ok': true,
        'state': 'running',
        'version': '0.1.0',
        'service_mode': 'windows-service',
        'protocol_version': 1,
        'uptime_seconds': 42,
      },
      'livekit': <String, Object?>{
        'managed': true,
        'detail': 'supervised',
        'process': <String, Object?>{
          'state': 'running',
          'running': true,
          'pid': 1234,
          'started_at': '2026-12-25T07:59:00Z',
          'restart_count': 0,
          'max_restarts': 5,
          'last_exit_at': '2026-12-25T07:58:00Z',
          'last_error': 'timeout',
        },
        'health': <String, Object?>{
          'state': 'healthy',
          'ready': true,
          'last_checked_at': '2026-12-25T08:00:00Z',
          'latency_ms': 3,
          'consecutive_failures': 0,
          'last_error': 'probe unavailable',
        },
      },
      'registration': <String, Object?>{
        'state': 'unconfigured',
        'registered': false,
        'reason': 'server registration on the control plane is not configured on this host',
      },
      'public_reachability': <String, Object?>{
        'state': 'unverified',
        'reachable': false,
        'checked_at': '2026-12-25T08:00:00Z',
        'target': 'https://voice.example.com:7881',
        'reason': 'no public endpoint is configured; public reachability has not been verified',
      },
    };

Map<String, Object?> minimalSnapshotJson() => <String, Object?>{
      'schema_version': 1,
      'timestamp': '2026-12-25T08:00:00Z',
      'management': <String, Object?>{
        'ok': true,
        'state': 'running',
        'version': '',
        'service_mode': 'console',
        'protocol_version': 1,
        'uptime_seconds': 0,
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

void main() {
  group('StatusSnapshot JSON contract', () {
    test('fromJson and toJson round-trip all fields including omitempty', () {
      final Map<String, Object?> json = fullSnapshotJson();
      final StatusSnapshot snapshot = StatusSnapshot.fromJson(json);

      expect(snapshot.schemaVersion, 1);
      expect(snapshot.timestamp, '2026-12-25T08:00:00.000000000Z');
      expect(snapshot.hasSupportedSchemaVersion, isTrue);

      expect(snapshot.management.ok, isTrue);
      expect(snapshot.management.state, ManagementState.running);
      expect(snapshot.management.version, '0.1.0');
      expect(snapshot.management.serviceMode, 'windows-service');
      expect(snapshot.management.protocolVersion, 1);
      expect(snapshot.management.uptimeSeconds, 42);

      expect(snapshot.livekit.managed, isTrue);
      expect(snapshot.livekit.detail, 'supervised');
      expect(snapshot.livekit.process.state, ProcessState.running);
      expect(snapshot.livekit.process.running, isTrue);
      expect(snapshot.livekit.process.pid, 1234);
      expect(snapshot.livekit.process.startedAt, '2026-12-25T07:59:00Z');
      expect(snapshot.livekit.process.restartCount, 0);
      expect(snapshot.livekit.process.maxRestarts, 5);
      expect(snapshot.livekit.process.lastExitAt, '2026-12-25T07:58:00Z');
      expect(snapshot.livekit.process.lastError, 'timeout');
      expect(snapshot.livekit.health.state, HealthState.healthy);
      expect(snapshot.livekit.health.ready, isTrue);
      expect(snapshot.livekit.health.lastCheckedAt, '2026-12-25T08:00:00Z');
      expect(snapshot.livekit.health.latencyMillis, 3);
      expect(snapshot.livekit.health.consecutiveFailures, 0);
      expect(snapshot.livekit.health.lastError, 'probe unavailable');

      expect(snapshot.registration.state, RegistrationState.unconfigured);
      expect(snapshot.registration.registered, isFalse);
      expect(snapshot.registration.serverId, isNull);
      expect(snapshot.publicReachability.state, ReachabilityState.unverified);
      expect(snapshot.publicReachability.reachable, isFalse);
      expect(snapshot.publicReachability.target, 'https://voice.example.com:7881');

      expect(snapshot.toJson(), equals(json));
      expect(
        StatusSnapshot.fromJsonText(snapshot.toJsonText()).toJson(),
        equals(json),
      );
    });

    test('omits empty omitempty fields on toJson', () {
      final StatusSnapshot snapshot =
          StatusSnapshot.fromJson(minimalSnapshotJson());
      final Map<String, Object?> json = snapshot.toJson();

      expect(json, equals(minimalSnapshotJson()));
      final Map<String, Object?> livekit =
          json['livekit'] as Map<String, Object?>;
      expect(livekit.containsKey('detail'), isFalse);
      final Map<String, Object?> process =
          livekit['process'] as Map<String, Object?>;
      expect(process.containsKey('started_at'), isFalse);
      expect(process.containsKey('last_exit_at'), isFalse);
      expect(process.containsKey('last_error'), isFalse);
      final Map<String, Object?> health =
          livekit['health'] as Map<String, Object?>;
      expect(health.containsKey('latency_ms'), isFalse);
      expect(health.containsKey('last_checked_at'), isFalse);
      expect(health.containsKey('last_error'), isFalse);
    });

    test('rejects malformed JSON shapes and types', () {
      expect(() => StatusSnapshot.fromJson('not a map'),
          throwsA(isA<FormatException>()));
      expect(() => StatusSnapshot.fromJsonText('{invalid'),
          throwsA(isA<FormatException>()));
      final Map<String, Object?> bad = fullSnapshotJson();
      bad['schema_version'] = '1';
      expect(() => StatusSnapshot.fromJson(bad),
          throwsA(isA<FormatException>()));
      final Map<String, Object?> missing = fullSnapshotJson();
      missing.remove('public_reachability');
      expect(() => StatusSnapshot.fromJson(missing),
          throwsA(isA<FormatException>()));
    });

    test('parses all known enum values and maps unknown values safely', () {
      for (final ProcessState state in ProcessState.values) {
        expect(ProcessState.fromJson(state.value), state);
      }
      for (final HealthState state in HealthState.values) {
        expect(HealthState.fromJson(state.value), state);
      }
      for (final RegistrationState state in RegistrationState.values) {
        expect(RegistrationState.fromJson(state.value), state);
      }
      for (final ReachabilityState state in ReachabilityState.values) {
        expect(ReachabilityState.fromJson(state.value), state);
      }
      expect(ManagementState.fromJson('running'), ManagementState.running);
      expect(ManagementState.fromJson('future_state'), ManagementState.unknown);
      expect(ProcessState.fromJson('future_state'), ProcessState.unknown);
      expect(RegistrationState.fromJson('future_state'), RegistrationState.unknown);
      expect(ReachabilityState.fromJson('future_state'), ReachabilityState.unknown);
    });

    test('jsonDecode fromText round-trips with encode', () {
      final String text = jsonEncode(fullSnapshotJson());
      final StatusSnapshot snapshot = StatusSnapshot.fromJsonText(text);
      expect(jsonDecode(snapshot.toJsonText()), equals(fullSnapshotJson()));
    });
  });

  group('Honest defaults', () {
    test('unconfigured registration and unverified reachability match Go', () {
      final RegistrationStatus registration = RegistrationStatus.unconfigured();
      expect(registration.state, RegistrationState.unconfigured);
      expect(registration.registered, isFalse);
      expect(registration.serverId, isNull);
      expect(
        registration.reason,
        'server registration on the control plane is not configured on this host',
      );

      final PublicReachabilityStatus reachability =
          PublicReachabilityStatus.unverified();
      expect(reachability.state, ReachabilityState.unverified);
      expect(reachability.reachable, isFalse);
      expect(reachability.reason, 'no public endpoint check has been performed');

      final LiveKitStatus livekit = LiveKitStatus.unmanaged();
      expect(livekit.managed, isFalse);
      expect(livekit.process.state, ProcessState.stopped);
      expect(livekit.process.running, isFalse);
      expect(livekit.process.pid, 0);
      expect(livekit.health.state, HealthState.unknown);
      expect(livekit.health.ready, isFalse);
    });
  });
}
