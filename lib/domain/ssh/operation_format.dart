String formatBinaryBytes(num value) {
  const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
  var amount = value.toDouble();
  var index = 0;
  while (amount >= 1024 && index < units.length - 1) {
    amount /= 1024;
    index++;
  }
  return '${amount.toStringAsFixed(index == 0 ? 0 : 1)} ${units[index]}';
}

String processDisplayName(String name) {
  final slash = name.lastIndexOf('/');
  return slash < 0 || slash == name.length - 1
      ? name
      : name.substring(slash + 1);
}
