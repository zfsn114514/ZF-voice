/// 契约 JSON 解析辅助：严格校验必填字段与类型，忽略未知字段（前向兼容）。
library;

import 'package:zfvoice_client/core/errors.dart';
import 'package:zfvoice_client/features/control_plane/contract.dart';

typedef JsonMap = Map<String, Object?>;

/// 响应/输入格式不符合冻结契约时抛出的本地脱敏错误。
class ContractFormatException extends AppError {
  const ContractFormatException(String message)
      : super(code: ContractErrorCodes.invalidResponse, message: message);
}

JsonMap expectJsonMap(Object? value, String path) {
  if (value is Map) {
    final JsonMap result = <String, Object?>{};
    for (final MapEntry<Object?, Object?> entry in value.entries) {
      if (entry.key is! String) {
        throw ContractFormatException('$path 包含非字符串键');
      }
      result[entry.key as String] = entry.value;
    }
    return result;
  }
  throw ContractFormatException('$path 必须是 JSON 对象');
}

List<Object?> expectJsonList(Object? value, String path) {
  if (value is List) {
    return List<Object?>.from(value);
  }
  throw ContractFormatException('$path 必须是 JSON 数组');
}

JsonMap _fieldMap(JsonMap json, String key, String path) {
  if (!json.containsKey(key)) {
    throw ContractFormatException('$path.$key 缺失');
  }
  return expectJsonMap(json[key], '$path.$key');
}

String readRequiredString(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value is String) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是字符串');
}

String readRequiredUuid(JsonMap json, String key, {String path = 'value'}) {
  final String value = readRequiredString(json, key, path: path);
  if (!isUuidV7(value)) {
    throw ContractFormatException('$path.$key 不是 UUIDv7');
  }
  return value;
}

String? readNullableUuid(JsonMap json, String key, {String path = 'value'}) {
  final String? value = readNullableString(json, key, path: path);
  if (value == null) {
    return null;
  }
  if (!isUuidV7(value)) {
    throw ContractFormatException('$path.$key 不是 UUIDv7');
  }
  return value;
}

List<String> readRequiredUuidList(JsonMap json, String key, {String path = 'value'}) {
  final List<String> values = readRequiredStringList(json, key, path: path);
  for (int i = 0; i < values.length; i += 1) {
    if (!isUuidV7(values[i])) {
      throw ContractFormatException('$path.$key[$i] 不是 UUIDv7');
    }
  }
  return values;
}

String readOptionalString(
  JsonMap json,
  String key, {
  String path = 'value',
  String? fallback,
}) {
  final Object? value = json[key];
  if (value == null) {
    return fallback ?? '';
  }
  if (value is String) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是字符串');
}

String? readNullableString(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value == null) {
    return null;
  }
  if (value is String) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是字符串或 null');
}

int readRequiredInt(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value is int) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是整数');
}

int? readNullableInt(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value == null) {
    return null;
  }
  if (value is int) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是整数或 null');
}

int readOptionalInt(JsonMap json, String key, {String path = 'value', int fallback = 0}) {
  return readNullableInt(json, key, path: path) ?? fallback;
}

bool readRequiredBool(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value is bool) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是布尔值');
}

bool? readNullableBool(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value == null) {
    return null;
  }
  if (value is bool) {
    return value;
  }
  throw ContractFormatException('$path.$key 必须是布尔值或 null');
}

DateTime readRequiredDateTime(JsonMap json, String key, {String path = 'value'}) {
  final String raw = readRequiredString(json, key, path: path);
  final DateTime? parsed = tryParseRfc3339Utc(raw);
  if (parsed == null) {
    throw ContractFormatException('$path.$key 不是 RFC3339 UTC 时间');
  }
  return parsed;
}

DateTime? readNullableDateTime(JsonMap json, String key, {String path = 'value'}) {
  final String? raw = readNullableString(json, key, path: path);
  if (raw == null) {
    return null;
  }
  final DateTime? parsed = tryParseRfc3339Utc(raw);
  if (parsed == null) {
    throw ContractFormatException('$path.$key 不是 RFC3339 UTC 时间');
  }
  return parsed;
}

List<String> readRequiredStringList(JsonMap json, String key, {String path = 'value'}) {
  final List<Object?> raw = expectJsonList(json[key], '$path.$key');
  final List<String> result = <String>[];
  for (int i = 0; i < raw.length; i += 1) {
    final Object? item = raw[i];
    if (item is! String) {
      throw ContractFormatException('$path.$key[$i] 必须是字符串');
    }
    result.add(item);
  }
  return result;
}

List<String> readOptionalStringList(
  JsonMap json,
  String key, {
  String path = 'value',
  List<String> fallback = const <String>[],
}) {
  if (json[key] == null) {
    return fallback;
  }
  return readRequiredStringList(json, key, path: path);
}

List<int> readRequiredIntList(JsonMap json, String key, {String path = 'value'}) {
  final List<Object?> raw = expectJsonList(json[key], '$path.$key');
  final List<int> result = <int>[];
  for (int i = 0; i < raw.length; i += 1) {
    final Object? item = raw[i];
    if (item is! int) {
      throw ContractFormatException('$path.$key[$i] 必须是整数');
    }
    result.add(item);
  }
  return result;
}

/// 解析一个必填的子对象（`$ref` 字段）。
JsonMap readRequiredObject(JsonMap json, String key, {String path = 'value'}) {
  return _fieldMap(json, key, path);
}

/// 解析可选的可空子对象；缺失或 null 返回 null。
JsonMap? readNullableObject(JsonMap json, String key, {String path = 'value'}) {
  final Object? value = json[key];
  if (value == null) {
    return null;
  }
  return expectJsonMap(value, '$path.$key');
}

List<JsonMap> readObjectList(
  JsonMap json,
  String key, {
  String path = 'value',
  bool required = true,
}) {
  if (!required && json[key] == null) {
    return <JsonMap>[];
  }
  final List<Object?> raw = expectJsonList(json[key], '$path.$key');
  return <JsonMap>[
    for (int i = 0; i < raw.length; i += 1) expectJsonMap(raw[i], '$path.$key[$i]'),
  ];
}
