# ailia Voice Flutter Package

!! CAUTION !!
“ailia” IS NOT OPEN SOURCE SOFTWARE (OSS).
As long as user complies with the conditions stated in [License Document](https://ailia.ai/license/), user may use the Software for free of charge, but the Software is basically paid software.

## About ailia Voice

ailia AI Voice is a library for speech synthesis using AI. It provides APIs for C, C# for Unity, Python, Flutter and Kotlin (JNI). By using ailia AI Voice, it is possible to easily implement AI-based speech synthesis in applications.

ailia AI Voice can perform speech synthesis offline, only on edge devices, without the need for cloud connectivity. It supports GPT-SoVITS and Qwen3-TTS, enabling speech synthesis in any voice timbre, and Qwen3-TTS can synthesize text that arrives a little at a time, such as LLM output.

## Usage

Use `AiliaVoiceModel` to open a model, set the reference audio and synthesize
speech with `inference`. Call `close` when finished. See the sample in `example/`.

For GPT-SoVITS V2 Pro (including distilled models) and Qwen3-TTS (0.6B and 1.7B)
ONNX models, you can call `setQuantizationMode(AILIA_VOICE_QUANTIZATION_INT8)`
before `openGPTSoVITSV2ProModel` or `openQwen3TTSModel` (1.8.0 or later).
Close the model before changing this setting. Keep the default
`AILIA_VOICE_QUANTIZATION_NONE` for compiled models.

### Qwen3-TTS streaming

Call `streamingStart`, then `streamingPushText` and `streamingCompute` as text
arrives. Call `streamingFlush` once at the end of the text. Continue calling
`streamingCompute` until `more` is false, then call `streamingEnd`.

### Qualcomm QNN and MediaTek Neuron Adapter

On Android, the plugin bundles `libailia_voice_qnn.so` and declares the device's FastRPC
library `libcdsprpc.so` as an optional native library. The declaration is merged into
your app's manifest. Add the QAIRT `libQnnHtp.so`,
`libQnnSystem.so` and the Stub / Skel for the device's Hexagon generation to your app's
`jniLibs/arm64-v8a`, and set `android:extractNativeLibs="true"` on `<application>` in your
app's manifest so that the DSP can load the Skel. For supported SoCs, model downloads and
Linux or Windows setup, see `docs/cpp/en/qnn.html` in the SDK package.

On Android, the plugin bundles `libailia_voice_neuron.so` and declares
`libneuronusdk_adapter.8.mtk.so` and `libneuronusdk_adapter.mtk.so` as optional
native libraries. The device supplies the Adapter. For supported SoCs, model downloads
and Linux setup, see `docs/cpp/en/neuron_adapter.html` in the SDK package.

### Opening QNN and Neuron Adapter models

Open the file for the SoC reported by `getModelName()` from your app's local storage.
Pass it as `decoder` for Qwen3-TTS or `decoder1` for GPT-SoVITS V2 Pro, and `null` for the
other decoder arguments. The encoder uses ONNX.

```dart
final soc = AiliaVoiceModel.getModelName(); // e.g. "sm7635" or "mt6991"
final ext = soc.startsWith('mt') ? 'neuron' : 'qnn';
voice.openQwen3TTSModel('$dir/qwen3_tts_encoder_0.6B.onnx', null, null, null,
    null, null, '$dir/qwen3_tts_0.6B_${soc}_int16.$ext', '$dir/vocab.json',
    '$dir/merges.txt', envId);
```

For low-memory QNN operation, call `voice.setQNNGraphSwitching(true)` before opening the model.

### Core ML

On macOS 15+ and iOS 18+, Qwen3-TTS can run on the Neural Engine with Core ML models. See
`docs/cpp/en/coreml.html` in the SDK package.

## API specification

https://github.com/ailia-ai/ailia-sdk

The SDK release includes the Flutter API reference in `docs/flutter/en/index.html`.
