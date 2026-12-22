import 'dart:typed_data';
import 'buffers.dart';
import 'hashing/murmur3_32.dart';

class VariantAssigner {
  static double _normalizer = 1.0 / 0xffffffff;
  static final Uint8List _threadBuffer =
      Uint8List.fromList(List.generate(12, (index) => 0));

  VariantAssigner(Uint8List unitHash) {
    _unitHash = Murmur3_32.digest(unitHash, 0);
  }

  late int _unitHash;

  int assign(List<double> split, int seedHi, int seedLo) {
    final double prob = _probability(seedHi, seedLo);
    return chooseVariant(split, prob);
  }

  static int chooseVariant(List<double> split, double prob) {
    double cumSum = 0.0;
    for (int i = 0; i < split.length; ++i) {
      cumSum += split[i];
      if (prob < cumSum) {
        return i;
      }
    }

    return split.length - 1;
  }

  double _probability(int seedHi, int seedLo) {
    final Uint8List buffer = _threadBuffer; //.get();

    Buffers.putUInt32(buffer, 0, seedLo);
    Buffers.putUInt32(buffer, 4, seedHi);
    Buffers.putUInt32(buffer, 8, _unitHash);

    final int hash = Murmur3_32.digest(buffer, 0);
    return (hash & 0xffffffff) * _normalizer;
  }
}
