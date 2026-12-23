import '../clock.dart';

class FixedClock extends Clock {
  int _mills;

  FixedClock(this._mills);

  @override
  int millis() {
    return _mills;
  }
}
