import 'package:flutter/material.dart';

import 'package:ailia/ailia_license.dart';

import 'utils/download_model.dart';
import 'text_to_speech.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  String _statusText = '';
  final _textToSpeech = TextToSpeech();
  final bool _userDictionary = true;
  bool _isRunning = false;

  // モデル、言語、バックエンド、量子化、ストリーミングを個別に選ぶ。既定は日本語のGPT-SoVITS V2Pro。
  VoiceModel _model = VoiceModel.gptSoVITSV2Pro;
  VoiceLanguage _language = VoiceLanguage.ja;
  VoiceBackend _backend = VoiceBackend.onnx;
  VoiceQuantization _quantization = VoiceQuantization.none;
  bool _streaming = false;

  static const Map<VoiceModel, String> _modelNames = {
    VoiceModel.tacotron2: "Tacotron2",
    VoiceModel.gptSoVITS: "GPT-SoVITS V1",
    VoiceModel.gptSoVITSV2: "GPT-SoVITS V2",
    VoiceModel.gptSoVITSV3: "GPT-SoVITS V3",
    VoiceModel.gptSoVITSV2Pro: "GPT-SoVITS V2Pro",
    VoiceModel.distillSmall: "V2 Pro Distill Small",
    VoiceModel.distillBase: "V2 Pro Distill Base",
    VoiceModel.distillTiny: "V2 Pro Distill Tiny",
    VoiceModel.qwen3TTS: "Qwen3-TTS",
  };

  static const Map<VoiceLanguage, String> _languageNames = {
    VoiceLanguage.ja: "Japanese",
    VoiceLanguage.en: "English",
    VoiceLanguage.zh: "Chinese",
  };

  static const Map<VoiceBackend, String> _backendNames = {
    VoiceBackend.onnx: "ONNX",
    VoiceBackend.coreml: "Core ML",
  };

  static const Map<VoiceQuantization, String> _quantizationNames = {
    VoiceQuantization.none: "NONE",
    VoiceQuantization.int8: "INT8",
  };

  static const Map<bool, String> _streamingNames = {
    false: "Streaming Off",
    true: "Streaming On",
  };

  // モデルが対応していない言語、バックエンド、ストリーミングは選べないようにする
  void _selectModel(VoiceModel model) {
    _model = model;
    final List<VoiceLanguage> languages = TextToSpeech.supportedLanguages(model);
    if (!languages.contains(_language)) {
      _language = languages.first;
    }
    if (!TextToSpeech.supportsCoreML(model)) {
      _backend = VoiceBackend.onnx;
    }
    _selectBackend(_backend);
    if (!TextToSpeech.supportsStreaming(model)) {
      _streaming = false;
    }
  }

  void _selectBackend(VoiceBackend backend) {
    _backend = backend;
    if (!TextToSpeech.supportsQuantization(_model, backend)) {
      _quantization = VoiceQuantization.none;
    }
  }

  VoiceSelection get _selection =>
      VoiceSelection(_model, _language, backend: _backend, quantization: _quantization, streaming: _streaming);

  void _onRun() async {
    if (_isRunning) return;
    final VoiceSelection selection = _selection;
    setState(() {
      _isRunning = true;
      _statusText = 'Model Downloading...';
    });

    try {
      await AiliaLicense.checkAndDownloadLicense();

      await _textToSpeech.downloadModels(selection, userDictionary: _userDictionary);

      setState(() {
        // Core MLは初回にOSがモデルをこの端末向けにコンパイルするため、モデルを開くのに1分程度かかる
        _statusText = selection.backend == VoiceBackend.coreml
            ? 'Opening the Core ML models (the first time takes about a minute to compile)...'
            : 'Running inference...';
      });
      // モデルを開いている間は画面が更新されないので、先にメッセージを表示させる
      await Future<void>.delayed(const Duration(milliseconds: 100));

      String outputPath = await getModelPath("temp.wav");
      String result = await _textToSpeech.run(selection, outputPath, userDictionary: _userDictionary);

      setState(() {
        _statusText = result.isEmpty ? "finish" : "finish\n$result";
        _isRunning = false;
      });
    } catch (e) {
      setState(() {
        _statusText = "Error: $e";
        _isRunning = false;
      });
    }
  }

  // 選択肢のドロップダウン。enabledがfalseの場合は選択できない。
  Widget _dropdown<T>(String label, T value, Map<T, String> names, Iterable<T> items,
      bool enabled, void Function(T value) onSelected) {
    return Row(
      children: [
        SizedBox(width: 116, child: Text(label, style: const TextStyle(fontSize: 16))),
        Expanded(
          child: DropdownButton<T>(
            value: value,
            isExpanded: true,
            onChanged: (_isRunning || !enabled) ? null : (T? selected) {
              if (selected != null) {
                setState(() {
                  onSelected(selected);
                });
              }
            },
            items: items.map((T item) {
              return DropdownMenuItem<T>(
                value: item,
                child: Text(names[item]!),
              );
            }).toList(),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final List<VoiceLanguage> languages = TextToSpeech.supportedLanguages(_model);
    final bool coreML = TextToSpeech.supportsCoreML(_model);
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(
          title: const Text('ailia Voice Sample'),
        ),
        body: SingleChildScrollView(
          padding: const EdgeInsets.all(16.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _dropdown<VoiceModel>('Model:', _model, _modelNames, VoiceModel.values,
                  true, _selectModel),
              _dropdown<VoiceLanguage>('Language:', _language, _languageNames, languages,
                  languages.length > 1, (VoiceLanguage language) => _language = language),
              _dropdown<VoiceBackend>('Backend:', _backend, _backendNames,
                  coreML ? VoiceBackend.values : [VoiceBackend.onnx],
                  coreML, _selectBackend),
              _dropdown<VoiceQuantization>('Quantization:', _quantization, _quantizationNames,
                  VoiceQuantization.values, TextToSpeech.supportsQuantization(_model, _backend),
                  (value) => _quantization = value),
              _dropdown<bool>('Streaming:', _streaming, _streamingNames, const [false, true],
                  TextToSpeech.supportsStreaming(_model), (bool streaming) => _streaming = streaming),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: _isRunning ? null : _onRun,
                child: const Text('Run'),
              ),
              const SizedBox(height: 16),
              Text(_statusText, style: const TextStyle(fontSize: 14)),
            ],
          ),
        ),
      ),
    );
  }
}
