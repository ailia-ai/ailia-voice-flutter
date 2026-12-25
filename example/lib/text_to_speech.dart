import 'package:ailia_voice/ailia_voice.dart' as ailia_voice_dart;
import 'package:ailia_voice/ailia_voice_model.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:wav/wav.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';

import 'utils/download_model.dart';

// PCM(複数チャンネルの場合はインターリーブ)をWAVファイルに書き込む
Future<void> writeWav(AiliaVoiceResult audio, String outputPath) async {
  final int nChannels = audio.nChannels < 1 ? 1 : audio.nChannels;
  final int samples = audio.pcm.length ~/ nChannels;
  List<Float64List> channels = List<Float64List>.generate(nChannels, (int c) {
    Float64List channel = Float64List(samples);
    for (int i = 0; i < samples; i++) {
      channel[i] = audio.pcm[i * nChannels + c];
    }
    return channel;
  });

  Wav wav = Wav(channels, audio.sampleRate, WavFormat.pcm16bit);

  await wav.writeFile(outputPath);
}

class Speaker {
  void play(AiliaVoiceResult audio, String outputPath) async {
    await writeWav(audio, outputPath);

    final player = AudioPlayer();
    await player.play(DeviceFileSource(outputPath));
  }
}

// ストリーミングで生成された音声を順に再生する
//
// audioplayersはファイルを再生するため、再生中に届いた音声をまとめて次のWAVファイルに書き、
// 前の再生が終わったらすぐに再生する。
class StreamingSpeaker {
  final AudioPlayer _player = AudioPlayer();
  final String _outputPrefix;
  final List<double> _pending = List<double>.empty(growable: true);
  final Completer<void> _done = Completer<void>();
  late final StreamSubscription<void> _subscription;
  int _sampleRate = 0;
  int _nChannels = 1;
  int _fileIndex = 0;
  String? _playingPath;
  bool _finishing = false;

  StreamingSpeaker(this._outputPrefix) {
    _subscription = _player.onPlayerComplete.listen((_) => _onComplete());
  }

  // 生成された音声を追加する。再生中でなければすぐに再生する。
  void add(AiliaVoiceResult audio) {
    if (audio.pcm.isEmpty) {
      return;
    }
    _sampleRate = audio.sampleRate;
    _nChannels = audio.nChannels;
    _pending.addAll(audio.pcm);
    _playNext();
  }

  // 追加した音声をすべて再生し終えるまで待つ
  Future<void> finish() async {
    _finishing = true;
    _playNext();
    await _done.future;
    await _subscription.cancel();
    await _player.dispose();
  }

  void _onComplete() {
    final String? path = _playingPath;
    _playingPath = null;
    if (path != null) {
      File(path).delete().ignore();
    }
    _playNext();
  }

  void _playNext() {
    if (_playingPath != null) {
      return;
    }
    if (_pending.isEmpty) {
      if (_finishing && !_done.isCompleted) {
        _done.complete();
      }
      return;
    }
    final AiliaVoiceResult audio = AiliaVoiceResult(
        sampleRate: _sampleRate,
        nChannels: _nChannels,
        pcm: List<double>.from(_pending));
    _pending.clear();
    final String path = "${_outputPrefix}_stream_${_fileIndex++}.wav";
    _playingPath = path;
    _play(audio, path);
  }

  Future<void> _play(AiliaVoiceResult audio, String path) async {
    try {
      await writeWav(audio, path);
      await _player.play(DeviceFileSource(path));
    } catch (e) {
      debugPrint("Failed to play $path : $e");
      _onComplete();
    }
  }
}

// ストリーミングで追加するテキストの差分
class StreamingDelta {
  final String text;

  // この差分で文章が終わるかどうか
  final bool endsSentence;

  const StreamingDelta(this.text, this.endsSentence);
}

// モデル、言語、バックエンド、ストリーミングを個別に選ぶ
enum VoiceModel {
  tacotron2, gptSoVITS, gptSoVITSV2, gptSoVITSV3, gptSoVITSV2Pro,
  distillSmall('small'), distillBase('base'), distillTiny('tiny'), qwen3TTS;

  const VoiceModel([this.distillSize]);
  final String? distillSize;
}

// 名前はQwen3-TTSのailiaVoiceSetLanguageに渡す言語コード
enum VoiceLanguage { ja, en, zh }

// Core MLはQwen3-TTSのみ（macOS 15以降/iOS 18以降）
enum VoiceBackend { onnx, coreml }

enum VoiceQuantization { none, int8 }

class VoiceSelection {
  final VoiceModel model;
  final VoiceLanguage language;
  final VoiceBackend backend;
  final VoiceQuantization quantization;

  // LLMの出力のように少しずつ届くテキストを、届いた分から音声にする（Qwen3-TTSのみ）
  final bool streaming;

  const VoiceSelection(this.model, this.language,
      {this.backend = VoiceBackend.onnx, this.quantization = VoiceQuantization.none, this.streaming = false});
}

class TextToSpeech {
  final _speaker = Speaker();
  final _ailiaVoiceModel = AiliaVoiceModel();

  // リファレンス音声の読み上げ内容。Qwen3-TTSはG2Pを通さずそのまま与える。
  static const String _referenceText = "水をマレーシアから買わなくてはならない。";

  // ストリーミングでLLMの出力を模擬して一度に追加する文字数
  static const int streamingCharsPerDelta = 2;

  // Qwen3-TTSのCore MLモデル (.mlmodelc)。zipで配布されているので展開して使う。Talkerは_0と_1に分かれている。
  static const List<String> coreMLModels = [
    "qwen3_tts_prompt_0.6B",
    "qwen3_tts_codec_embedding_0.6B",
    "qwen3_tts_talker_0.6B_0",
    "qwen3_tts_talker_0.6B_1",
    "qwen3_tts_code_predictor_0.6B",
    "qwen3_tts_decoder_window_0.6B",
  ];

  // モデルが対応している言語。Tacotron2は英語のみ。
  static List<VoiceLanguage> supportedLanguages(VoiceModel model) {
    if (model.distillSize != null) return [VoiceLanguage.ja];
    return model == VoiceModel.tacotron2 ? [VoiceLanguage.en] : VoiceLanguage.values;
  }

  // Core MLはQwen3-TTSのみ。.mlmodelcを指定するとmacOS 15以降/iOS 18以降でCore MLを使う。
  // それより前のOSではailia Voiceが.mlmodelcを開けないので、選べないようにしてONNXを使う
  // (大きなCore MLのモデルをダウンロードしてから失敗しないように)。
  static bool supportsCoreML(VoiceModel model) {
    if (model != VoiceModel.qwen3TTS) {
      return false;
    }
    if (Platform.isMacOS) {
      return _osMajorVersion() >= 15;
    }
    if (Platform.isIOS) {
      return _osMajorVersion() >= 18;
    }
    return false;
  }

  // OSのメジャーバージョン。Platform.operatingSystemVersionはmacOSとiOSで"Version 15.1 (Build 24B83)"の形。
  // 読み取れない場合は0を返し、Core MLは選べなくなる。
  static int _osMajorVersion() {
    final RegExpMatch? match = RegExp(r'(\d+)\.\d+').firstMatch(Platform.operatingSystemVersion);
    return match == null ? 0 : int.parse(match.group(1)!);
  }

  static bool supportsQuantization(VoiceModel model, VoiceBackend backend) {
    return backend == VoiceBackend.onnx &&
        (model == VoiceModel.gptSoVITSV2Pro || model.distillSize != null || model == VoiceModel.qwen3TTS);
  }

  // ストリーミング入力はQwen3-TTSのみ
  static bool supportsStreaming(VoiceModel model) {
    return model == VoiceModel.qwen3TTS;
  }

  bool isGPTSoVITS(VoiceSelection s) {
    return s.model != VoiceModel.tacotron2 && !isQwen3TTS(s);
  }

  bool isQwen3TTS(VoiceSelection s) {
    return s.model == VoiceModel.qwen3TTS;
  }

  bool isQwen3TTSStreaming(VoiceSelection s) {
    return isQwen3TTS(s) && s.streaming;
  }

  bool isCoreML(VoiceSelection s) {
    return isQwen3TTS(s) && s.backend == VoiceBackend.coreml;
  }

  bool isJA(VoiceSelection s) {
    return s.language == VoiceLanguage.ja;
  }

  bool isEN(VoiceSelection s) {
    return s.language == VoiceLanguage.en;
  }

  bool isZH(VoiceSelection s) {
    return s.language == VoiceLanguage.zh;
  }

  bool isV1(VoiceSelection s) {
    return s.model == VoiceModel.gptSoVITS;
  }

  bool isV2(VoiceSelection s) {
    return s.model == VoiceModel.gptSoVITSV2;
  }

  bool isV3(VoiceSelection s) {
    return s.model == VoiceModel.gptSoVITSV3;
  }

  bool isV2Pro(VoiceSelection s) {
    return s.model == VoiceModel.gptSoVITSV2Pro;
  }

  bool needsChineseBert(VoiceSelection s) {
    return isV2(s) || isV3(s) || isV2Pro(s);
  }

  bool needsG2PW(VoiceSelection s) {
    return (isV3(s) || isV2Pro(s)) || (isV2(s) && isZH(s));
  }

  bool needsCN(VoiceSelection s) {
    // G2Pを使うのはGPT-SoVITSのみ。Qwen3-TTSとTacotron2は中国語の辞書を必要としない
    if (!isGPTSoVITS(s)) {
      return false;
    }
    return isZH(s) || isV3(s) || isV2Pro(s);
  }

  // Qwen3-TTSはG2Pの代わりにailiaVoiceSetLanguageで言語を指定する
  String getQwen3Language(VoiceSelection s) {
    return s.language.name;
  }

  // LLMの出力を模擬して、テキストを数文字ずつの差分に分ける。文章の終わりでは区切る。
  static List<StreamingDelta> splitIntoDeltas(String text,
      {int maxChars = streamingCharsPerDelta}) {
    // サロゲートペアを分割しないように、コードポイント単位で扱う
    final List<int> runes = text.runes.toList();
    final List<StreamingDelta> deltas = List<StreamingDelta>.empty(growable: true);
    int start = 0;
    for (int i = 0; i < runes.length; i++) {
      final bool end = isSentenceEnd(runes, i);
      if (end || i + 1 - start >= maxChars || i + 1 == runes.length) {
        deltas.add(StreamingDelta(String.fromCharCodes(runes, start, i + 1), end));
        start = i + 1;
      }
    }
    return deltas;
  }

  static bool isSentenceEnd(List<int> runes, int index) {
    final String c = String.fromCharCode(runes[index]);
    if ("。！？!?\n".contains(c)) {
      return true;
    }
    // 英語のピリオドは後ろが空白か文末の場合のみ(3.5などで区切らない)
    return c == "." &&
        (index + 1 == runes.length ||
            String.fromCharCode(runes[index + 1]).trim().isEmpty);
  }

  // ユーザ辞書はOpenJTalkのG2Pを通すモデルのみ対象になる
  bool usesUserDictionary(VoiceSelection s) {
    return (isGPTSoVITS(s) && isJA(s)) || s.model == VoiceModel.tacotron2;
  }

  String getModelFolder(VoiceSelection s) {
    if (isV1(s)) return "gpt-sovits";
    if (isV2(s)) return "gpt-sovits-v2";
    if (isV3(s)) return "gpt-sovits-v3";
    if (s.model.distillSize != null) return "gpt-sovits-v2-pro-distill";
    if (isV2Pro(s)) return "gpt-sovits-v2-pro";
    if (isQwen3TTS(s)) return "qwen3-tts-streaming";
    return "tacotron2";
  }

  List<String> getModelList(VoiceSelection s) {
    List<String> modelList = List<String>.empty(growable: true);

    // OpenJTalk辞書（全GPT-SoVITS + Tacotron2）
    if (isGPTSoVITS(s) || s.model == VoiceModel.tacotron2){
      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/char.bin");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/COPYING");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/left-id.def");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/matrix.bin");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/pos-id.def");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/rewrite.def");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/right-id.def");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/sys.dic");

      modelList.add("open_jtalk");
      modelList.add("open_jtalk_dic_utf_8-1.11/unk.dic");
    }

    // 蒸留モデルは日本語のみ
    if (isGPTSoVITS(s) && s.model.distillSize == null){
      modelList.add("g2p_en");
      modelList.add("averaged_perceptron_tagger_classes.txt");

      modelList.add("g2p_en");
      modelList.add("averaged_perceptron_tagger_tagdict.txt");

      modelList.add("g2p_en");
      modelList.add("averaged_perceptron_tagger_weights.txt");

      modelList.add("g2p_en");
      modelList.add("cmudict");

      modelList.add("g2p_en");
      modelList.add("g2p_decoder.onnx");

      modelList.add("g2p_en");
      modelList.add("g2p_encoder.onnx");

      modelList.add("g2p_en");
      modelList.add("homographs.en");
    }

    // G2P中国語辞書（ZH、またはV3/V2Proは常に必要）
    if (needsCN(s)){
      modelList.add("g2p_cn");
      modelList.add("pinyin.txt");

      modelList.add("g2p_cn");
      modelList.add("opencpop-strict.txt");

      modelList.add("g2p_cn");
      modelList.add("jieba.dict.utf8");

      modelList.add("g2p_cn");
      modelList.add("hmm_model.utf8");

      modelList.add("g2p_cn");
      modelList.add("user.dict.utf8");

      modelList.add("g2p_cn");
      modelList.add("idf.utf8");

      modelList.add("g2p_cn");
      modelList.add("stop_words.utf8");
    }

    // G2PW辞書（V3/V2Proは常に、V2はZHのみ）
    if (needsG2PW(s)){
      modelList.add("g2pw/1.1");
      modelList.add("g2pW.onnx");

      modelList.add("g2pw/1.1");
      modelList.add("POLYPHONIC_CHARS.txt");

      modelList.add("g2pw/1.1");
      modelList.add("bopomofo_to_pinyin_wo_tune_dict.json");
    }

    // Tacotron2モデル
    if (s.model == VoiceModel.tacotron2) {
      modelList.add("tacotron2");
      modelList.add("encoder.onnx");

      modelList.add("tacotron2");
      modelList.add("decoder_iter.onnx");

      modelList.add("tacotron2");
      modelList.add("postnet.onnx");

      modelList.add("tacotron2");
      modelList.add("waveglow.onnx");
    }

    // GPT-SoVITS V1モデル
    if (isV1(s)) {
      String folder = getModelFolder(s);
      modelList.add(folder);
      modelList.add("t2s_encoder.onnx");

      modelList.add(folder);
      modelList.add("t2s_fsdec.onnx");

      modelList.add(folder);
      modelList.add("t2s_sdec.opt3.onnx");

      modelList.add(folder);
      modelList.add("vits.onnx");

      modelList.add(folder);
      modelList.add("cnhubert.onnx");
    }

    // GPT-SoVITS V2モデル
    if (isV2(s)) {
      String folder = getModelFolder(s);
      modelList.add(folder);
      modelList.add("t2s_encoder.onnx");

      modelList.add(folder);
      modelList.add("t2s_fsdec.onnx");

      modelList.add(folder);
      modelList.add("t2s_sdec.opt.onnx");

      modelList.add(folder);
      modelList.add("vits.onnx");

      modelList.add(folder);
      modelList.add("cnhubert.onnx");

      modelList.add(folder);
      modelList.add("chinese-roberta.onnx");

      modelList.add(folder);
      modelList.add("vocab.txt");
    }

    // GPT-SoVITS V3モデル
    if (isV3(s)) {
      String folder = getModelFolder(s);
      modelList.add(folder);
      modelList.add("t2s_encoder.onnx");

      modelList.add(folder);
      modelList.add("t2s_fsdec.onnx");

      modelList.add(folder);
      modelList.add("t2s_sdec.opt.onnx");

      modelList.add(folder);
      modelList.add("cnhubert.onnx");

      modelList.add(folder);
      modelList.add("vq_model.onnx");

      modelList.add(folder);
      modelList.add("vq_cfm.onnx");

      modelList.add(folder);
      modelList.add("bigvgan_model.onnx");

      modelList.add(folder);
      modelList.add("chinese-roberta.onnx");

      modelList.add(folder);
      modelList.add("vocab.txt");
    }

    // 蒸留モデルはCNHuBERTとSVを通常版と共有する。
    final size = s.model.distillSize;
    if (isV2Pro(s) || size != null) {
      final folder = getModelFolder(s);
      final suffix = size == null ? '' : '_distill_$size';
      modelList.addAll([
        folder, 't2s_encoder$suffix.onnx',
        folder, 't2s_fsdec$suffix.onnx',
        folder, 't2s_sdec$suffix.opt.onnx',
        'gpt-sovits-v2-pro', 'cnhubert.onnx',
        folder, 'vits$suffix.onnx',
        'gpt-sovits-v2-pro', 'sv.onnx',
      ]);
      if (size == null) {
        modelList.addAll([folder, 'chinese-roberta.onnx', folder, 'vocab.txt']);
      }
    }

    // Qwen3-TTSモデル（encoderのみfp32、BPEの語彙はqwen3-ttsに置かれている）
    // Core MLの場合もencoderはONNXを使う。Core MLのモデルはdownloadModelsでzipを展開する。
    if (isQwen3TTS(s)) {
      String folder = getModelFolder(s);
      modelList.add(folder);
      modelList.add("qwen3_tts_encoder_0.6B.onnx");

      if (!isCoreML(s)) {
        for (String name in [
          "prompt",
          "codec_embedding",
          "code_predictor",
          "decoder_window"
        ]) {
          modelList.add(folder);
          modelList.add("qwen3_tts_${name}_0.6B_fp16.onnx");
        }

        modelList.add(folder);
        modelList.add("qwen3_tts_talker_0.6B_static_fp16.onnx");
      }

      modelList.add("qwen3-tts");
      modelList.add("vocab.json");

      modelList.add("qwen3-tts");
      modelList.add("merges.txt");
    }

    return modelList;
  }

  Future<void> _downloadFile(String url, String filename) async {
    await downloadModel(url, filename);
  }

  // モデルのダウンロード
  Future<void> downloadModels(VoiceSelection s, {bool userDictionary = false}) async {
    List<String> list = getModelList(s);
    if (userDictionary && usesUserDictionary(s)){
      list.add("open_jtalk");
      list.add("userdic.dic");
    }
    for (int i = 0; i < list.length; i += 2) {
      String url = "https://storage.googleapis.com/ailia-models/${list[i]}/${list[i + 1]}";
      await _downloadFile(url, "${list[i]}/${list[i + 1]}");
    }

    // G2PW data files (different URL base)
    if (needsG2PW(s)){
      const String g2pwDataUrl = "https://raw.githubusercontent.com/axinc-ai/ailia-models/master/audio_processing/gpt-sovits-v2/text/g2pw/";
      await _downloadFile("${g2pwDataUrl}polyphonic.rep", "g2pw/1.1/polyphonic.rep");
      await _downloadFile("${g2pwDataUrl}polyphonic-fix.rep", "g2pw/1.1/polyphonic-fix.rep");
    }

    if (isCoreML(s)) {
      await _downloadCoreMLModels(getModelFolder(s));
    }
  }

  // Core MLのモデルをダウンロードして展開する。展開済みのモデルはそのまま使う。
  Future<void> _downloadCoreMLModels(String folder) async {
    for (final String name in coreMLModels) {
      final String modelDir = await getModelPath("$folder/$name.mlmodelc");
      if (Directory(modelDir).existsSync()) {
        continue;
      }
      final String zipName = "$folder/$name.mlmodelc.zip";
      await _downloadFile(
          "https://storage.googleapis.com/ailia-models/qwen3-tts-streaming/coreml/$name.mlmodelc.zip",
          zipName);
      final String zipPath = await getModelPath(zipName);
      // 途中で失敗しても展開途中のモデルが残らないように、一時フォルダに展開してから移動する
      final String tempDir = "$modelDir.tmp";
      try {
        if (Directory(tempDir).existsSync()) {
          await Directory(tempDir).delete(recursive: true);
        }
        // 数百MBあるので、UIを止めないように別のIsolateで展開する
        await Isolate.run(() => extractFileToDisk(zipPath, tempDir));
        await Directory("$tempDir/$name.mlmodelc").rename(modelDir);
      } finally {
        if (Directory(tempDir).existsSync()) {
          await Directory(tempDir).delete(recursive: true);
        }
        // 失敗した場合も削除して、次回はダウンロードし直す
        if (File(zipPath).existsSync()) {
          await File(zipPath).delete();
        }
      }
    }
  }

  // Tacotron2モデルのオープン
  void openTacotron2(
      String encoderFile,
      String decoderFile,
      String postnetFile,
      String waveglowFile,
      String dicFolderOpenJtalk,
      {String? userDictPath}) {
    _ailiaVoiceModel.openModel(
        encoderFile,
        decoderFile,
        postnetFile,
        waveglowFile,
        null,
        ailia_voice_dart.AILIA_VOICE_MODEL_TYPE_TACOTRON2,
        ailia_voice_dart.AILIA_VOICE_CLEANER_TYPE_BASIC,
        ailia_voice_dart.AILIA_ENVIRONMENT_ID_AUTO);
    if (userDictPath != null){
      _ailiaVoiceModel.setUserDictionary(userDictPath, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    }
    _ailiaVoiceModel.openDictionary(dicFolderOpenJtalk, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
  }

  // GPT-SoVITS V1モデルのオープン
  void openGPTSoVITSV1(
      String encoderFile,
      String decoderFile,
      String sdecFile,
      String vitsFile,
      String sslFile,
      String dicFolderOpenJtalk,
      String dicFolderG2PEn,
      {String? dicFolderG2PCn,
      String? userDictPath}) {
    _ailiaVoiceModel.openGPTSoVITSV1Model(
        encoderFile, decoderFile, sdecFile, vitsFile, sslFile,
        ailia_voice_dart.AILIA_ENVIRONMENT_ID_AUTO);
    if (userDictPath != null){
      _ailiaVoiceModel.setUserDictionary(userDictPath, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    }
    _ailiaVoiceModel.openDictionary(dicFolderOpenJtalk, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    _ailiaVoiceModel.openDictionary(dicFolderG2PEn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_EN);
    if (dicFolderG2PCn != null){
      _ailiaVoiceModel.openDictionary(dicFolderG2PCn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_CN);
    }
  }

  // GPT-SoVITS V2モデルのオープン
  void openGPTSoVITSV2(
      String encoderFile,
      String decoderFile,
      String sdecFile,
      String vitsFile,
      String sslFile,
      String chineseBertFile,
      String vocabFile,
      String dicFolderOpenJtalk,
      String dicFolderG2PEn,
      {String? dicFolderG2PCn,
      String? dicFolderG2PW,
      String? userDictPath}) {
    _ailiaVoiceModel.openGPTSoVITSV2Model(
        encoderFile, decoderFile, sdecFile, vitsFile, sslFile,
        chineseBertFile, vocabFile,
        ailia_voice_dart.AILIA_ENVIRONMENT_ID_AUTO);
    if (userDictPath != null){
      _ailiaVoiceModel.setUserDictionary(userDictPath, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    }
    _ailiaVoiceModel.openDictionary(dicFolderOpenJtalk, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    _ailiaVoiceModel.openDictionary(dicFolderG2PEn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_EN);
    if (dicFolderG2PCn != null){
      _ailiaVoiceModel.openDictionary(dicFolderG2PCn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_CN);
    }
    if (dicFolderG2PW != null){
      _ailiaVoiceModel.openDictionary(dicFolderG2PW, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2PW);
    }
  }

  // GPT-SoVITS V3モデルのオープン
  void openGPTSoVITSV3(
      String encoderFile,
      String decoderFile,
      String sdecFile,
      String sslFile,
      String vqFile,
      String cfmFile,
      String bigvganFile,
      String chineseBertFile,
      String vocabFile,
      String dicFolderOpenJtalk,
      String dicFolderG2PEn,
      String dicFolderG2PCn,
      String dicFolderG2PW,
      {String? userDictPath}) {
    _ailiaVoiceModel.openGPTSoVITSV3Model(
        encoderFile, decoderFile, sdecFile, sslFile,
        vqFile, cfmFile, bigvganFile,
        chineseBertFile, vocabFile,
        ailia_voice_dart.AILIA_ENVIRONMENT_ID_AUTO);
    if (userDictPath != null){
      _ailiaVoiceModel.setUserDictionary(userDictPath, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    }
    _ailiaVoiceModel.openDictionary(dicFolderOpenJtalk, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    _ailiaVoiceModel.openDictionary(dicFolderG2PEn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_EN);
    _ailiaVoiceModel.openDictionary(dicFolderG2PCn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_CN);
    _ailiaVoiceModel.openDictionary(dicFolderG2PW, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2PW);
  }

  // GPT-SoVITS V2Proモデルのオープン
  void openGPTSoVITSV2Pro(
      String encoderFile,
      String decoderFile,
      String sdecFile,
      String sslFile,
      String vitsFile,
      String svFile,
      String? chineseBertFile,
      String? vocabFile,
      String dicFolderOpenJtalk,
      String? dicFolderG2PEn,
      String? dicFolderG2PCn,
      String? dicFolderG2PW,
      {String? userDictPath}) {
    _ailiaVoiceModel.openGPTSoVITSV2ProModel(
        encoderFile, decoderFile, sdecFile, sslFile,
        vitsFile, svFile,
        chineseBertFile, vocabFile,
        ailia_voice_dart.AILIA_ENVIRONMENT_ID_AUTO);
    if (userDictPath != null){
      _ailiaVoiceModel.setUserDictionary(userDictPath, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    }
    _ailiaVoiceModel.openDictionary(dicFolderOpenJtalk, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_OPEN_JTALK);
    if (dicFolderG2PEn != null) {
      _ailiaVoiceModel.openDictionary(dicFolderG2PEn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_EN);
    }
    if (dicFolderG2PCn != null) {
      _ailiaVoiceModel.openDictionary(dicFolderG2PCn, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2P_CN);
    }
    if (dicFolderG2PW != null) {
      _ailiaVoiceModel.openDictionary(dicFolderG2PW, ailia_voice_dart.AILIA_VOICE_DICTIONARY_TYPE_G2PW);
    }
  }

  // Qwen3-TTSモデルのオープン
  //
  // G2Pを使わないため辞書は開かず、代わりに言語を指定する。
  // Core MLの場合はTalkerが2つに分かれているため、talker1Fileに後半を指定する（ONNXの場合はnull）。
  void openQwen3TTS(
      String encoderFile,
      String promptFile,
      String codecEmbeddingFile,
      String talkerFile,
      String? talker1File,
      String codePredictorFile,
      String decoderFile,
      String vocabFile,
      String mergesFile,
      String language) {
    _ailiaVoiceModel.openQwen3TTSModel(
        encoderFile, promptFile, codecEmbeddingFile, talkerFile, talker1File,
        codePredictorFile, decoderFile, vocabFile, mergesFile,
        ailia_voice_dart.AILIA_ENVIRONMENT_ID_AUTO);
    _ailiaVoiceModel.setLanguage(language);
  }

  // 推論（モデル共通）
  //
  // ストリーミングの場合は最初の音声までの時間などを返し、それ以外は空文字列を返す。
  Future<String> inference(String targetText, String outputPath, VoiceSelection s,
      {bool playAudio = true}) async {
    // GPT-SoVITSとQwen3-TTSの場合はリファレンス音声を設定
    if (isGPTSoVITS(s) || isQwen3TTS(s)) {
      ByteData data = await rootBundle.load("assets/reference_audio_girl.wav");
      final wav = Wav.read(data.buffer.asUint8List());

      List<double> pcm = List<double>.empty(growable: true);
      for (int i = 0; i < wav.channels[0].length; ++i) {
        for (int j = 0; j < wav.channels.length; ++j) {
          pcm.add(wav.channels[j][i]);
        }
      }

      if (isQwen3TTS(s)) {
        // Qwen3-TTSはG2Pを通さず、読み上げ内容をそのまま与える
        _ailiaVoiceModel.setReference(
            pcm, wav.samplesPerSecond, wav.channels.length, _referenceText);
      } else {
        int g2pType = ailia_voice_dart.AILIA_VOICE_G2P_TYPE_GPT_SOVITS_JA;
        String referenceText = _referenceText;
        if (isEN(s)) {
          g2pType = ailia_voice_dart.AILIA_VOICE_G2P_TYPE_GPT_SOVITS_EN;
          referenceText = "water must be purchased from malaysia.";
        } else if (isZH(s)) {
          g2pType = ailia_voice_dart.AILIA_VOICE_G2P_TYPE_GPT_SOVITS_ZH;
          referenceText = "水必须从马来西亚购买。";
        }

        String referenceFeature = _ailiaVoiceModel.g2p(referenceText, g2pType);
        _ailiaVoiceModel.setReference(
            pcm, wav.samplesPerSecond, wav.channels.length, referenceFeature);
      }
    }

    if (isQwen3TTSStreaming(s)) {
      return streamingInference(targetText, outputPath, playAudio: playAudio);
    }

    // G2P変換と推論。Qwen3-TTSはテキストをそのままBPEに入れる。
    String targetFeature = targetText;
    if (isGPTSoVITS(s)) {
      if (isJA(s)){
        targetFeature = _ailiaVoiceModel.g2p(targetText,
            ailia_voice_dart.AILIA_VOICE_G2P_TYPE_GPT_SOVITS_JA);
      } else if (isEN(s)){
        targetFeature = _ailiaVoiceModel.g2p(targetText,
            ailia_voice_dart.AILIA_VOICE_G2P_TYPE_GPT_SOVITS_EN);
      } else if (isZH(s)){
        targetFeature = _ailiaVoiceModel.g2p(targetText,
            ailia_voice_dart.AILIA_VOICE_G2P_TYPE_GPT_SOVITS_ZH);
      }
    }
    // Qwen3-TTSで文章の終わり(EOS)が出ないまま上限に達した場合は、ライブラリがシードを変えて生成し直す
    // (setMaxRetryCount、既定は3回)。それでもEOSに達しなかった場合はeosNotReachedをtrueにして例外を投げる。
    final audio = _ailiaVoiceModel.inference(targetFeature);
    if (playAudio) {
      _speaker.play(audio, outputPath);
    }
    return "";
  }

  // Flushの後に、文章の終わり(EOS)が出ないまま上限に達した文章があった(ストリーミングでは生成し直さない)。
  // 失敗ではないので音声はそのまま再生し、ストリーミングは次の文章へ続く。
  void warnEosNotReached() {
    if (_ailiaVoiceModel.eosNotReached) {
      debugPrint("A sentence reached the generation limit without EOS; its audio may be garbled");
    }
  }

  // Qwen3-TTSのストリーミング
  //
  // LLMの出力を模擬してテキストを数文字ずつ追加し、生成できた分から順に再生する。
  // streamingPushTextとstreamingFlushは計算をせずにすぐ戻り、streamingComputeが
  // 1回の呼び出しで最大0.64秒分の音声を生成する。モデル、参照音声、言語は設定済みであること。
  Future<String> streamingInference(String targetText, String outputPath,
      {bool playAudio = true}) async {
    final StreamingSpeaker? speaker =
        playAudio ? StreamingSpeaker(outputPath) : null;
    final List<double> pcm = List<double>.empty(growable: true);
    int sampleRate = 0;
    int nChannels = 1;
    int firstAudioTime = -1;
    final Stopwatch stopwatch = Stopwatch()..start();

    void addAudio(AiliaVoiceResult audio) {
      if (audio.pcm.isEmpty) {
        return;
      }
      if (firstAudioTime < 0) {
        firstAudioTime = stopwatch.elapsedMilliseconds;
      }
      sampleRate = audio.sampleRate;
      nChannels = audio.nChannels;
      pcm.addAll(audio.pcm);
      speaker?.add(audio);
    }

    // 生成できる間はstreamingComputeを繰り返し、moreがfalseになったら次のテキストを待つ
    Future<void> computeAvailable() async {
      bool more = true;
      while (more) {
        final AiliaVoiceStreamingResult result =
            _ailiaVoiceModel.streamingCompute();
        warnEosNotReached();
        addAudio(result.audio);
        more = result.more;
        // streamingComputeは計算が終わるまで戻らないので、再生の完了通知などを処理させる
        await Future<void>.delayed(Duration.zero);
      }
    }

    _ailiaVoiceModel.streamingStart();
    try {
      // テキストは句読点を気にせず届いた分から追加し、最後に1回だけFlushする。
      // 長いテキストは、ailia AI Voiceが文の終わりなどで自動的に区切って生成する。
      for (final StreamingDelta delta in splitIntoDeltas(targetText)) {
        // 同じインスタンスのAPIはスレッドセーフではないため、同じスレッドから呼び出す
        _ailiaVoiceModel.streamingPushText(delta.text);
        await computeAvailable();
      }
      _ailiaVoiceModel.streamingFlush(); // テキストの終わり
      await computeAvailable(); // moreがfalseになれば最後まで計算できている
      // ストリーミングを終了し、通常の推論に戻る。streamingEndは計算せずにすぐ戻る
      _ailiaVoiceModel.streamingEnd();
    } catch (e) {
      // 失敗した場合も通常の推論に戻す
      try {
        _ailiaVoiceModel.streamingEnd();
      } catch (_) {}
      await speaker?.finish();
      rethrow;
    }
    final int totalTime = stopwatch.elapsedMilliseconds;

    final AiliaVoiceResult audio = AiliaVoiceResult(
        sampleRate: sampleRate, nChannels: nChannels, pcm: pcm);
    if (pcm.isNotEmpty) {
      await writeWav(audio, outputPath);
    }
    await speaker?.finish();

    final int audioTime =
        sampleRate == 0 ? 0 : 1000 * pcm.length ~/ (nChannels * sampleRate);
    return "First audio : $firstAudioTime ms, Total time : $totalTime ms, Audio time : $audioTime ms";
  }

  // モデルのクローズ
  void close() {
    _ailiaVoiceModel.close();
  }

  // ターゲットテキストの取得
  String getTargetText(VoiceSelection s, {bool userDictionary = false}) {
    // ストリーミングは文章ごとに区切って生成するため、複数の文章を与える
    if (isQwen3TTSStreaming(s)) {
      if (isEN(s)) return "Hello world. It is a nice day today.";
      if (isZH(s)) return "你好世界。今天天气很好。";
      return "こんにちは世界。今日はいい天気ですね。";
    }
    if (isJA(s)){
      return userDictionary && usesUserDictionary(s)
          ? "超電磁砲"
          : "こんにちは世界。";
    } else if (isZH(s)){
      return "你好世界。";
    }
    return "Hello world.";
  }

  // モデルパスの準備と推論を一括で実行
  //
  // ストリーミングの場合は最初の音声までの時間などを返し、それ以外は空文字列を返す。
  Future<String> run(VoiceSelection s, String outputPath, {bool userDictionary = false, bool playAudio = true}) async {
    if (s.quantization == VoiceQuantization.int8 && !supportsQuantization(s.model, s.backend)) {
      throw ArgumentError('INT8 requires GPT-SoVITS V2 Pro or Qwen3-TTS ONNX models');
    }
    _ailiaVoiceModel.setQuantizationMode(s.quantization == VoiceQuantization.int8
        ? ailia_voice_dart.AILIA_VOICE_QUANTIZATION_INT8
        : ailia_voice_dart.AILIA_VOICE_QUANTIZATION_NONE);
    try {
      await _open(s, userDictionary);
      return await inference(getTargetText(s, userDictionary: userDictionary), outputPath, s, playAudio: playAudio);
    } finally {
      close();
    }
  }

  Future<void> _open(VoiceSelection s, bool userDictionary) async {
    String dicFolderOpenJtalk = await getModelPath("open_jtalk/open_jtalk_dic_utf_8-1.11/");
    String? userDictPath;
    if (userDictionary && usesUserDictionary(s)){
      userDictPath = await getModelPath("open_jtalk/userdic.dic");
    }
    String dicFolderG2PEn = await getModelPath("g2p_en/");
    String dicFolderG2PCn = await getModelPath("g2p_cn/");
    String dicFolderG2PW = await getModelPath("g2pw/1.1/");

    if (s.model == VoiceModel.tacotron2) {
      openTacotron2(
          await getModelPath("tacotron2/encoder.onnx"),
          await getModelPath("tacotron2/decoder_iter.onnx"),
          await getModelPath("tacotron2/postnet.onnx"),
          await getModelPath("tacotron2/waveglow.onnx"),
          dicFolderOpenJtalk,
          userDictPath: userDictPath);
    } else if (isV1(s)) {
      String folder = getModelFolder(s);
      openGPTSoVITSV1(
          await getModelPath("$folder/t2s_encoder.onnx"),
          await getModelPath("$folder/t2s_fsdec.onnx"),
          await getModelPath("$folder/t2s_sdec.opt3.onnx"),
          await getModelPath("$folder/vits.onnx"),
          await getModelPath("$folder/cnhubert.onnx"),
          dicFolderOpenJtalk,
          dicFolderG2PEn,
          dicFolderG2PCn: needsCN(s) ? dicFolderG2PCn : null,
          userDictPath: userDictPath);
    } else if (isV2(s)) {
      String folder = getModelFolder(s);
      openGPTSoVITSV2(
          await getModelPath("$folder/t2s_encoder.onnx"),
          await getModelPath("$folder/t2s_fsdec.onnx"),
          await getModelPath("$folder/t2s_sdec.opt.onnx"),
          await getModelPath("$folder/vits.onnx"),
          await getModelPath("$folder/cnhubert.onnx"),
          await getModelPath("$folder/chinese-roberta.onnx"),
          await getModelPath("$folder/vocab.txt"),
          dicFolderOpenJtalk,
          dicFolderG2PEn,
          dicFolderG2PCn: needsCN(s) ? dicFolderG2PCn : null,
          dicFolderG2PW: needsG2PW(s) ? dicFolderG2PW : null,
          userDictPath: userDictPath);
    } else if (isV3(s)) {
      String folder = getModelFolder(s);
      openGPTSoVITSV3(
          await getModelPath("$folder/t2s_encoder.onnx"),
          await getModelPath("$folder/t2s_fsdec.onnx"),
          await getModelPath("$folder/t2s_sdec.opt.onnx"),
          await getModelPath("$folder/cnhubert.onnx"),
          await getModelPath("$folder/vq_model.onnx"),
          await getModelPath("$folder/vq_cfm.onnx"),
          await getModelPath("$folder/bigvgan_model.onnx"),
          await getModelPath("$folder/chinese-roberta.onnx"),
          await getModelPath("$folder/vocab.txt"),
          dicFolderOpenJtalk,
          dicFolderG2PEn, dicFolderG2PCn, dicFolderG2PW,
          userDictPath: userDictPath);
    } else if (isV2Pro(s) || s.model.distillSize != null) {
      final folder = getModelFolder(s);
      final size = s.model.distillSize;
      final suffix = size == null ? '' : '_distill_$size';
      openGPTSoVITSV2Pro(
          await getModelPath('$folder/t2s_encoder$suffix.onnx'),
          await getModelPath('$folder/t2s_fsdec$suffix.onnx'),
          await getModelPath('$folder/t2s_sdec$suffix.opt.onnx'),
          await getModelPath('gpt-sovits-v2-pro/cnhubert.onnx'),
          await getModelPath('$folder/vits$suffix.onnx'),
          await getModelPath('gpt-sovits-v2-pro/sv.onnx'),
          size == null ? await getModelPath('$folder/chinese-roberta.onnx') : null,
          size == null ? await getModelPath('$folder/vocab.txt') : null,
          dicFolderOpenJtalk,
          size == null ? dicFolderG2PEn : null,
          size == null ? dicFolderG2PCn : null,
          size == null ? dicFolderG2PW : null,
          userDictPath: userDictPath);
    } else if (isQwen3TTS(s)) {
      String folder = getModelFolder(s);
      if (isCoreML(s)) {
        // .mlmodelcディレクトリを指定するとCore MLで推論する。参照音声のEncoderはONNXを使う。
        // 初回はOSがモデルをこの端末向けにコンパイルするため、モデルを開くのに1分程度かかる。
        openQwen3TTS(
            await getModelPath("$folder/qwen3_tts_encoder_0.6B.onnx"),
            await getModelPath("$folder/qwen3_tts_prompt_0.6B.mlmodelc"),
            await getModelPath("$folder/qwen3_tts_codec_embedding_0.6B.mlmodelc"),
            await getModelPath("$folder/qwen3_tts_talker_0.6B_0.mlmodelc"),
            await getModelPath("$folder/qwen3_tts_talker_0.6B_1.mlmodelc"),
            await getModelPath("$folder/qwen3_tts_code_predictor_0.6B.mlmodelc"),
            await getModelPath("$folder/qwen3_tts_decoder_window_0.6B.mlmodelc"),
            await getModelPath("qwen3-tts/vocab.json"),
            await getModelPath("qwen3-tts/merges.txt"),
            getQwen3Language(s));
      } else {
        openQwen3TTS(
            await getModelPath("$folder/qwen3_tts_encoder_0.6B.onnx"),
            await getModelPath("$folder/qwen3_tts_prompt_0.6B_fp16.onnx"),
            await getModelPath("$folder/qwen3_tts_codec_embedding_0.6B_fp16.onnx"),
            await getModelPath("$folder/qwen3_tts_talker_0.6B_static_fp16.onnx"),
            null,
            await getModelPath("$folder/qwen3_tts_code_predictor_0.6B_fp16.onnx"),
            await getModelPath("$folder/qwen3_tts_decoder_window_0.6B_fp16.onnx"),
            await getModelPath("qwen3-tts/vocab.json"),
            await getModelPath("qwen3-tts/merges.txt"),
            getQwen3Language(s));
      }
    }
  }
}
