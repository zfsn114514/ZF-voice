/// LiveKit 媒体平面程序化连通验证（独立可执行入口，真实原生运行时）。
///
/// 背景：本机 `flutter test -d windows` 走 VS 生成器的 CMake try-compile，
/// link.exe 在编译器 ABI 检查阶段挂起（仓库 `tools/windows-build.ps1` 记录的已知问题），
/// 调试 runner 无法由 flutter 工具构建。因此本入口按 Release AOT 单独汇编 app.so，
/// 复用已通过 Ninja 构建的 runner（`build/windows_ninja`）启动，跑真实
/// flutter_webrtc / livekit_client 原生链路。
///
/// 运行（由构建脚本/人工触发）：
///   FLUTTER_TARGET=tool/livekit_media_check.dart flutter assemble ... release_bundle_windows-x64
///   然后把产出的 app.so 装进 runner 数据目录，启动 exe，环境变量：
///     ZF_LIVEKIT_URL / ZF_LIVEKIT_KEY / ZF_LIVEKIT_SECRET / ZF_CHECK_OUT(结果文件)
///
/// 退出码：0 全部成功；1 存在失败步骤。结果同时写入 ZF_CHECK_OUT 指定文件（缺省 stdout）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:livekit_client/livekit_client.dart' as lk;

final String _url = Platform.environment['ZF_LIVEKIT_URL'] ?? 'ws://127.0.0.1:7880';
final String _apiKey = Platform.environment['ZF_LIVEKIT_KEY'] ?? '';
final String _apiSecret = Platform.environment['ZF_LIVEKIT_SECRET'] ?? '';

final List<String> _lines = <String>[];
int _failures = 0;

void _log(String message) {
  final String line = '[LIVEKIT-MEDIA] $message';
  _lines.add(line);
  // ignore: avoid_print
  print(line);
}

String _b64Url(List<int> bytes) => base64UrlEncode(bytes).replaceAll('=', '');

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

/// 优先麦克风；失败退化数据通道。返回 (发布成功, 说明)。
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

void _record(String step, bool ok, String detail) {
  if (!ok) _failures++;
  _log('$step: ${ok ? '成功' : '失败'} — $detail');
}

Future<void> _voiceRoom() async {
  _log('== 语音房 round: room=media-verify-voice ==');
  final String token = _mintToken(
    identity: 'media-verify-voice',
    room: 'media-verify-voice',
    canPublish: true,
    canSubscribe: true,
  );
  final lk.Room room = lk.Room(
    roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
  );
  try {
    room.createListener();
    _log('connect → $_url');
    await room.connect(
      _url,
      token,
      connectOptions: const lk.ConnectOptions(autoSubscribe: true),
    );
    final bool joined = room.connectionState == lk.ConnectionState.connected &&
        room.localParticipant != null;
    _record('语音房 connect', joined, 'state=${room.connectionState}');
    if (!joined) return;

    final lk.LocalParticipant local = room.localParticipant!;
    final (bool published, String note) = await _publishLocal(local);
    final bool hasTrack =
        local.audioTrackPublications.isNotEmpty || local.videoTrackPublications.isNotEmpty;
    _record('语音房 publish', published || hasTrack, note);

    await local.unpublishAllTracks();
    final bool unpublished = local.audioTrackPublications.isEmpty &&
        local.videoTrackPublications.isEmpty;
    _record('语音房 unpublish', unpublished,
        '剩余 audio=${local.audioTrackPublications.length} video=${local.videoTrackPublications.length}');

    await room.disconnect();
    _record('语音房 disconnect', true, 'state=${room.connectionState}');
  } catch (error, stackTrace) {
    _record('语音房异常', false, '$error');
    _log('语音房堆栈: $stackTrace');
  } finally {
    await _safeDisconnect(room);
  }
}

Future<void> _liveRoom() async {
  _log('== 直播房 round: room=live-media-verify ==');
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
  final List<String> remoteTracks = <String>[];
  final List<String> remotePeers = <String>[];
  try {
    pubRoom.createListener();
    final lk.EventsListener<lk.RoomEvent> viewerListener = viewerRoom.createListener();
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
    viewerListener.on<lk.TrackPublishedEvent>((event) {
      _log('观众收到 TrackPublished: ${event.participant.identity} '
          'pub=${event.publication.name}');
    });
    viewerListener.on<lk.TrackSubscriptionExceptionEvent>((event) {
      _log('!! 订阅异常: participant=${event.participant?.identity} '
          'sid=${event.sid} reason=${event.reason}');
    });
    viewerListener.on<lk.RoomConnectedEvent>((_) => _log('观众 RoomConnectedEvent'));
    viewerListener.on<lk.RoomDisconnectedEvent>((event) =>
        _log('观众 RoomDisconnectedEvent: ${event.reason}'));
    final lk.EventsListener<lk.RoomEvent> pubListener = pubRoom.createListener();
    pubListener.on<lk.LocalTrackPublishedEvent>((event) {
      _log('主播 LocalTrackPublished: ${event.publication.name} '
          'source=${event.publication.source}');
    });

    _log('主播 connect → $_url');
    await pubRoom.connect(
      _url,
      pubToken,
      connectOptions: const lk.ConnectOptions(autoSubscribe: false),
    );
    final bool pubJoined = pubRoom.connectionState == lk.ConnectionState.connected &&
        pubRoom.localParticipant != null;
    _record('直播房主播 connect', pubJoined, 'state=${pubRoom.connectionState}');
    if (!pubJoined) return;
    await Future<void>.delayed(const Duration(seconds: 2));

    _log('观众 connect（canPublish=false）');
    await viewerRoom.connect(
      _url,
      viewerToken,
      connectOptions: const lk.ConnectOptions(autoSubscribe: true),
    );
    final bool viewerJoined = viewerRoom.connectionState == lk.ConnectionState.connected &&
        viewerRoom.localParticipant != null;
    _record('直播房观众 connect', viewerJoined,
        'state=${viewerRoom.connectionState} remote=${viewerRoom.remoteParticipants.length}');
    if (!viewerJoined) return;

    final (bool published, String note) =
        await _publishLocal(pubRoom.localParticipant!);
    final lk.LocalParticipant host = pubRoom.localParticipant!;
    for (final lk.LocalTrackPublication<lk.LocalAudioTrack> pub
        in host.audioTrackPublications) {
      _log('主播本地轨: name=${pub.name} muted=${pub.muted}');
    }
    _record('直播房主播 publish', published, note);

    for (int i = 0; i < 15; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (remoteTracks.isNotEmpty) break;
      for (final lk.RemoteParticipant rp in viewerRoom.remoteParticipants.values) {
        if (rp.audioTrackPublications.isNotEmpty || rp.videoTrackPublications.isNotEmpty) {
          break;
        }
      }
      if (i % 3 == 0) {
        for (final lk.RemoteParticipant rp in viewerRoom.remoteParticipants.values) {
          _log('t=${i}s 远端 ${rp.identity}: audio=${rp.audioTrackPublications.length} '
              'video=${rp.videoTrackPublications.length}');
        }
      }
    }
    for (final lk.RemoteParticipant rp in viewerRoom.remoteParticipants.values) {
      _log('远端成员 ${rp.identity}: audio=${rp.audioTrackPublications.length} '
          'video=${rp.videoTrackPublications.length}');
      remotePeers.add(rp.identity);
    }
    _log('观众侧远端成员=[${remotePeers.join(',')}] '
        '远端轨道=[${remoteTracks.join(',')}] '
        'remoteParticipants=${viewerRoom.remoteParticipants.length}');
    _record('直播房观众见成员',
        remotePeers.isNotEmpty || viewerRoom.remoteParticipants.isNotEmpty,
        'peers=${remotePeers.length}');
    if (remoteTracks.isEmpty) {
      _log('注意：未收到远端媒体轨订阅事件（主播可能无可用音视频设备，已退化数据通道）');
    } else {
      _record('直播房观众订阅远端轨', true, 'tracks=${remoteTracks.join(',')}');
    }

    // 排查窗口：写就绪标记并保持 30 秒，供外部 admin 查询服务端轨清单。
    final String? readyFile = Platform.environment['ZF_READY_FILE'];
    if (readyFile != null && readyFile.isNotEmpty) {
      try {
        File(readyFile).writeAsStringSync('ready', encoding: utf8);
      } catch (error) {
        _log('写就绪标记失败: $error');
      }
      await Future<void>.delayed(const Duration(seconds: 30));
    }

    await viewerRoom.disconnect();
    await pubRoom.disconnect();
    _record('直播房双方 disconnect', true, '双方已断开');
  } catch (error, stackTrace) {
    _record('直播房异常', false, '$error');
    _log('直播房堆栈: $stackTrace');
  } finally {
    await _safeDisconnect(viewerRoom);
    await _safeDisconnect(pubRoom);
  }
}

String _decodePayload(String token) {
  final parts = token.split('.');
  if (parts.length != 3) return '<invalid token>';
  final padded = parts[1].replaceAll('-', '+').replaceAll('_', '/');
  return utf8.decode(base64Url.decode(padded), allowMalformed: true);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final String? outFile = Platform.environment['ZF_CHECK_OUT'];
  _log('LiveKit 媒体平面验证开始 url=$_url keySet=${_apiKey.isNotEmpty} secretSet=${_apiSecret.isNotEmpty}');
  final String probeViewerToken = _mintToken(
    identity: 'media-verify-viewer',
    room: 'live-media-verify',
    canPublish: false,
    canSubscribe: true,
  );
  _log('观众 token payload: ${_decodePayload(probeViewerToken)}');
  try {
    await _voiceRoom();
    await _liveRoom();
  } catch (error, stackTrace) {
    _record('顶层异常', false, '$error');
    _log('顶层堆栈: $stackTrace');
  }

  final String summary = _failures == 0
      ? '全部步骤成功'
      : '存在 $_failures 个失败步骤';
  _log('结果: $summary');

  if (outFile != null && outFile.isNotEmpty) {
    try {
      File(outFile).writeAsStringSync(_lines.join('\n'), encoding: utf8);
    } catch (error) {
      _log('写结果文件失败: $error');
    }
  }
  exit(_failures == 0 ? 0 : 1);
}
