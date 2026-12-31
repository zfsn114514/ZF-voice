/// LiveKit 媒体平面程序化连通验证（独立可执行入口，真实原生运行时）。
///
/// 背景：本机 `flutter test -d windows` 走 VS 生成器的 CMake try-compile，
/// link.exe 在编译器 ABI 检查阶段挂起（仓库 `tools/windows-build.ps1` 记录的已知问题），
/// 调试 runner 无法由 flutter 工具构建。因此本入口按 Release AOT 单独汇编 app.so，
/// 复用已通过 Ninja 构建的 runner（`build/windows_ninja`）启动，跑真实
/// flutter_webrtc / livekit_client 原生链路。
///
/// 运行（由构建脚本/人工触发）：
///   1) 把 `windows/flutter/ephemeral/generated_config.cmake` 的
///      FLUTTER_TARGET 指到本文件；
///   2) `cmake --build client\build\windows_ninja --target flutter_assemble`
///      生成 app.so，复制到 `runner\data\app.so`；
///   3) 启动 runner exe，环境变量：
///     ZF_LIVEKIT_URL / ZF_LIVEKIT_KEY / ZF_LIVEKIT_SECRET / ZF_CHECK_OUT(结果文件)
///     ZF_ROOM / ZF_PUB_ID / ZF_VIEW_ID / ZF_VIDEO_SOURCE(screen|camera)
///     ZF_WAIT_SECONDS / ZF_VERIFY_DIR(证据产物目录) / ZF_READY_FILE(就绪标记)
///
/// 证据采集：
///   - 主播 PC：connectionState / iceConnectionState 变化、本地/远端 SDP 候选清单、
///     outbound-rtp 的 bytesSent / framesEncoded / packetsSent；本地轨 muted/enabled/label/getSettings。
///   - 服务端：Twirp `RoomService/ListParticipants` 查主播 tracks / is_publisher /
///     state / client_protocol；观众 can_publish / can_subscribe。
///   - 观众：TrackSubscribedEvent 事件、RTCVideoRenderer 首帧回调、画面宽高、
///     inbound-rtp 的 bytesReceived / framesDecoded / framesReceived。
///
/// 退出码：0 视频上屏链路通过；1 存在失败步骤。结果同时写入 ZF_CHECK_OUT 指定文件。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:flutter_webrtc/src/native/desktop_capturer_impl.dart' as dc;
import 'package:livekit_client/livekit_client.dart' as lk;

final String _url = Platform.environment['ZF_LIVEKIT_URL'] ?? 'ws://127.0.0.1:7980';
final String _apiKey = Platform.environment['ZF_LIVEKIT_KEY'] ?? '';
final String _apiSecret = Platform.environment['ZF_LIVEKIT_SECRET'] ?? '';
final String _room = Platform.environment['ZF_ROOM'] ?? 'live-media-verify';
final String _pubId = Platform.environment['ZF_PUB_ID'] ?? 'media-verify-pub';
final String _viewId = Platform.environment['ZF_VIEW_ID'] ?? 'media-verify-viewer';
final String _videoSource =
    (Platform.environment['ZF_VIDEO_SOURCE'] ?? 'screen').toLowerCase();
final int _waitSeconds =
    int.tryParse(Platform.environment['ZF_WAIT_SECONDS'] ?? '') ?? 15;
final String? _verifyDir = Platform.environment['ZF_VERIFY_DIR'];

final List<String> _lines = <String>[];
int _failures = 0;

/// 视频上屏是否通过（主播出帧 + 观众解码出帧）。
bool _videoOk = false;

/// 音频轨是否验证通过（本机虚拟端点可能不产帧，未通过须如实记录）。
bool? _audioOk;
String? _audioNote;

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
  bool roomAdmin = false,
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
      'roomAdmin': roomAdmin,
      'canPublish': canPublish,
      'canSubscribe': canSubscribe,
      'canPublishData': true,
    },
  });
  final String input = '${_b64Url(utf8.encode(header))}.${_b64Url(utf8.encode(payload))}';
  final Hmac hmac = Hmac(sha256, utf8.encode(_apiSecret));
  return '$input.${_b64Url(hmac.convert(utf8.encode(input)).bytes)}';
}

/// ws://host:port → http://host:port（Twirp 走 HTTP 同一端口）。
String _httpBase(String livekitUrl) {
  final Uri uri = Uri.parse(livekitUrl);
  final String scheme = uri.scheme == 'wss' ? 'https' : 'http';
  return '$scheme://${uri.host}:${uri.port}';
}

Future<Object?> _twirpListParticipants(String base, String token) async {
  final Uri uri = Uri.parse('$base/twirp/livekit.RoomService/ListParticipants');
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest req = await client.postUrl(uri);
    req.headers.set('Authorization', 'Bearer $token');
    req.headers.contentType = ContentType.json;
    req.write(jsonEncode(<String, Object?>{'room': _room}));
    final HttpClientResponse resp = await req.close();
    final String body = await resp.transform(utf8.decoder).join();
    _log('Twirp ListParticipants HTTP ${resp.statusCode}: $body');
    if (resp.statusCode != HttpStatus.ok) return null;
    return jsonDecode(body);
  } catch (error) {
    _log('Twirp ListParticipants 失败: $error');
    return null;
  } finally {
    client.close();
  }
}

List<String> _candidateLines(String? sdp) {
  if (sdp == null) return const <String>[];
  return sdp
      .split('\n')
      .map((String e) => e.trim())
      .where((String e) => e.startsWith('a=candidate:'))
      .toList();
}

/// 汇总某条 PC 的 RTP 统计（outbound/inbound）。
Future<Map<String, Object?>> _rtpStats(rtc.RTCPeerConnection? pc) async {
  final Map<String, Object?> out = <String, Object?>{};
  if (pc == null) {
    out['pc'] = 'null';
    return out;
  }
  try {
    final List<rtc.StatsReport> reports = await pc.getStats();
    for (final rtc.StatsReport report in reports) {
      if (report.type != 'outbound-rtp' && report.type != 'inbound-rtp') continue;
      final Map<dynamic, dynamic> v = report.values;
      // 键必须用 StatsReport.id（原生层只把 values 子表放进 report.values，
      // 里面没有 id；若用 v['id'] 会让所有同类报告撞成同一个键，音频被视频覆盖）。
      final String key = '${report.type}:${report.id}';
      out[key] = <String, Object?>{
        'kind': v['kind'],
        if (v['bytesSent'] != null) 'bytesSent': v['bytesSent'],
        if (v['packetsSent'] != null) 'packetsSent': v['packetsSent'],
        if (v['framesEncoded'] != null) 'framesEncoded': v['framesEncoded'],
        if (v['bytesReceived'] != null) 'bytesReceived': v['bytesReceived'],
        if (v['packetsReceived'] != null) 'packetsReceived': v['packetsReceived'],
        if (v['framesReceived'] != null) 'framesReceived': v['framesReceived'],
        if (v['framesDecoded'] != null) 'framesDecoded': v['framesDecoded'],
        if (v['frameWidth'] != null) 'frameWidth': v['frameWidth'],
        if (v['frameHeight'] != null) 'frameHeight': v['frameHeight'],
      };
    }
  } catch (error) {
    out['statsError'] = '$error';
  }
  return out;
}

/// 取房间对应 PC（engine/transport 在 SDK 内为内部类型，这里走 dynamic 绕过可见性）。
rtc.RTCPeerConnection? _pcOf(lk.Room? room, String which) {
  if (room == null) return null;
  final dynamic engine = room.engine;
  final dynamic transport =
      which == 'publisher' ? engine?.publisher : engine?.subscriber;
  return transport?.pc as rtc.RTCPeerConnection?;
}

/// 轮询记录 PC 状态转移，返回最新快照。
Future<Map<String, String?>> _snapshotPc(
  lk.Room? room,
  String which,
  Map<String, String?> last,
) async {
  final rtc.RTCPeerConnection? pc = _pcOf(room, which);
  final Map<String, String?> snap = <String, String?>{};
  if (pc == null) {
    snap['connection'] = 'pc-null';
    snap['ice'] = 'pc-null';
  } else {
    try {
      snap['connection'] = (await pc.getConnectionState())?.toString();
    } catch (error) {
      snap['connection'] = 'err:$error';
    }
    try {
      snap['ice'] = (await pc.getIceConnectionState())?.toString();
    } catch (error) {
      snap['ice'] = 'err:$error';
    }
    try {
      final rtc.RTCSessionDescription? local = await pc.getLocalDescription();
      final List<String> localCands = _candidateLines(local?.sdp);
      snap['localCandidates'] = localCands.join(' | ');
      if (localCands.isNotEmpty && last['localCandidates'] != snap['localCandidates']) {
        _log('$which 本地候选(${localCands.length}): ${localCands.join(' | ')}');
      }
    } catch (_) {}
    try {
      final rtc.RTCSessionDescription? remote = await pc.getRemoteDescription();
      final List<String> remoteCands = _candidateLines(remote?.sdp);
      snap['remoteCandidates'] = remoteCands.join(' | ');
      if (remoteCands.isNotEmpty && last['remoteCandidates'] != snap['remoteCandidates']) {
        _log('$which 远端候选(${remoteCands.length}): ${remoteCands.join(' | ')}');
      }
    } catch (_) {}
  }
  if (last['connection'] != snap['connection'] || last['ice'] != snap['ice']) {
    _log('$which PC 状态转移: ${last['connection']}/${last['ice']} → '
        '${snap['connection']}/${snap['ice']}');
  }
  return snap;
}

void _record(String step, bool ok, String detail) {
  if (!ok) _failures++;
  _log('$step: ${ok ? '成功' : '失败'} — $detail');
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

/// 采集本地轨的设备层证据。
String _describeLocalTrack(lk.LocalTrackPublication<lk.LocalTrack> pub) {
  final lk.LocalTrack? track = pub.track;
  if (track == null) return 'name=${pub.name} track=<null>';
  final rtc.MediaStreamTrack rtcTrack = track.mediaStreamTrack;
  String settings = '<unavailable>';
  try {
    settings = rtcTrack.getSettings().toString();
  } catch (error) {
    settings = 'getSettings 不可用: $error';
  }
  return 'name=${pub.name} kind=${rtcTrack.kind} label=${rtcTrack.label} '
      'enabled=${rtcTrack.enabled} muted=${rtcTrack.muted} settings=$settings';
}

Future<void> _runRound() async {
  _log('== 直播房 round: room=$_room url=$_url source=$_videoSource '
      'keySet=${_apiKey.isNotEmpty} secretSet=${_apiSecret.isNotEmpty}');

  final String pubToken = _mintToken(
    identity: _pubId,
    room: _room,
    canPublish: true,
    canSubscribe: true,
  );
  final String viewerToken = _mintToken(
    identity: _viewId,
    room: _room,
    canPublish: false,
    canSubscribe: true,
  );
  final String adminToken = _mintToken(
    identity: 'media-verify-admin',
    room: _room,
    canPublish: false,
    canSubscribe: false,
    roomAdmin: true,
  );
  final String httpBase = _httpBase(_url);

  // 音频输入可通过环境变量指定设备与是否关闭 3A 处理：
  //   ZF_AUDIO_DEVICE_ID = WebRTC 采集设备 deviceId（缺省用系统默认麦克风）
  //   ZF_AUDIO_DSP=raw   = 关闭 echoCancellation / noiseSuppression / autoGainControl
  // 无真实声卡时可用「虚拟端点回环」验证音频链路：把测试音播到与采集设备成对的
  // 虚拟播放端点，AEC 会把同一张声卡的播放当成回声消掉，故 raw 模式下验证。
  final String audioDeviceId = (Platform.environment['ZF_AUDIO_DEVICE_ID'] ?? '').trim();
  final bool rawAudio = (Platform.environment['ZF_AUDIO_DSP'] ?? '').toLowerCase() == 'raw';

  final lk.Room pubRoom = lk.Room(
    roomOptions: lk.RoomOptions(
      adaptiveStream: false,
      dynacast: false,
      defaultAudioCaptureOptions: lk.AudioCaptureOptions(
        deviceId: audioDeviceId.isEmpty ? null : audioDeviceId,
        echoCancellation: !rawAudio,
        noiseSuppression: !rawAudio,
        autoGainControl: !rawAudio,
      ),
    ),
  );
  final lk.Room viewerRoom = lk.Room(
    roomOptions: const lk.RoomOptions(adaptiveStream: false, dynacast: false),
  );

  final List<String> remoteTracks = <String>[];
  final List<String> remotePeers = <String>[];
  final Set<String> publishedOnViewer = <String>{};
  bool firstFrame = false;
  int viewerVideoWidth = 0;
  int viewerVideoHeight = 0;
  rtc.RTCVideoRenderer? viewerRenderer;

  try {
    // ── 观众端先挂监听（时序先于 connect）───────────────────────────────
    final lk.EventsListener<lk.RoomEvent> viewerListener = viewerRoom.createListener();
    viewerListener.on<lk.ParticipantConnectedEvent>((event) {
      remotePeers.add(event.participant.identity);
      _log('观众看到远端成员: ${event.participant.identity}');
    });
    viewerListener.on<lk.TrackPublishedEvent>((event) {
      publishedOnViewer.add(event.publication.name);
      _log('观众收到 TrackPublished: ${event.participant.identity} '
          'pub=${event.publication.name} kind=${event.publication.kind}');
    });
    viewerListener.on<lk.TrackSubscribedEvent>((event) {
      final lk.Track track = event.track;
      final String kind = track is lk.RemoteVideoTrack ? 'video' : 'audio';
      remoteTracks.add(kind);
      _log('观众订阅到远端 $kind 轨道: ${event.publication.name} '
          'source=${event.publication.source}');
      if (track is lk.RemoteVideoTrack) {
        unawaited(_attachViewerRenderer(track, (
          rtc.RTCVideoRenderer? renderer,
          int width,
          int height,
        ) {
          viewerRenderer = renderer;
          viewerVideoWidth = width;
          viewerVideoHeight = height;
          firstFrame = true;
        }));
      }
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

    // ── 主播进房 ───────────────────────────────────────────────────────
    _log('主播 connect → $_url');
    await pubRoom.connect(
      _url,
      pubToken,
      connectOptions: const lk.ConnectOptions(autoSubscribe: false),
    );
    final bool pubJoined = pubRoom.connectionState == lk.ConnectionState.connected &&
        pubRoom.localParticipant != null;
    _record('主播 connect', pubJoined, 'state=${pubRoom.connectionState}');
    if (!pubJoined) return;

    final Map<String, String?> pubLast = <String, String?>{};
    await _snapshotPc(pubRoom, 'publisher', pubLast);

    // ── 主播发布：麦克风（尽力）+ 视频（屏幕共享/摄像头）─────────────────
    final lk.LocalParticipant local = pubRoom.localParticipant!;

    // 音频：本机多为虚拟端点，失败/不产帧须如实记录，不阻断视频主线。
    bool audioPublished = false;
    try {
      final lk.LocalTrackPublication? micPub = await local.setMicrophoneEnabled(true);
      if (micPub?.track != null) {
        audioPublished = true;
        _audioNote = '本地麦克风轨已建立';
        _log('主播本地音轨: ${_describeLocalTrack(micPub as lk.LocalTrackPublication<lk.LocalTrack>)}');
      } else {
        _audioNote = '麦克风开启但未产生轨道';
        _log('主播麦克风: 已启用但无轨道');
      }
    } catch (micError) {
      _audioNote = '麦克风发布失败: $micError';
      _log('主播麦克风发布失败: $micError');
    }

    // 视频：默认屏幕共享（本机无摄像头）；ZF_VIDEO_SOURCE=camera 时走摄像头。
    bool videoPublished = false;
    Object? videoError;
    try {
      if (_videoSource == 'camera') {
        await local.setCameraEnabled(true);
      } else {
        final String? sourceId = await _pickScreenSourceId();
        await local.setScreenShareEnabled(
          true,
          screenShareCaptureOptions: lk.ScreenShareCaptureOptions(
            maxFrameRate: 30,
            sourceId: sourceId,
            params: lk.VideoParameters(
              dimensions: lk.VideoDimensions(1280, 720),
              encoding: lk.VideoEncoding(
                maxFramerate: 30,
                maxBitrate: 2500000,
              ),
            ),
          ),
        );
      }
      videoPublished = local.videoTrackPublications.isNotEmpty;
    } catch (error) {
      videoError = error;
      _log('主播视频发布失败: $error');
    }
    for (final lk.LocalTrackPublication<lk.LocalAudioTrack> pub in local.audioTrackPublications) {
      _log('主播本地音轨清单: ${_describeLocalTrack(pub)}');
    }
    for (final lk.LocalTrackPublication<lk.LocalVideoTrack> pub in local.videoTrackPublications) {
      _log('主播本地视频轨清单: ${_describeLocalTrack(pub)}');
    }
    _record('主播 publish 视频', videoPublished,
        'video=${local.videoTrackPublications.length} audio=${local.audioTrackPublications.length} '
        'videoError=$videoError');

    // 等待 ICE / SDP 协商落地。
    for (int i = 0; i < _waitSeconds; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final Map<String, String?> snap = await _snapshotPc(pubRoom, 'publisher', pubLast);
      pubLast.addAll(snap);
      if (i % 3 == 0) {
        final Map<String, Object?> stats = await _rtpStats(_pcOf(pubRoom, 'publisher'));
        _log('t=${i}s publisher 状态=${snap['connection']}/${snap['ice']} stats=$stats');
      }
    }

    // 主播最终 outbound 统计。
    final Map<String, Object?> pubStats = await _rtpStats(_pcOf(pubRoom, 'publisher'));
    _log('主播 outbound 最终统计: $pubStats');
    final num? videoBytesSent = _numRtp(pubStats, 'outbound-rtp', 'bytesSent',
        kind: 'video');
    final num? videoFramesEncoded = _numRtp(pubStats, 'outbound-rtp', 'framesEncoded',
        kind: 'video');
    final num? audioBytesSent = _numRtp(pubStats, 'outbound-rtp', 'bytesSent',
        kind: 'audio');
    _log('主播视频: bytesSent=$videoBytesSent framesEncoded=$videoFramesEncoded; '
        '主播音频: bytesSent=$audioBytesSent');

    // 服务端轨清单（活跃窗口内）。
    final Object? pubParticipants = await _twirpListParticipants(httpBase, adminToken);
    final Map<String, Object?>? pubPeer = _participantOf(pubParticipants, _pubId);
    _log('服务端主播记录: ${pubPeer ?? '<未查到>'}');
    final int pubTrackCount = _trackCount(pubPeer);
    final bool isPublisher = pubPeer?['is_publisher'] == true;
    _record('服务端见主播轨', pubTrackCount > 0,
        'tracks=$pubTrackCount is_publisher=$isPublisher '
        'state=${pubPeer?['state']} client_protocol=${pubPeer?['client_protocol']}');

    // ── 观众进房 ───────────────────────────────────────────────────────
    _log('观众 connect（canPublish=false）');
    try {
      await viewerRoom.connect(
        _url,
        viewerToken,
        connectOptions: const lk.ConnectOptions(autoSubscribe: true),
      );
    } catch (viewerError) {
      _log('观众 connect 异常: $viewerError');
    }
    final bool viewerJoined = viewerRoom.connectionState == lk.ConnectionState.connected &&
        viewerRoom.localParticipant != null;
    _record('观众 connect', viewerJoined,
        'state=${viewerRoom.connectionState} remote=${viewerRoom.remoteParticipants.length}');

    // 无论 connect 是否成功，立即转储 subscriber PC 状态与候选（ICE 证据）。
    final Map<String, String?> earlySub =
        await _snapshotPc(viewerRoom, 'subscriber', <String, String?>{});
    _log('观众 subscriber 初始快照: $earlySub');

    final Map<String, String?> viewLast = <String, String?>{};
    int inboundVideoFramesDecoded = 0;
    num inboundVideoBytesReceived = 0;
    int inboundVideoFramesReceived = 0;
    num inboundAudioBytesReceived = 0;

    for (int i = 0; i < _waitSeconds; i++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      final Map<String, String?> snap = await _snapshotPc(viewerRoom, 'subscriber', viewLast);
      viewLast.addAll(snap);
      final Map<String, Object?> stats = await _rtpStats(_pcOf(viewerRoom, 'subscriber'));
      final num? vFrames = _numRtp(stats, 'inbound-rtp', 'framesDecoded', kind: 'video');
      final num? vBytes = _numRtp(stats, 'inbound-rtp', 'bytesReceived', kind: 'video');
      final num? vRecv = _numRtp(stats, 'inbound-rtp', 'framesReceived', kind: 'video');
      final num? aBytes = _numRtp(stats, 'inbound-rtp', 'bytesReceived', kind: 'audio');
      if (vFrames != null) inboundVideoFramesDecoded = vFrames.toInt();
      if (vBytes != null) inboundVideoBytesReceived = vBytes;
      if (vRecv != null) inboundVideoFramesReceived = vRecv.toInt();
      if (aBytes != null) inboundAudioBytesReceived = aBytes;
      if (i % 3 == 0) {
        _log('t=${i}s subscriber 状态=${snap['connection']}/${snap['ice']} '
            'remotePeers=${viewerRoom.remoteParticipants.length} '
            'subscribed=$remoteTracks inboundVideo decoded=$vFrames bytes=$vBytes '
            'framesRecv=$vRecv inboundAudioBytes=$aBytes');
      }
      if (remoteTracks.isNotEmpty && inboundVideoFramesDecoded > 0 && i >= 3) break;
    }

    final Map<String, Object?> viewStats = await _rtpStats(_pcOf(viewerRoom, 'subscriber'));
    _log('观众 inbound 最终统计: $viewStats');
    _log('观众: 订阅轨=$remoteTracks 远端成员=$remotePeers '
        '首帧=$firstFrame 画面=${viewerVideoWidth}x$viewerVideoHeight '
        'framesDecoded=$inboundVideoFramesDecoded '
        'bytesReceived=$inboundVideoBytesReceived '
        'framesReceived=$inboundVideoFramesReceived '
        'audioBytesReceived=$inboundAudioBytesReceived');

    final Object? viewParticipants = await _twirpListParticipants(httpBase, adminToken);
    final Map<String, Object?>? viewPeer = _participantOf(viewParticipants, _viewId);
    _log('服务端观众记录: ${viewPeer ?? '<未查到>'}');

    // ── 结论判定 ──────────────────────────────────────────────────────
    _videoOk = videoPublished &&
        (videoFramesEncoded ?? 0) > 0 &&
        remoteTracks.contains('video') &&
        inboundVideoFramesDecoded > 0 &&
        inboundVideoBytesReceived > 0 &&
        firstFrame;

    // 音频 E2E 判定：主播确实发出音频 RTP，且观众端确实收到音频 RTP。
    _audioOk = audioPublished &&
        (audioBytesSent ?? 0) > 0 &&
        inboundAudioBytesReceived > 0;
    if (audioPublished && (audioBytesSent ?? 0) <= 0) {
      _audioNote = '本地轨已建立但 outbound bytesSent=0（虚拟端点可能不产帧）';
    } else if (audioPublished && inboundAudioBytesReceived <= 0) {
      _audioNote = '主播已发出音频，但观众端未收到音频 RTP';
    } else if (_audioOk == true) {
      _audioNote = '主播 outbound bytesSent=$audioBytesSent，'
          '观众 inbound audio bytesReceived=$inboundAudioBytesReceived';
    }
    _record('观众订阅并上屏视频', _videoOk,
        'framesDecoded=$inboundVideoFramesDecoded '
        'bytesReceived=$inboundVideoBytesReceived 首帧=$firstFrame');
    _record('音频轨出帧', _audioOk == true,
        _audioNote ?? 'bytesSent=$audioBytesSent');

    // 证据产物：把最终 stats 落盘到 ZF_VERIFY_DIR。
    final String? verifyDir = _verifyDir;
    if (verifyDir != null && verifyDir.isNotEmpty) {
      try {
        Directory(verifyDir).createSync(recursive: true);
        final File evidence = File('$verifyDir/media-evidence.json');
        evidence.writeAsStringSync(
          jsonEncode(<String, Object?>{
            'url': _url,
            'room': _room,
            'videoSource': _videoSource,
            'videoOk': _videoOk,
            'audioOk': _audioOk,
            'audioNote': _audioNote,
            'publisherStats': pubStats,
            'viewerStats': viewStats,
            'remoteTracks': remoteTracks,
            'remotePeers': remotePeers,
            'viewerResolution': '${viewerVideoWidth}x$viewerVideoHeight',
            'firstFrame': firstFrame,
            'serverPublisher': pubPeer,
            'serverViewer': viewPeer,
          }),
          encoding: utf8,
        );
        _log('证据已写入: ${evidence.path}');
      } catch (error) {
        _log('证据落盘失败: $error');
      }
    }

    final String? readyFile = Platform.environment['ZF_READY_FILE'];
    if (readyFile != null && readyFile.isNotEmpty) {
      try {
        File(readyFile).writeAsStringSync('ready', encoding: utf8);
      } catch (error) {
        _log('写就绪标记失败: $error');
      }
      await Future<void>.delayed(const Duration(seconds: 30));
    }
  } catch (error, stackTrace) {
    _record('直播房异常', false, '$error');
    _log('直播房堆栈: $stackTrace');
  } finally {
    if (viewerRenderer != null) {
      try {
        await viewerRenderer!.dispose();
      } catch (_) {}
    }
    await _safeDisconnect(viewerRoom);
    await _safeDisconnect(pubRoom);
  }
}

/// 枚举本机桌面采集源（屏幕），返回第一个屏幕的 sourceId。
Future<String?> _pickScreenSourceId() async {
  try {
    final List<rtc.DesktopCapturerSource> sources =
        await dc.DesktopCapturerNative.instance.getSources(
      types: <rtc.SourceType>[rtc.SourceType.Screen],
    );
    for (final rtc.DesktopCapturerSource source in sources) {
      _log('桌面采集源: type=${source.type} id=${source.id} name=${source.name}');
    }
    return sources.isEmpty ? null : sources.first.id;
  } catch (error) {
    _log('桌面源枚举失败: $error');
    return null;
  }
}

Future<void> _attachViewerRenderer(
  lk.RemoteVideoTrack track,
  void Function(rtc.RTCVideoRenderer?, int width, int height) onFirstFrame,
) async {
  final rtc.RTCVideoRenderer renderer = rtc.RTCVideoRenderer();
  try {
    await renderer.initialize();
    renderer.onFirstFrameRendered = () {
      onFirstFrame(renderer, renderer.videoWidth, renderer.videoHeight);
    };
    renderer.srcObject = track.mediaStream;
    _log('观众渲染器已挂载: ${track.mediaStream.id}');
  } catch (error) {
    _log('观众渲染器挂载失败: $error');
  }
}

num? _numRtp(
  Map<String, Object?> stats,
  String type,
  String field, {
  String? kind,
}) {
  num? best;
  stats.forEach((String key, Object? value) {
    if (!key.startsWith('$type:')) return;
    if (value is! Map<String, Object?>) return;
    if (kind != null && value['kind'] != kind) return;
    final Object? v = value[field];
    if (v is num) {
      best = (best ?? 0) + v;
    }
  });
  return best;
}

Map<String, Object?>? _participantOf(Object? decoded, String identity) {
  if (decoded is! Map<String, Object?>) return null;
  final Object? list = decoded['participants'];
  if (list is! List<Object?>) return null;
  for (final Object? entry in list) {
    if (entry is Map<String, Object?> && entry['identity'] == identity) {
      return entry;
    }
  }
  return null;
}

int _trackCount(Map<String, Object?>? participant) {
  if (participant == null) return 0;
  final Object? tracks = participant['tracks'];
  if (tracks is List<Object?>) return tracks.length;
  return 0;
}

String _decodePayload(String token) {
  final List<String> parts = token.split('.');
  if (parts.length != 3) return '<invalid token>';
  String padded = parts[1].replaceAll('-', '+').replaceAll('_', '/');
  while (padded.length % 4 != 0) {
    padded += '=';
  }
  return utf8.decode(base64.decode(padded), allowMalformed: true);
}

/// 系统音频（display audio / WASAPI loopback）采集探针。
///
/// 多写法尝试 `getDisplayMedia`，记录返回流里的音频轨数量与 settings；
/// 由环境变量 `ZF_PROBE_DISPLAY_AUDIO=1` 触发。配合原生源码证据判断：
/// flutter_webrtc 0.12.12+hotfix.1 桌面 `GetDisplayMedia` 的 `audioTracks` 被
/// 硬编码为空列表，不读取 audio 约束（common/cpp/src/flutter_screen_capture.cc）。
Future<void> _probeDisplayAudio() async {
  final String? sourceId = await _pickScreenSourceId();
  final List<Object?> variants = <Object?>[
    'loopback',
    true,
    <String, Object?>{'echoCancellation': false, 'noiseSuppression': false},
  ];
  for (final Object? audio in variants) {
    try {
      // ignore: deprecated_member_use
      final rtc.MediaStream stream = await rtc.MediaDevices.getDisplayMedia(
        <String, Object?>{
          'video': <String, Object?>{
            'deviceId': <String, Object?>{'exact': sourceId ?? '0'},
          },
          'audio': audio,
        },
      );
      final List<rtc.MediaStreamTrack> audioTracks = stream.getAudioTracks();
      _log('display-audio 探针 audio=$audio => audioTracks=${audioTracks.length} '
          'videoTracks=${stream.getVideoTracks().length}');
      for (final rtc.MediaStreamTrack t in audioTracks) {
        _log('  audio track label=${t.label} enabled=${t.enabled} muted=${t.muted} '
            'settings=${t.getSettings()}');
      }
      for (final rtc.MediaStreamTrack t in stream.getTracks()) {
        await t.stop();
      }
    } catch (error) {
      _log('display-audio 探针 audio=$audio 失败: $error');
    }
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final String? outFile = Platform.environment['ZF_CHECK_OUT'];
  _log('LiveKit 媒体平面验证开始 url=$_url keySet=${_apiKey.isNotEmpty} '
      'secretSet=${_apiSecret.isNotEmpty} room=$_room');
  final String probeViewerToken = _mintToken(
    identity: _viewId,
    room: _room,
    canPublish: false,
    canSubscribe: true,
  );
  try {
    _log('观众 token payload: ${_decodePayload(probeViewerToken)}');
  } catch (error) {
    _log('观众 token payload 解码忽略: $error');
  }
  if (Platform.environment['ZF_PROBE_DISPLAY_AUDIO'] == '1') {
    await _probeDisplayAudio();
  }
  try {
    await _runRound();
  } catch (error, stackTrace) {
    _record('顶层异常', false, '$error');
    _log('顶层堆栈: $stackTrace');
  }

  final String summary = _failures == 0
      ? '全部步骤成功'
      : '存在 $_failures 个失败步骤';
  _log('结果: $summary | videoOk=$_videoOk audioOk=$_audioOk ${_audioNote ?? ''}');

  if (outFile != null && outFile.isNotEmpty) {
    try {
      File(outFile).writeAsStringSync(_lines.join('\n'), encoding: utf8);
    } catch (error) {
      _log('写结果文件失败: $error');
    }
  }
  exit(_failures == 0 ? 0 : 1);
}
