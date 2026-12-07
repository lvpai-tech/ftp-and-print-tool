/// 北京时间的年月日时分秒，供界面展示和日历计算使用。
/// 返回值借用 UTC 的日历字段，不能作为原始时间点传输或存储。
DateTime shanghaiWallClock(DateTime instant) =>
    instant.toUtc().add(const Duration(hours: 8));

/// 读取接口返回的无偏移拍摄时间，避免系统时区改变相机钟点。
DateTime? parseCameraWallClock(Object? value) =>
    value is String ? DateTime.tryParse('${value}Z') : null;

/// 把操作员选中的墙钟时间写成查询用的上海时间。
///
/// 使用年月日时分秒的数字本身，并固定标注 `+08:00`。
/// 不经过本机时区换算，避免工作台系统时区不是上海时把 9:30 送成别的钟点。
String shanghaiDateTime(DateTime wall) =>
    '${formatWallClock(wall).replaceFirst(' ', 'T')}+08:00';

/// 按字段展示墙钟时间。真实时间点先经 [shanghaiWallClock] 换算。
String formatWallClock(DateTime wall) {
  String two(int value) => value.toString().padLeft(2, '0');
  final year = wall.year.toString().padLeft(4, '0');
  return '$year-${two(wall.month)}-${two(wall.day)} '
      '${two(wall.hour)}:${two(wall.minute)}:${two(wall.second)}';
}
