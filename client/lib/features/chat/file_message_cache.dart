/// 聊天消息落盘缓存（FR-08 / AC-17）：`messages_cache.json`，按频道各自保留
/// 最近 200 条，超出按 `createdAt` LRU 淘汰；服务端不落历史，本地重启可见。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../../core/config.dart';
import 'message_cache.dart';

/// 文件实现：损坏 / IO 失败按空缓存处理，不阻塞主界面渲染。
class FileMessageCache implements MessageCache {
  FileMessageCache({Future<Directory> Function()? directoryProvider})
      : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory;

  final Future<Directory> Function() _directoryProvider;

  static const String fileName = 'messages_cache.json';

  Future<File> _file() async {
    final Directory directory = await _directoryProvider();
    return File('${directory.path}${Platform.pathSeparator}$fileName');
  }

  Map<String, List<StoredMessage>> _decodeAll(Object? raw) {
    if (raw is! Map) return <String, List<StoredMessage>>{};
    final Map<String, List<StoredMessage>> out = <String, List<StoredMessage>>{};
    raw.forEach((Object? key, Object? value) {
      if (value is! List) return;
      out[key.toString()] = value
          .whereType<Map<Object?, Object?>>()
          .map((Object? e) => StoredMessage.fromJson(
              Map<String, Object?>.from(e as Map<Object?, Object?>)))
          .toList();
    });
    return out;
  }

  Future<Map<String, List<StoredMessage>>> _readAll() async {
    try {
      final File file = await _file();
      if (!await file.exists()) return <String, List<StoredMessage>>{};
      return _decodeAll(jsonDecode(await file.readAsString()));
    } catch (_) {
      return <String, List<StoredMessage>>{};
    }
  }

  Future<void> _writeAll(Map<String, List<StoredMessage>> all) async {
    try {
      final File file = await _file();
      await file.parent.create(recursive: true);
      final Map<String, Object?> encoded = <String, Object?>{
        for (final MapEntry<String, List<StoredMessage>> e in all.entries)
          e.key: <Object?>[for (final StoredMessage m in e.value) m.toJson()],
      };
      await file.writeAsString(jsonEncode(encoded), flush: true);
    } catch (_) {
      // 落盘尽力而为；失败不影响当前会话渲染。
    }
  }

  @override
  Future<StoredMessage> upsert(StoredMessage message) async {
    final Map<String, List<StoredMessage>> all = await _readAll();
    final List<StoredMessage> channel =
        all.putIfAbsent(message.channelId, () => <StoredMessage>[]);
    channel.removeWhere((StoredMessage m) => m.msgId == message.msgId);
    channel.add(message);
    channel.sort((StoredMessage a, StoredMessage b) => a.createdAt - b.createdAt);
    while (channel.length > messageCacheLimit) {
      channel.removeAt(0);
    }
    all[message.channelId] = channel;
    await _writeAll(all);
    return message;
  }

  @override
  Future<List<StoredMessage>> list(String channelId) async {
    final Map<String, List<StoredMessage>> all = await _readAll();
    return all[channelId] ?? const <StoredMessage>[];
  }

  @override
  Future<int> count(String channelId) async =>
      (await list(channelId)).length;

  @override
  Future<void> clear(String channelId) async {
    final Map<String, List<StoredMessage>> all = await _readAll();
    all.remove(channelId);
    await _writeAll(all);
  }
}

/// 与 `AppConfig.messageCacheLimitPerChannel` 对齐（每频道 200 条 LRU）。
const int messageCacheLimit = AppConfig.messageCacheLimitPerChannel;
