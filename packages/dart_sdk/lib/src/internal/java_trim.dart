// Java's String.trim(): strips leading and trailing characters up to U+0020
// and nothing else. Dart's trim() strips Unicode whitespace instead (U+00A0,
// U+0085 and U+2000-U+200A among others) and keeps the other control
// characters below U+0020, so what the Collector and the Java SDK compare
// after trim() is trimmed with this.
String javaTrim(final String value) {
  int start = 0;
  int end = value.length;
  while (start < end && value.codeUnitAt(start) <= 0x20) {
    ++start;
  }
  while (end > start && value.codeUnitAt(end - 1) <= 0x20) {
    --end;
  }
  return start == 0 && end == value.length
      ? value
      : value.substring(start, end);
}
