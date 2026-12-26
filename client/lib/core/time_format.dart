/// 界面时间展示：统一按本地时区格式化，避免各页面各写一套补零逻辑。
library;

String _two(int value) => value.toString().padLeft(2, '0');

/// 时钟时间 `HH:mm`，用于聊天等短时间戳。
String formatClock(DateTime time) {
  final DateTime local = time.toLocal();
  return '${_two(local.hour)}:${_two(local.minute)}';
}

/// 完整本地时间 `yyyy-MM-dd HH:mm`，用于详情与诊断信息。
String formatDateTime(DateTime time) {
  final DateTime local = time.toLocal();
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${formatClock(local)}';
}

/// 相对时间：一小时内显示“x 分钟前”，当天显示时钟，更早显示日期。
String formatRelative(DateTime time, {DateTime? now}) {
  final DateTime local = time.toLocal();
  final DateTime reference = (now ?? DateTime.now()).toLocal();
  final Duration diff = reference.difference(local);
  if (diff.isNegative || diff.inMinutes < 1) {
    return '刚刚';
  }
  if (diff.inMinutes < 60) {
    return '${diff.inMinutes} 分钟前';
  }
  final bool sameDay = local.year == reference.year &&
      local.month == reference.month &&
      local.day == reference.day;
  if (sameDay) {
    return formatClock(local);
  }
  return '${local.year}-${_two(local.month)}-${_two(local.day)} '
      '${formatClock(local)}';
}