import 'dart:math';

/// A [Random] whose [nextDouble] always returns [value], to make jittered
/// delays exact in tests.
class FixedRandom implements Random {
  const FixedRandom(this.value);

  final double value;

  @override
  double nextDouble() => value;

  @override
  bool nextBool() => value >= 0.5;

  @override
  int nextInt(int max) => (value * max).floor();
}
