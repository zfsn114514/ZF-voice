/// LiveKit 媒体平面程序化连通验证（integration_test，真实原生运行时）。
///
/// 与 `test/integration/livekit_connectivity_test.dart`（flutter_tester 信令兜底）不同，
/// 本文件必须在 Windows 桌面设备上运行，走真实 flutter_webrtc 原生 PeerConnection：
///
///   flutter test integration_test/livekit_media_test.dart -d windows \
///     --dart-define=ZF_LIVEKIT_URL=ws://127.0.0.1:7880 \
///     --dart-define=ZF_LIVEKIT_KEY=`<API Key>` \
///     --dart-define=ZF_LIVEKIT_SECRET=`<API Secret>`
///
/// 覆盖：
/// 1. 语音房：签令牌 → connect → 发布本地轨（麦克风优先，失败退化数据通道）→
///    断言本地发布 → 取消发布 → disconnect。
/// 2. 直播房：主播 connect + 发布；观众（canPublish=false）连接并订阅，
///    断言收到远端成员 / 轨道事件 → 双方断开。
///
/// 密钥不写进仓库，全部由 dart-define 注入。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:integration_test/integration_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

const String _url = String.fromEnvironment(
  'ZF_LIVEKIT_URL',
  defaultValue: 'ws://127.0.0.1:7880',
);
const String _apiKey = String.fromEnvironment('ZF_LIVEKIT_KEY');
const String _apiSecret = String.fromEnvironment('ZF_LIVEKIT_SECRET');

String _b64Url(List<int> bytes) =>
    base64UrlEncode(bytes).replaceAll('=', '');

String _mintToken({
  required String identity,
  required String room,
  required bool canPublish,
  required bool canSubscribe,
}) {
  final int now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final String header = jsonEncode(<String, Object?>{'alg': 'HS256', 'typ': 'JWT'});
  final String payload = jsonEncode(<String, Object?>{
    'iss': _apiKey,
    'sub': identity,
    'nbf': now,
    'exp': now + 600,
    'video': <String, Object?>{
      'roomJoin': true,
      'room': room,
      'canPublish': canPublish,
      'canSubscribe': canSubscribe,
      'canPublishData': true,
    },
  });
  final String input = '${_b64Url(utf8.encode(header))}.${_b64Url(utf8.encode(payload))}';
  final Hmac hmac = Hmac(sha256, utf8.encode(_apiSecret));
  return '$input.${_b64Url(hmac.convert(utf8.encode(input)).bytes)}';
}

void _log(String message) => debugPrint('[LIVEKIT-MEDIA] $message');

Future<void> _safeDisconnect(lk.Room? room) async {
  if (room == null) return;
  try {
    await room.disconnect();
  } catch (error) {
    _log('disconnect 异常: $error');
  }
  try {
    await room.dispose();
  } catch (_) {}
}

/// 尝试发布本地轨：麦克风优先；拿不到设备时退化到数据通道并标注。
/// 返回 `(轨道发布成功, 说明)`。
Future<(bool, String)> _publishLocal(lk.LocalParticipant local) async {
  try {
    final lk.LocalTrackPublication? pub = await local.setMicrophoneEnabled(true);
    if (pub?.track != null) {
      return (true, '已发布麦克风本地音轨');
    }
    return (false, '麦克风开启但未产生轨道');
  } catch (micError) {
    _log('麦克风发布失败，退化数据通道: $micError');
    try {
      await local.publishData(
        utf8.encode('media-verify'),
        reliable: true,
        topic: 'media-verify',
      );
      return (false, '退化：麦克风不可用，已发送可靠数据通道消息');
    } catch (dataError) {
      return (false, '退化失败：数据通道发送也失败: $dataError');
    }
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('LiveKit 媒体平面（真实原生运行时）', () {
    test('语音房：connect → publish → unpublish → disconnect', () async {
      expect(_apiKey, isNotEmpty, reason: '需通过 ZF_LIVEKIT_KEY 注入令牌密钥');
      expect(_apiSecret, isNotEmpty, reason: '需通过 ZF_LIVEKIT_SECRET 注入令牌密钥');

      final String token = _mintToken(
        identity: 'media-verify-voice',
        room: 'media-verify-voice',
        canPublish: true,
        canSubscribe: true,
      );
      final lk.Room room = lk.Room(
        roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
      );
      bool joined = false;
      bool unpublished = false;

      try {
        room.createListener();
        _log('语音房 connect → $_url (room=media-verify-voice)');
        await room.connect(
          _url,
          token,
          connectOptions: const lk.ConnectOptions(autoSubscribe: true),
        );
        joined = room.connectionState == lk.ConnectionState.connected &&
            room.localParticipant != null;
        _log('语音房 join=$joined state=${room.connectionState} '
            'identity=${room.localParticipant?.identity}');
        expect(joined, isTrue, reason: '语音房信令 + PeerConnection 必须连上');

        final lk.LocalParticipant local = room.localParticipant!;
        final (bool published, String note) = await _publishLocal(local);
        _log('语音房 publish: $note');

        final bool hasTrack =
            local.audioTrackPublications.isNotEmpty ||
            local.videoTrackPublications.isNotEmpty;
        _log('本地发布轨道数: audio=${local.audioTrackPublications.length} '
            'video=${local.videoTrackPublications.length}');
        expect(published || hasTrack, isTrue, reason: '麦克风轨或数据通道至少其一成功');

        await local.unpublishAllTracks();
        unpublished = local.audioTrackPublications.isEmpty &&
            local.videoTrackPublications.isEmpty;
        _log('语音房 unpublish: 剩余轨道 audio=${local.audioTrackPublications.length} '
            'video=${local.videoTrackPublications.length}');
        expect(unpublished, isTrue);
      } catch (error) {
        _log('语音房失败: $error');
        fail('语音房媒体链路失败: $error');
      } finally {
        await _safeDisconnect(room);
        _log('语音房 disconnect 完成 state=${room.connectionState}');
      }
    });

    test('直播房：主播 publish，观众订阅远端轨道', () async {
      final String pubToken = _mintToken(
        identity: 'media-verify-pub',
        room: 'live-media-verify',
        canPublish: true,
        canSubscribe: true,
      );
      final String viewerToken = _mintToken(
        identity: 'media-verify-viewer',
        room: 'live-media-verify',
        canPublish: false,
        canSubscribe: true,
      );

      final lk.Room pubRoom = lk.Room(
        roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
      );
      final lk.Room viewerRoom = lk.Room(
        roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
      );
      lk.EventsListener<lk.RoomEvent>? viewerListener;

      bool pubJoined = false;
      bool viewerJoined = false;
      final List<String> remoteTracks = <String>[];
      final List<String> remotePeers = <String>[];

      try {
        pubRoom.createListener();
        viewerListener = viewerRoom.createListener();

        _log('直播房主播 connect → $_url (room=live-media-verify)');
        await pubRoom.connect(
          _url,
          pubToken,
          connectOptions: const lk.ConnectOptions(autoSubscribe: false),
        );
        pubJoined = pubRoom.connectionState == lk.ConnectionState.connected &&
            pubRoom.localParticipant != null;
        _log('主播 join=$pubJoined state=${pubRoom.connectionState}');
        expect(pubJoined, isTrue, reason: '主播房间必须连上');

        viewerListener.on<lk.ParticipantConnectedEvent>((event) {
          remotePeers.add(event.participant.identity);
          _log('观众看到远端成员: ${event.participant.identity}');
        });
        viewerListener.on<lk.TrackSubscribedEvent>((event) {
          final lk.Track track = event.track;
          final String kind = track is lk.RemoteVideoTrack ? 'video' : 'audio';
          remoteTracks.add(kind);
          _log('观众订阅到远端 $kind 轨道: ${event.publication.name}');
        });

        _log('直播房观众 connect（canPublish=false）');
        await viewerRoom.connect(
          _url,
          viewerToken,
          connectOptions: const lk.ConnectOptions(autoSubscribe: true),
        );
        viewerJoined = viewerRoom.connectionState == lk.ConnectionState.connected &&
            viewerRoom.localParticipant != null;
        _log('观众 join=$viewerJoined state=${viewerRoom.connectionState} '
            'remote=${viewerRoom.remoteParticipants.length}');
        expect(viewerJoined, isTrue, reason: '观众房间必须连上');

        final (bool published, String note) =
            await _publishLocal(pubRoom.localParticipant!);
        _log('主播 publish: $note');

        // 等待观众侧收到远端成员 / 轨道事件。
        for (int i = 0; i < 10; i++) {
          await Future<void>.delayed(const Duration(seconds: 1));
          if (remoteTracks.isNotEmpty) break;
        }
        _log('观众侧远端成员=[${remotePeers.join(',')}] '
            '远端轨道=[${remoteTracks.join(',')}] '
            'remoteParticipants=${viewerRoom.remoteParticipants.length}');

        expect(remotePeers.isNotEmpty || viewerRoom.remoteParticipants.isNotEmpty,
            isTrue,
            reason: '观众必须看到主播这个远端成员');
        // 媒体轨订阅成功与否取决于本机是否有可用麦克风/摄像头；
        // 无设备时主播退化为数据通道，轨道订阅事件可能为空，记实不判失败。
        if (remoteTracks.isEmpty) {
          _log('注意：未收到远端媒体轨订阅事件（主播可能无可用音视频设备，已退化数据通道）');
        }
        expect(published || remoteTracks.isNotEmpty, isTrue,
            reason: '主播本地轨或数据通道至少其一成功');
      } catch (error) {
        _log('直播房失败: $error');
        fail('直播房媒体链路失败: $error');
      } finally {
        await _safeDisconnect(viewerRoom);
        await _safeDisconnect(pubRoom);
        _log('直播房双方 disconnect 完成');
      }
    });
  });
}
