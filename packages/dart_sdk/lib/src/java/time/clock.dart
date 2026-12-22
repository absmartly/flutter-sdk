import 'internal/fixed_clock.dart';
import 'internal/system_clock_utc.dart';

abstract class Clock {
  int millis();

  static Clock fixed(int millis) {
    return FixedClock(millis);
  }

  static Clock systemUTC() {
    if (_utc != null) {
      return _utc!;
    }

    return _utc = SystemClockUTC();
  }

  static SystemClockUTC? _utc;
}
