import 'dart:io';

/// Returns the Qwen3-TTS QNN model for [soc] in [directory].
String resolveQwen3QnnPackage(String directory, String soc) {
  final package =
      '$directory${Platform.pathSeparator}qwen3_tts_0.6B_${soc}_int16.qnn';
  if (!File(package).existsSync()) {
    throw StateError('Missing QNN model: $package');
  }
  return package;
}
