import 'dart:typed_data';

import '../buffers.dart';

// ignore: camel_case_types
abstract class Murmur3_32 {
  static int digest(
    Uint8List key,
    int seed, {
    int? offset,
    int? len,
  }) {
    offset = offset ?? 0;
    len = len ?? (key.length - offset);

    final int n = offset + (len & ~3);

    int hash = seed;
    int i = offset;
    for (; i < n; i += 4) {
      final int chunk = Buffers.getUInt32(key, i);
      hash ^= _scramble32(chunk);
      hash = _rotl32(hash, 13);
      hash = (_imul32(hash, 5) + 0xe6546b64) & 0xffffffff;
    }

    switch (len & 3) {
      case 3:
        hash ^= _scramble32(Buffers.getUInt24(key, i));
        break;
      case 2:
        hash ^= _scramble32(Buffers.getUInt16(key, i));
        break;
      case 1:
        hash ^= _scramble32(Buffers.getUInt8(key, i));
        break;
      case 0:
      default:
        break;
    }

    hash ^= len;
    hash = _fmix32(hash);
    return hash;
  }

  static int _fmix32(int h) {
    h ^= h >>> 16;
    h = _imul32(h, 0x85ebca6b);
    h ^= h >>> 13;
    h = _imul32(h, 0xc2b2ae35);
    h ^= h >>> 16;

    return h;
  }

  // Exact 32-bit multiply (JS Math.imul) on every platform. Compiled to JS an
  // int is a double, so a * b loses its low bits once the product passes
  // 2^53; there each partial product stays below 2^48. Native ints are 64-bit
  // and wrap, which keeps the low 32 bits exact.
  static int _imul32(int a, int b) {
    if (!_isJs) {
      return (a * b) & 0xffffffff;
    }
    final int aLo = a & 0xffff;
    final int aHi = (a >>> 16) & 0xffff;
    return (aLo * b + (((aHi * b) & 0xffff) << 16)) & 0xffffffff;
  }

  // True when compiled to JavaScript, where int and double are one type.
  static const bool _isJs = identical(0, 0.0);

  static int _rotl32(int n, int d) {
    n &= 0xffffffff;
    return ((n << d) | (n >>> (32 - d))) & 0xffffffff;
  }

  static int _scramble32(int block) {
    return _imul32(_rotl32(_imul32(block, 0xcc9e2d51), 15), 0x1b873593);
  }
}
