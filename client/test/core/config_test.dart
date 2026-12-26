import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/core/config.dart';
import 'package:zfvoice_client/features/local_management/local_management.dart';

void main() {
  test('status and IPC constants match the frozen Go contract', () {
    expect(AppConfig.statusSchemaVersion, 1);
    expect(AppConfig.ipcProtocolVersion, 1);
    expect(IpcProtocol.version, 1);
    expect(IpcProtocol.minVersion, 1);
    expect(IpcProtocol.maxVersion, 1);
    expect(IpcProtocol.maxMessageBytes, 64 * 1024);
    expect(AppConfig.defaultWindowsPipeName, r'\\.\pipe\ZFVoiceHost.Mgmt.v1');
    expect(IpcActions.hostStatus, 'host.status');
    expect(IpcActions.liveKitStatus, 'livekit.status');
  });

  test('attachment limit and public reachability cache TTL match spec', () {
    expect(AppConfig.maxAttachmentBytes, 8 * 1024 * 1024);
    expect(AppConfig.publicReachabilityCacheTtl, const Duration(seconds: 15));
  });

  test('control plane base URL has no hardcoded default; runtime injects it', () {
    expect(AppConfig.controlPlaneBaseUrl, isNull);
  });
}
