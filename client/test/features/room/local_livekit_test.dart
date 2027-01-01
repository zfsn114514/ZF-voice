import 'package:flutter_test/flutter_test.dart';
import 'package:zfvoice_client/features/room/local_livekit.dart';

void main() {
  test('本机验签通过时短路为 127.0.0.1:7880', () async {
    const String remote = 'wss://voice.zfsnnb.dpdns.org:443';
    const String token = 'site-issued-livekit-jwt';
    final String resolved = await preferLocalLivekit(
      remote,
      token: token,
      acceptsToken: (String got) async => got == token,
    );
    expect(resolved, kLocalLivekitUrl);
  });

  test('本机验签失败时保持站点下发地址', () async {
    const String remote = 'wss://voice.zfsnnb.dpdns.org:443';
    final String resolved = await preferLocalLivekit(
      remote,
      token: 'site-issued-livekit-jwt',
      acceptsToken: (String got) async => false,
    );
    expect(resolved, remote);
  });

  test('已是本机地址或缺令牌时不做探测', () async {
    bool probed = false;
    final String loopback = await preferLocalLivekit(
      kLocalLivekitUrl,
      token: 'tok',
      acceptsToken: (String got) async {
        probed = true;
        return true;
      },
    );
    expect(loopback, kLocalLivekitUrl);
    expect(probed, isFalse);

    final String noToken = await preferLocalLivekit(
      'wss://voice.zfsnnb.dpdns.org:443',
      token: null,
      acceptsToken: (String got) async {
        probed = true;
        return true;
      },
    );
    expect(noToken, 'wss://voice.zfsnnb.dpdns.org:443');
    expect(probed, isFalse);
  });
}
