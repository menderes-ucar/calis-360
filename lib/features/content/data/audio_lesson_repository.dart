import 'package:cloud_functions/cloud_functions.dart';

class AudioLessonAuthorization {
  const AudioLessonAuthorization({
    required this.premium,
    required this.creditCost,
    required this.creditBalance,
    required this.replay,
    this.audioUrl,
    this.personalText,
  });

  final bool premium;
  final int creditCost;
  final int creditBalance;
  final bool replay;

  /// Sunucunun verdiği kısa ömürlü mp3 bağlantısı. Yoksa cihaz sesi (TTS) kullanılır.
  final String? audioUrl;

  /// Kisisel not modunda sunucunun okudugu (ve ucretlendirdigi) metin.
  final String? personalText;
}

class AudioLessonRepository {
  AudioLessonRepository({
    required FirebaseFunctions functions,
  }) : _functions = functions;

  final FirebaseFunctions _functions;

  Future<AudioLessonAuthorization> authorize({
    required String subjectId,
    required String unitId,
    required String topicId,
    bool personal = false,
  }) async {
    final requestId =
        'audio_${DateTime.now().microsecondsSinceEpoch}_$topicId';

    final callable = _functions.httpsCallable(
      'authorizeAudioLesson',
      options: HttpsCallableOptions(
        timeout: const Duration(seconds: 30),
      ),
    );

    final response = await callable.call<Map<String, dynamic>>({
      'subjectId': subjectId,
      'unitId': unitId,
      'topicId': topicId,
      'requestId': requestId,
      if (personal) 'kind': 'personal',
    });

    final data = response.data;

    return AudioLessonAuthorization(
      premium: data['premium'] == true,
      creditCost: (data['creditCost'] as num?)?.toInt() ?? 0,
      creditBalance: (data['creditBalance'] as num?)?.toInt() ?? 0,
      replay: data['replay'] == true,
      audioUrl: _cleanUrl(data['audioUrl']),
      personalText: data['personalText'] is String
          ? data['personalText'] as String
          : null,
    );
  }

  static String? _cleanUrl(Object? value) {
    if (value is! String) return null;
    final uri = Uri.tryParse(value.trim());
    if (uri == null || uri.scheme != 'https') return null;
    return value.trim();
  }
}
