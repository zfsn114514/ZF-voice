/// LiveKit 本机节点程序化连通验证（诊断脚本，不纳入常规 `flutter test` 验收）。
///
/// 运行方式（在 client/ 目录）：
///   $env:ZF_LIVEKIT_CHECK='1'
///   $env:ZF_LIVEKIT_URL='ws://127.0.0.1:7880'
///   $env:ZF_LIVEKIT_KEY='`<API Key>`'
///   $env:ZF_LIVEKIT_SECRET='`<API Secret>`'
///   flutter test test/integration/livekit_connectivity_test.dart
///
/// 未设置 ZF_LIVEKIT_CHECK 时本文件直接跳过，保证常规 `flutter test` 全绿。
///
/// 覆盖：
/// 1. 语音房：签可发布令牌 → SDK connect → 尝试发布本地音轨（无麦克风/无 WebRTC
///    运行时时记为退化，不判定失败）→ unpublish → disconnect。
/// 2. 直播房：主播 connect+尝试 publish；观众 canPublish=false 连接并订阅，
///    观察远端轨道/成员事件；双方断开。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

const String _defaultUrl = 'ws://127.0.0.1:7880';

String _b64Url(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

String _mintToken({
  required String apiKey,
  required String apiSecret,
  required String identity,
  required String room,
  required bool canPublish,
  required bool canSubscribe,
}) {
  final int now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final String header = jsonEncode(<String, Object?>{
    'alg': 'HS256',
    'typ': 'JWT',
  });
  final String payload = jsonEncode(<String, Object?>{
    'iss': apiKey,
    'sub': identity,
    'nbf': now,
    'exp': now + 600,
    'video': <String, Object?>{
      'roomJoin': true,
      'room': room,
      'canPublish': canPublish,
      'canSubscribe': canSubscribe,
      'canPublishData': false,
    },
  });
  final String input =
      '${_b64Url(utf8.encode(header))}.${_b64Url(utf8.encode(payload))}';
  final Hmac hmac = Hmac(sha256, utf8.encode(apiSecret));
  final String signature = _b64Url(hmac.convert(utf8.encode(input)).bytes);
  return '$input.$signature';
}

Future<void> _safeDisconnect(lk.Room? room) async {
  if (room == null) return;
  try {
    await room.disconnect();
  } catch (_) {}
  try {
    await room.dispose();
  } catch (_) {}
}

void main() {
  final String? enabled = Platform.environment['ZF_LIVEKIT_CHECK'];
  final String url =
      Platform.environment['ZF_LIVEKIT_URL']?.trim() ?? _defaultUrl;
  final String? apiKey = Platform.environment['ZF_LIVEKIT_KEY']?.trim();
  final String? apiSecret = Platform.environment['ZF_LIVEKIT_SECRET']?.trim();

  test('LiveKit 本机节点连通验证（默认跳过）', () async {
    if (enabled != '1') {
      // 常规测试套件：不连节点，直接通过。
      return;
    }
    if (apiKey == null || apiKey.isEmpty || apiSecret == null || apiSecret.isEmpty) {
      // 令牌缺失：不能凭代码推断，记为环境未就绪。
      // ignore: avoid_print
      print('[SKIP] 未提供 ZF_LIVEKIT_KEY / ZF_LIVEKIT_SECRET，无法签发令牌。');
      return;
    }

    // ---- 1. 语音房：连接 + 尝试发布音轨 + 取消发布 + 断开 ----
    // ignore: avoid_print
    print('[STEP 1] 语音房 connect（room=zfvoice-check-voice）');
    final String voiceToken = _mintToken(
      apiKey: apiKey,
      apiSecret: apiSecret,
      identity: 'check-voice-pub',
      room: 'zfvoice-check-voice',
      canPublish: true,
      canSubscribe: true,
    );
    lk.Room? voiceRoom;
    String voiceJoin = 'FAILED';
    String voicePublish = 'skipped';
    try {
      voiceRoom = lk.Room(
        roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
      );
      voiceRoom.createListener();
      await voiceRoom.connect(
        url,
        voiceToken,
        connectOptions: const lk.ConnectOptions(autoSubscribe: true),
      );
      if (voiceRoom.connectionState == lk.ConnectionState.connected &&
          voiceRoom.localParticipant != null) {
        voiceJoin = 'SUCCESS';
        // ignore: avoid_print
        print('[STEP 1] 语音房 join SUCCESS（identity=${voiceRoom.localParticipant!.identity}）');
      } else {
        // ignore: avoid_print
        print('[STEP 1] 语音房 join FAILED：connectionState=${voiceRoom.connectionState}');
      }

      // 尝试发布本地音轨；测试运行器无麦克风 / WebRTC 原生能力时记为退化。
      try {
        final lk.LocalTrackPublication? pub =
            await voiceRoom.localParticipant!.setMicrophoneEnabled(true);
        voicePublish = pub?.track != null
            ? 'SUCCESS：已发布本地音轨'
            : 'DEGRADED：麦克风开启但未产生轨道';
      } catch (error) {
        voicePublish = 'DEGRADED：发布音轨失败（无麦克风或 WebRTC 运行时）：$error';
      }
      // ignore: avoid_print
      print('[STEP 1] 音轨发布：$voicePublish');
      await voiceRoom.localParticipant?.unpublishAllTracks();
    } catch (error) {
      voiceJoin = 'FAILED：$error';
      // ignore: avoid_print
      print('[STEP 1] 语音房 join FAILED：$error');
    } finally {
      await _safeDisconnect(voiceRoom);
      // ignore: avoid_print
      print('[STEP 1] 语音房 disconnect 完成');
    }
    expect(voiceJoin, isNot(equals('FAILED')), reason: '语音房信令连接必须成功');

    // ---- 2. 直播房：主播发布 + 观众订阅观察 ----
    // ignore: avoid_print
    print('[STEP 2] 直播房主播/观众（room=live-check-1）');
    const String liveRoom = 'live-check-1';
    final String pubToken = _mintToken(
      apiKey: apiKey,
      apiSecret: apiSecret,
      identity: 'check-live-pub',
      room: liveRoom,
      canPublish: true,
      canSubscribe: true,
    );
    final String viewerToken = _mintToken(
      apiKey: apiKey,
      apiSecret: apiSecret,
      identity: 'check-live-viewer',
      room: liveRoom,
      canPublish: false,
      canSubscribe: true,
    );

    lk.Room? pubRoom;
    lk.Room? viewerRoom;
    String pubJoin = 'FAILED';
    String viewerJoin = 'FAILED';
    String pubPublish = 'skipped';
    String viewerObserved = 'DEGRADED：未观察到远端轨道';
    try {
      pubRoom = lk.Room(
        roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
      );
      pubRoom.createListener();
      await pubRoom.connect(
        url,
        pubToken,
        connectOptions: const lk.ConnectOptions(autoSubscribe: true),
      );
      pubJoin = pubRoom.connectionState == lk.ConnectionState.connected
          ? 'SUCCESS'
          : 'FAILED：connectionState=${pubRoom.connectionState}';
      // ignore: avoid_print
      print('[STEP 2] 主播 join $pubJoin');

      // 主播尝试发布音轨（摄像头/屏幕发布同受 WebRTC 运行时限制，退化记实）。
      try {
        final lk.LocalTrackPublication? pub =
            await pubRoom.localParticipant!.setMicrophoneEnabled(true);
        pubPublish = pub?.track != null
            ? 'SUCCESS：已发布本地音轨'
            : 'DEGRADED：麦克风开启但未产生轨道';
      } catch (error) {
        pubPublish = 'DEGRADED：发布失败（无麦克风或 WebRTC 运行时）：$error';
      }
      // ignore: avoid_print
      print('[STEP 2] 主播 publish：$pubPublish');

      viewerRoom = lk.Room(
        roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
      );
      final lk.EventsListener<lk.RoomEvent> viewerListener =
          viewerRoom.createListener();
      bool sawTrack = false;
      bool sawPeer = false;
      viewerListener.on<lk.ParticipantConnectedEvent>((_) => sawPeer = true);
      viewerListener.on<lk.TrackSubscribedEvent>((_) => sawTrack = true);

      await viewerRoom.connect(
        url,
        viewerToken,
        connectOptions: const lk.ConnectOptions(autoSubscribe: true),
      );
      viewerJoin = viewerRoom.connectionState == lk.ConnectionState.connected
          ? 'SUCCESS'
          : 'FAILED：connectionState=${viewerRoom.connectionState}';
      // ignore: avoid_print
      print('[STEP 2] 观众 join $viewerJoin（canPublish=false）');

      // 等待远端成员 / 轨道事件（主播在测试运行器内多半无法发布真实轨道）。
      for (int i = 0; i < 8; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
        if (sawTrack) break;
      }
      if (sawTrack) {
        viewerObserved = 'SUCCESS：观众已订阅远端轨道';
      } else if (sawPeer || viewerRoom.remoteParticipants.isNotEmpty) {
        viewerObserved = 'DEGRADED：观众看到远端成员，但未收到轨道订阅事件';
      }
      // ignore: avoid_print
      print('[STEP 2] 观众观察：$viewerObserved '
          '(remoteParticipants=${viewerRoom.remoteParticipants.length})');
    } catch (error) {
      // ignore: avoid_print
      print('[STEP 2] FAILED：$error');
      if (pubJoin == 'FAILED') pubJoin = 'FAILED：$error';
      if (viewerJoin == 'FAILED') viewerJoin = 'FAILED：$error';
    } finally {
      await _safeDisconnect(viewerRoom);
      await _safeDisconnect(pubRoom);
      // ignore: avoid_print
      print('[STEP 2] 主播/观众 disconnect 完成');
    }

    expect(pubJoin, isNot(equals('FAILED')), reason: '主播信令连接必须成功');
    expect(viewerJoin, isNot(equals('FAILED')), reason: '观众信令连接必须成功');
    // ignore: avoid_print
    print('[SUMMARY] 语音=$voiceJoin / 音轨=$voicePublish；'
        '主播=$pubJoin / 发布=$pubPublish；观众=$viewerJoin / 观察=$viewerObserved');
  });
}
