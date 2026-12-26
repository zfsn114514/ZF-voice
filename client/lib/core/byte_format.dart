/// 传输量展示：字节数、速率与剩余时间的统一格式化。
library;

const List<String> _units = <String>['B', 'KB', 'MB', 'GB', 'TB'];

/// 人类可读的字节数，例如 `1.2 MB`；负数按 0 处理。
String formatBytes(int bytes, {int decimals = 1}) {
  if (bytes <= 0) {
    return '0 B';
  }
  double value = bytes.toDouble();
  int unit = 0;
  while (value >= 1024 && unit < _units.length - 1) {
    value /= 1024;
    unit++;
  }
  if (unit == 0) {
    return '$bytes B';
  }
  return '${value.toStringAsFixed(decimals)} ${_units[unit]}';
}

/// 传输速率，例如 `1.2 MB/s`。
String formatRate(double bytesPerSecond) {
  if (bytesPerSecond <= 0) {
    return '0 B/s';
  }
  return '${formatBytes(bytesPerSecond.round())}/s';
}

/// 剩余时间：不足 1 秒显示“即将完成”，超过 1 小时按小时+分钟。
String formatEta(Duration eta) {
  final int seconds = eta.inSeconds;
  if (seconds <= 1) {
    return '即将完成';
  }
  if (seconds < 60) {
    return '剩余 $seconds 秒';
  }
  if (seconds < 3600) {
    return '剩余 ${eta.inMinutes} 分 ${seconds % 60} 秒';
  }
  return '剩余 ${eta.inHours} 小时 ${eta.inMinutes % 60} 分';
}