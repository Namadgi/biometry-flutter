import 'dart:convert'; // for jsonEncode
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_doc_scanner/flutter_doc_scanner.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:path_provider/path_provider.dart';

/// A class to handle biometry-related operations against the Biometry v2 API.
///   - [initialize] - Initializes the Biometry class with a token, user ID, full name and an optional HTTP client.
///   - [scanDocument] - Scans a document using the flutter_doc_scanner plugin.
///   - [docAuth] - Verifies a document using the biometry service.
///   - [enrolFace] - Enrolls a face using the biometry service.
///   - [enrolVoice] - Enrolls voice using the biometry service.
///   - [faceMatch] - Matches the enrolled/captured face against a live video or the session video.
///   - [livenessCheck] - Checks face liveness, active speaker detection and visual speech recognition on a video.
///   - [faceVerify] - Verifies a face in a video against the user's enrolled face template.
///   - [voiceVerify] - Verifies a speaker in a video against the user's enrolled voice template.
///   - [deepfakeCheck] - Submits a video for asynchronous deepfake analysis.
///   - [approveConsent] - Records the user's approval of a consent template.
///   - [getConsentApprovals] - Retrieves the user's recorded consent approvals.
///   - [assertConsent] - Ensures the user has approved a given consent template.
///   - [endSession] - Ends the session and deletes the files captured during it.
///   - [dispose] - Releases the HTTP client and deletes captured files.
///
/// Every API method throws a [BiometryApiException] when the API responds
/// with a non-2xx status.
class Biometry {
  static const String _host = 'https://api.biometrysolutions.com';
  static const String _apiGateway = '$_host/api-gateway';
  static const String _apiGatewayV2 = '$_apiGateway/v2';

  final String _token;
  final http.Client _client;

  /// Whether [_client] was created by this instance (and so must be closed
  /// by [dispose]) rather than injected by the caller.
  final bool _ownsClient;

  /// The session ID to be sent with all requests to encapsulate usage.
  final String sessionId;

  /// The opaque, customer-provided identity key sent to the API as `user_id`.
  final String _userId;

  /// The full name of the user. Kept for display purposes only — it is not
  /// transmitted to the v2 API, which identifies users by [_userId].
  final String fullName;

  /// The 7-digit phrase the user speaks during capture.
  String _phrase = _generatePhrase();

  /// The path to the image of the person.
  String? _faceImagePath;

  /// Cached consent approvals, populated by [getConsentApprovals].
  List<ConsentApproval>? _cachedApprovals;

  /// Files the SDK created itself (scanned documents, portrait photos).
  /// Always deleted by [endSession] and [dispose].
  final Set<String> _ownedFiles = {};

  /// Videos passed in by the caller. Deleted by [endSession] and [dispose]
  /// only when they live in the app's temporary directory, i.e. they are
  /// throwaway captures such as the ones `BiometryScannerWidget` records.
  final Set<String> _capturedFiles = {};

  /// Client app name sent as `X-Client-App` on every API request.
  final String? _clientAppName;

  /// Client app version sent as `X-Client-App-Version` on every API request.
  final String? _clientAppVersion;

  Biometry._(
    this._token,
    this._client,
    this._ownsClient,
    this.sessionId,
    this._userId,
    this.fullName, {
    String? clientAppName,
    String? clientAppVersion,
  }) : _clientAppName = clientAppName,
       _clientAppVersion = clientAppVersion;

  /// Initializes the Biometry class with a token, user ID, full name and an optional HTTP client.
  ///
  /// [clientAppName] and [clientAppVersion] are optional. When provided, they
  /// are sent as `X-Client-App` and `X-Client-App-Version` headers on every
  /// request to the API gateway.
  ///
  /// If [client] is provided, the caller owns it and [dispose] will not close
  /// it.
  static Future<Biometry> initialize({
    required String token,
    required String userId,
    required String fullName,
    http.Client? client,
    String? clientAppName,
    String? clientAppVersion,
  }) async {
    final http.Client httpClient = client ?? http.Client();
    final String id;
    try {
      id = await _fetchSessionId(
        httpClient,
        _buildHeaders(token, clientAppName, clientAppVersion),
      );
    } catch (_) {
      if (client == null) httpClient.close();
      rethrow;
    }
    return Biometry._(
      token,
      httpClient,
      client == null,
      id,
      userId,
      fullName,
      clientAppName: clientAppName,
      clientAppVersion: clientAppVersion,
    );
  }

  /// Releases the resources held by this instance: deletes the files
  /// captured during the session and closes the HTTP client if it was
  /// created by [initialize]. The instance must not be used afterwards.
  Future<void> dispose() async {
    await _deleteSessionFiles();
    if (_ownsClient) {
      _client.close();
    }
  }

  /// Resets the phrase to a new random 7-digit sequence with unique digits (0-9).
  /// Uses the same generation logic as during initialization.
  void resetPhrase() {
    _phrase = _generatePhrase();
  }

  static String _generatePhrase() {
    final allDigits = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]..shuffle(Random.secure());
    return allDigits.take(7).join();
  }

  /// Return the face path captured by docAuth
  String? get faceImagePath => _faceImagePath;

  /// Fetches a new session ID from the API.
  static Future<String> _fetchSessionId(
    http.Client client,
    Map<String, String> headers,
  ) async {
    final uri = Uri.parse('$_apiGatewayV2/sessions?warmup=true');

    final request = http.Request('POST', uri)..headers.addAll(headers);

    final response = await http.Response.fromStream(await client.send(request));
    _log('Start session: ${response.statusCode}');
    if (response.statusCode != 200) {
      throw BiometryApiException(
        'Failed to retrieve session ID',
        statusCode: response.statusCode,
        body: response.body,
      );
    }
    final jsonResponse = jsonDecode(response.body);
    final dataRaw = jsonResponse is Map<String, dynamic>
        ? jsonResponse['data']
        : null;
    final id = dataRaw is Map<String, dynamic>
        ? dataRaw['session_id'] as String?
        : null;
    if (id == null || id.isEmpty) {
      throw BiometryApiException(
        'Failed to retrieve session ID: missing session_id in response',
        statusCode: response.statusCode,
        body: response.body,
      );
    }
    return id;
  }

  /// Ends the session by sending a POST request to the API, then deletes
  /// the files captured during the session (see [dispose]).
  ///
  /// If [phoneNumber] is provided, the API additionally runs a SIM-swap
  /// fraud check for that number.
  Future<http.Response> endSession({String? phoneNumber}) async {
    final uri = Uri.parse('$_apiGatewayV2/sessions/$sessionId/end');

    final request = http.Request('POST', uri)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        if (phoneNumber != null) 'phone_number': phoneNumber,
      });

    final response = await _send(request, 'End session');
    await _deleteSessionFiles();
    return response;
  }

  /// Scans a document using the `flutter_doc_scanner` plugin and returns the
  /// path to the first scanned image.
  ///
  /// Returns an empty `String` if the user cancels the scan or scanning
  /// fails.
  Future<String> scanDocument() async {
    try {
      final result = await FlutterDocScanner().getScannedDocumentAsImages(
        page: 1,
      );
      if (result == null || result.images.isEmpty) {
        return "";
      }
      final path = result.images.first;
      _ownedFiles.add(_stripFileUriPrefix(path));
      return path;
    } on DocScanException catch (e) {
      _log("Document scan failed: ${e.code} ${e.message}");
      return "";
    }
  }

  /// Returns the phrase as a string of words.
  String get phraseWords {
    const words = [
      'Zero', 'One', 'Two', 'Three', 'Four', //
      'Five', 'Six', 'Seven', 'Eight', 'Nine',
    ];
    return _phrase.split('').map((e) => words[int.parse(e)]).join(' ');
  }

  /// Returns the phrase as a string of integers.
  String get phraseAsIntList {
    return _phrase.split('').join(', ');
  }

  /// Enrolls a face using the biometry service.
  Future<http.Response> enrolFace() async {
    final faceImagePath = _requireFaceImage();

    final request =
        http.MultipartRequest(
            'POST',
            Uri.parse('$_apiGatewayV2/enrollments/face'),
          )
          ..fields['request'] = jsonEncode({'user_id': _userId})
          ..files.add(await _imagePart('face', faceImagePath));

    return _send(request, 'Face enrollment');
  }

  /// Enrolls voice using the biometry service.
  Future<http.Response> enrolVoice({
    required File videoFile,
    String? vocabulary,
  }) async {
    final request =
        http.MultipartRequest(
            'POST',
            Uri.parse('$_apiGatewayV2/enrollments/voice'),
          )
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'phrase': phraseWords,
            if (vocabulary != null) 'vocabulary': vocabulary,
          })
          ..files.add(await _videoPart('voice', videoFile));

    return _send(request, 'Voice enrollment');
  }

  /// Verifies an identity document using the biometry service.
  ///
  /// Sends a POST request to the biometry service with the scanned document.
  /// Returns a `Future<http.Response>` object.
  /// Throws a [BiometryException] if the scan is cancelled and a
  /// [BiometryApiException] if the request fails.
  ///
  /// On success, the document's portrait photo (if the API returned one) is
  /// saved to a temporary file and exposed via [faceImagePath] for use by
  /// [enrolFace] and [faceMatch]. If the response has no usable portrait,
  /// [faceImagePath] is `null` afterwards — a portrait from an earlier scan
  /// is never reused.
  ///
  /// [provider] and [mrzProvider] override the project's default document
  /// authenticity / MRZ extraction providers when supplied.
  Future<http.Response> docAuth({String? provider, String? mrzProvider}) async {
    final docFile = await scanDocument();
    if (docFile.isEmpty) {
      throw const BiometryException(
        'Document scan failed: No document file path received',
      );
    }
    final filePath = _stripFileUriPrefix(docFile);

    final request =
        http.MultipartRequest(
            'POST',
            Uri.parse('$_apiGatewayV2/documents/check'),
          )
          ..fields['request'] = jsonEncode({
            'session_id': sessionId,
            if (provider != null) 'provider': provider,
            if (mrzProvider != null) 'mrz_provider': mrzProvider,
          })
          ..files.add(await _imagePart('document', filePath));

    final response = await _send(request, 'DocAuth');

    await _replaceFaceImage(response);

    return response;
  }

  /// Matches the captured/enrolled face against either a fresh [video] or,
  /// by default, the video already captured for the current session.
  ///
  /// When [useSessionVideo] is `false`, [video] is required.
  Future<http.Response> faceMatch({
    File? video,
    bool useSessionVideo = true,
  }) async {
    final faceImagePath = _requireFaceImage();
    if (!useSessionVideo && video == null) {
      throw const BiometryException(
        'A video file is required when useSessionVideo is false.',
      );
    }

    final request =
        http.MultipartRequest('POST', Uri.parse('$_apiGatewayV2/face-match'))
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'session_id': sessionId,
            'use_session_video': useSessionVideo,
          })
          ..files.add(await _imagePart('reference_image', faceImagePath));

    if (!useSessionVideo && video != null) {
      request.files.add(await _videoPart('video', video));
    }

    return _send(request, 'Face match');
  }

  /// Checks face liveness, active speaker detection, and visual speech
  /// recognition anti-spoofing on [video].
  ///
  /// This is one of the endpoints that together replace the v1
  /// `processVideo` call, which has no direct v2 equivalent. Pass service
  /// names in [excludeServices] (from `face_liveness_detection`,
  /// `active_speaker_detection`, `visual_speech_recognition`,
  /// `face_recognition`, `voice_recognition`) to skip them.
  Future<http.Response> livenessCheck({
    required File video,
    List<String>? excludeServices,
    String? trigger,
    String? vocabulary,
  }) async {
    final request =
        http.MultipartRequest('POST', Uri.parse('$_apiGatewayV2/liveness'))
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'phrase': phraseWords,
            'session_id': sessionId,
            if (excludeServices != null)
              'services': {'exclude': excludeServices},
            if (trigger != null) 'trigger': trigger,
            if (vocabulary != null) 'vocabulary': vocabulary,
          })
          ..files.add(await _videoPart('video', video));

    return _send(request, 'Liveness check');
  }

  /// Verifies the face in [video] against the user's enrolled face template.
  Future<http.Response> faceVerify({
    required File video,
    String? vocabulary,
  }) async {
    final request =
        http.MultipartRequest('POST', Uri.parse('$_apiGatewayV2/face-verify'))
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'phrase': phraseWords,
            'session_id': sessionId,
            if (vocabulary != null) 'vocabulary': vocabulary,
          })
          ..files.add(await _videoPart('video', video));

    return _send(request, 'Face verify');
  }

  /// Verifies the speaker in [video] against the user's enrolled voice
  /// template.
  Future<http.Response> voiceVerify({
    required File video,
    String? vocabulary,
  }) async {
    final request =
        http.MultipartRequest('POST', Uri.parse('$_apiGatewayV2/voice-verify'))
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'phrase': phraseWords,
            'session_id': sessionId,
            if (vocabulary != null) 'vocabulary': vocabulary,
          })
          ..files.add(await _videoPart('voice', video));

    return _send(request, 'Voice verify');
  }

  /// Submits [video] for asynchronous deepfake analysis.
  ///
  /// The response body contains a check `status`
  /// (`pending`/`processing`/`completed`/`failed`) rather than an immediate
  /// verdict — poll `GET /v2/deepfake/checks/{id}` (not yet wrapped by this
  /// SDK) using the returned check `id` if you need the final result.
  Future<http.Response> deepfakeCheck({required File video}) async {
    final request =
        http.MultipartRequest(
            'POST',
            Uri.parse('$_apiGatewayV2/deepfake/checks'),
          )
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'session_id': sessionId,
          })
          ..files.add(await _videoPart('video', video));

    return _send(request, 'Deepfake check');
  }

  /// Records that the user has approved the consent template [consentId].
  ///
  /// Note: the v2 API has no revoke/unapprove endpoint — unlike v1's
  /// `allowConsent(consent: false)`, there is currently no way to withdraw
  /// a recorded approval through this API.
  Future<http.Response> approveConsent({required String consentId}) async {
    final uri = Uri.parse(
      '$_apiGatewayV2/consents/${Uri.encodeComponent(consentId)}/approve/${Uri.encodeComponent(_userId)}',
    );

    final response = await _send(http.Request('POST', uri), 'Consent approval');
    _cachedApprovals = null;
    return response;
  }

  /// Ensures the user has approved the consent template [consentId].
  ///
  /// Approvals fetched earlier in the session are reused when they already
  /// contain [consentId]; otherwise they are re-fetched, so an approval
  /// recorded elsewhere (another device, the dashboard) is picked up.
  /// Throws a [BiometryException] if the consent has not been approved.
  Future<void> assertConsent({required String consentId}) async {
    bool approves(List<ConsentApproval> approvals) =>
        approvals.any((a) => a.consentId == consentId);

    final cached = _cachedApprovals;
    if (cached != null && approves(cached)) return;

    if (!approves(await getConsentApprovals())) {
      throw BiometryException(
        'User "$_userId" has not approved consent "$consentId".',
      );
    }
  }

  /// Retrieves all consent approvals recorded for the current user.
  Future<List<ConsentApproval>> getConsentApprovals() async {
    final uri = Uri.parse(
      '$_apiGatewayV2/consents/my-approvals/${Uri.encodeComponent(_userId)}',
    );

    final response = await _client.get(uri, headers: _headers);
    _log('Get consent approvals: ${response.statusCode}');

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw BiometryApiException(
        'Failed to fetch consent approvals',
        statusCode: response.statusCode,
        body: response.body,
      );
    }

    final json = jsonDecode(response.body);
    final dataRaw = json is Map<String, dynamic> ? json['data'] : null;
    if (dataRaw is! List) {
      throw BiometryApiException(
        'Unexpected consent approvals response format',
        statusCode: response.statusCode,
        body: response.body,
      );
    }
    final approvals = dataRaw
        .map((e) => ConsentApproval.fromJson(e as Map<String, dynamic>))
        .toList();
    _cachedApprovals = approvals;
    return approvals;
  }

  /// Sends [request] with the auth and client-app headers, and returns the
  /// buffered response. Throws a [BiometryApiException] labelled with
  /// [operation] on a non-2xx status.
  Future<http.Response> _send(
    http.BaseRequest request,
    String operation,
  ) async {
    request.headers.addAll(_headers);
    final response = await http.Response.fromStream(
      await _client.send(request),
    );
    _log('$operation: ${response.statusCode}');

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw BiometryApiException(
        '$operation failed',
        statusCode: response.statusCode,
        body: response.body,
      );
    }
    return response;
  }

  Map<String, String> get _headers =>
      _buildHeaders(_token, _clientAppName, _clientAppVersion);

  static Map<String, String> _buildHeaders(
    String token,
    String? clientAppName,
    String? clientAppVersion,
  ) => {
    'Authorization': 'Bearer $token',
    if (clientAppName != null && clientAppName.isNotEmpty)
      'X-Client-App': clientAppName,
    if (clientAppVersion != null && clientAppVersion.isNotEmpty)
      'X-Client-App-Version': clientAppVersion,
  };

  /// Logs [message] in debug builds only. Never pass tokens, phrases,
  /// headers or response bodies — they contain credentials or personal data.
  static void _log(String message) {
    if (kDebugMode) {
      dev.log(message, name: 'biometry');
    }
  }

  String _requireFaceImage() {
    final path = _faceImagePath;
    if (path == null) {
      throw const BiometryException(
        'No face image available. Call docAuth() first and check that it '
        'returned a portrait photo.',
      );
    }
    return path;
  }

  Future<http.MultipartFile> _imagePart(String field, String path) =>
      http.MultipartFile.fromPath(
        field,
        path,
        contentType: _imageMediaType(path),
      );

  Future<http.MultipartFile> _videoPart(String field, File video) {
    _capturedFiles.add(video.path);
    return http.MultipartFile.fromPath(
      field,
      video.path,
      contentType: _videoMediaType(video.path),
    );
  }

  static MediaType _imageMediaType(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.jpg') || lower.endsWith('.jpeg')
        ? MediaType('image', 'jpeg')
        : MediaType('image', 'png');
  }

  static MediaType _videoMediaType(String path) {
    final extension = path.split('.').last.toLowerCase();
    switch (extension) {
      case 'mov':
      case 'qt':
        return MediaType('video', 'quicktime');
      case 'm4v':
        return MediaType('video', 'mp4');
      default:
        return MediaType('video', extension);
    }
  }

  /// Replaces the current portrait photo with the one in [response] — or
  /// clears it if the response has none — deleting the previous file.
  Future<void> _replaceFaceImage(http.Response response) async {
    final previous = _faceImagePath;
    _faceImagePath = await _saveFaceImage(response);
    if (previous != null) {
      _ownedFiles.remove(previous);
      await _deleteFile(previous);
    }
  }

  /// Saves the portrait photo in a docAuth [response] to the temporary
  /// directory (excluded from device backups) and returns its path, or
  /// `null` if the response has no valid portrait photo.
  Future<String?> _saveFaceImage(http.Response response) async {
    try {
      final jsonResponse = jsonDecode(utf8.decode(response.bodyBytes));
      final dataRaw = jsonResponse is Map<String, dynamic>
          ? jsonResponse['data']
          : null;
      final portraitPhotoBase64 = dataRaw is Map<String, dynamic>
          ? dataRaw['portrait_photo']
          : null;

      if (portraitPhotoBase64 is! String ||
          !_isValidBase64(portraitPhotoBase64)) {
        _log('DocAuth response has no valid portrait_photo');
        return null;
      }

      final imageBytes = base64Decode(portraitPhotoBase64);

      final directory = await getTemporaryDirectory();
      final filePath =
          '${directory.path}/biometry_portrait_'
          '${DateTime.now().millisecondsSinceEpoch}.${_imageExtension(imageBytes)}';

      await File(filePath).writeAsBytes(imageBytes);
      _ownedFiles.add(filePath);
      return filePath;
    } catch (e, stackTrace) {
      _log('Error processing face image: $e');
      if (kDebugMode) {
        dev.log('', name: 'biometry', error: e, stackTrace: stackTrace);
      }
      return null;
    }
  }

  /// Picks a file extension from the image's magic bytes, so the saved file
  /// (and the content type later derived from it) matches its real format.
  static String _imageExtension(List<int> bytes) {
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'jpg';
    }
    return 'png';
  }

  bool _isValidBase64(String str) {
    if (str.isEmpty) return false;

    final base64Pattern = RegExp(r'^[A-Za-z0-9+/=]+$');
    if (!base64Pattern.hasMatch(str)) return false;

    if (str.length % 4 != 0) return false;

    if (str.contains('=')) {
      if (!str.endsWith('=') && !str.endsWith('==')) return false;
      final paddingStart = str.indexOf('=');
      if (str.substring(paddingStart).contains(RegExp(r'[^=]'))) return false;
    }

    try {
      base64Decode(str);
      return true;
    } catch (e) {
      return false;
    }
  }

  String _stripFileUriPrefix(String uri) {
    if (uri.startsWith('file://')) {
      return Uri.parse(uri).toFilePath();
    }
    return uri;
  }

  /// Deletes the files the SDK created plus any caller-supplied videos that
  /// live in the temporary directory. Never touches other files, and never
  /// throws — cleanup failures are logged and skipped.
  Future<void> _deleteSessionFiles() async {
    final toDelete = {..._ownedFiles};
    if (_capturedFiles.isNotEmpty) {
      try {
        final tempDir = (await getTemporaryDirectory()).absolute.path;
        final prefix = tempDir.endsWith(Platform.pathSeparator)
            ? tempDir
            : '$tempDir${Platform.pathSeparator}';
        toDelete.addAll(
          _capturedFiles.where(
            (path) => File(path).absolute.path.startsWith(prefix),
          ),
        );
      } catch (e) {
        _log('Could not resolve the temporary directory: $e');
      }
    }

    for (final path in toDelete) {
      await _deleteFile(path);
    }
    _ownedFiles.clear();
    _capturedFiles.clear();
    _faceImagePath = null;
  }

  static Future<void> _deleteFile(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    } catch (e) {
      _log('Could not delete $path: $e');
    }
  }
}

/// Thrown by [Biometry] when an operation cannot be performed, for example
/// when a required capture is missing.
class BiometryException implements Exception {
  /// A human-readable description of the failure.
  final String message;

  /// Creates an exception with the given [message].
  const BiometryException(this.message);

  @override
  String toString() => 'BiometryException: $message';
}

/// Thrown by [Biometry] when the API responds with an error status or an
/// unexpected body.
class BiometryApiException extends BiometryException {
  /// The HTTP status code of the response.
  final int statusCode;

  /// The raw response body. It may contain personal data, so it is not
  /// included in [toString]; avoid logging it in production.
  final String body;

  /// Creates an exception for a failed API response.
  const BiometryApiException(
    super.message, {
    required this.statusCode,
    required this.body,
  });

  @override
  String toString() => 'BiometryApiException: $message (HTTP $statusCode)';
}

/// A single consent approval record, as returned by
/// [Biometry.getConsentApprovals].
class ConsentApproval {
  /// The ID of the consent template that was approved.
  final String consentId;

  /// The user who approved it.
  final String userId;

  /// When the approval was recorded.
  final DateTime approvedAt;

  /// Creates an approval record with the given fields.
  const ConsentApproval({
    required this.consentId,
    required this.userId,
    required this.approvedAt,
  });

  /// Parses [ConsentApproval] from the API JSON shape.
  factory ConsentApproval.fromJson(Map<String, dynamic> json) =>
      ConsentApproval(
        consentId: json['consent_id'] as String,
        userId: json['user_id'] as String,
        approvedAt: DateTime.parse(json['approved_at'] as String),
      );
}
