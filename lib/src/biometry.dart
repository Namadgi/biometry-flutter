import 'dart:async';
import 'dart:convert'; // for jsonEncode
import 'dart:developer' as dev;
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_doc_scanner/flutter_doc_scanner.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:path_provider/path_provider.dart';

/// Returns headers to add to a request. Called before every request, so it can
/// return a freshly refreshed app session token. See [Biometry.initialize].
typedef BiometryHeadersProvider = FutureOr<Map<String, String>> Function();

/// The requests the SDK sends, used as keys of the `paths` map on
/// [Biometry.initialize] to change where each one goes in proxy mode.
///
/// [Biometry.defaultProxyPaths] lists the default path of each operation.
enum ProxyOperation {
  /// Starts a session in [Biometry.initialize]: `POST /sessions`. The SDK
  /// adds `?warmup=true`.
  startSession,

  /// [Biometry.endSession]: `POST /sessions/{session_id}/end`.
  endSession,

  /// [Biometry.livenessCheck]: `POST /liveness`.
  liveness,

  /// [Biometry.faceVerify]: `POST /face-verify`.
  faceVerify,

  /// [Biometry.voiceVerify]: `POST /voice-verify`.
  voiceVerify,

  /// [Biometry.faceMatch]: `POST /face-match`.
  faceMatch,

  /// [Biometry.enrolFace]: `POST /enrollments/face`.
  enrollFace,

  /// [Biometry.enrolVoice]: `POST /enrollments/voice`.
  enrollVoice,

  /// [Biometry.docAuth]: `POST /documents/check`.
  checkDocument,

  /// [Biometry.deepfakeCheck]: `POST /deepfake/checks`.
  deepfakeCheck,

  /// [Biometry.approveConsent]:
  /// `POST /consents/{consent_id}/approve/{user_id}`.
  approveConsent,

  /// [Biometry.getConsentApprovals]: `GET /consents/my-approvals/{user_id}`.
  getConsentApprovals,
}

/// A class to handle biometry-related operations against the Biometry v2 API.
///   - [initialize] - Initializes the Biometry class with a user ID and either a token or a backend proxy base URL.
///   - [scanDocument] - Scans a document using the flutter_doc_scanner plugin.
///   - [docAuth] - Verifies a document using the biometry service.
///   - [enrolFace] - Enrolls a face using the biometry service.
///   - [enrolVoice] - Enrolls voice using the biometry service.
///   - [faceMatch] - Matches the enrolled/captured face against a live video or the session video.
///   - [livenessCheck] - Checks face liveness, active speaker detection and visual speech recognition on a video.
///   - [faceVerify] - Verifies a face in a video against the user's enrolled face template.
///   - [voiceVerify] - Verifies a speaker in a video against the user's enrolled voice template.
///   - [deepfakeCheck] - Submits a video for asynchronous deepfake analysis.
///   - [giveConsent] - Records the user's authorization and storage consent, which enrollment requires.
///   - [revokeConsent] - Withdraws the user's authorization and/or storage consent.
///   - [getConsentStatus] - Retrieves the user's authorization and storage consent.
///   - [approveConsent] - Records the user's approval of a custom consent template (does not unlock enrollment).
///   - [getConsentApprovals] - Retrieves the user's recorded consent template approvals.
///   - [assertConsent] - Ensures the user has approved a given consent template.
///   - [setChallenge] - Uses the liveness challenge your backend issued as the spoken phrase.
///   - [endSession] - Ends the session and deletes the files captured during it.
///   - [dispose] - Releases the HTTP client and deletes captured files.
///
/// Every API method throws a [BiometryApiException] when the API responds
/// with a non-2xx status.
///
/// The phrase the user speaks should come from your backend via
/// [setChallenge]. If you don't call it, [initialize] generates the digits on
/// the device; that fallback is deprecated because it does not stop replays.
class Biometry {
  /// Default origin used when [initialize] is called without `baseUrl`.
  static const String defaultBaseUrl = 'https://api.biometrysolutions.com';
  static const String _apiGatewayV2Path = '/api-gateway/v2';

  /// The v2 consents path, used only in direct mode (see [giveConsent]).
  static const String _consentsPath = '/users/{user_id}/consents';

  /// The default path of each request in proxy mode, relative to `baseUrl`.
  ///
  /// These are the Biometry v2 API paths without the `/api-gateway/v2`
  /// prefix. In direct mode (no `baseUrl`) the SDK always calls
  /// `https://api.biometrysolutions.com/api-gateway/v2` followed by these
  /// paths. Override any of them with `paths` on [initialize].
  static const Map<ProxyOperation, String> defaultProxyPaths = {
    ProxyOperation.startSession: '/sessions',
    ProxyOperation.endSession: '/sessions/{session_id}/end',
    ProxyOperation.liveness: '/liveness',
    ProxyOperation.faceVerify: '/face-verify',
    ProxyOperation.voiceVerify: '/voice-verify',
    ProxyOperation.faceMatch: '/face-match',
    ProxyOperation.enrollFace: '/enrollments/face',
    ProxyOperation.enrollVoice: '/enrollments/voice',
    ProxyOperation.checkDocument: '/documents/check',
    ProxyOperation.deepfakeCheck: '/deepfake/checks',
    ProxyOperation.approveConsent: '/consents/{consent_id}/approve/{user_id}',
    ProxyOperation.getConsentApprovals: '/consents/my-approvals/{user_id}',
  };

  /// Matches a `{name}` placeholder in a request path.
  static final RegExp _placeholderPattern = RegExp(r'\{([^{}]*)\}');

  static String _phrase = '';

  /// Project API token, or `null` in proxy mode (no `Authorization` header is
  /// added by the SDK then).
  final String? _token;
  final http.Client _client;

  /// Whether [_client] was created by this instance (and so must be closed
  /// by [dispose]) rather than injected by the caller.
  final bool _ownsClient;

  /// The prefix of every request URL: `baseUrl` in proxy mode, or
  /// `https://api.biometrysolutions.com/api-gateway/v2` in direct mode.
  final String _urlPrefix;

  /// The path of each request, appended to [_urlPrefix].
  final Map<ProxyOperation, String> _paths;

  /// Whether [initialize] was given a `baseUrl` (proxy mode).
  final bool _proxyMode;

  /// Extra headers from [initialize] sent on every request.
  final Map<String, String> _headers;

  /// Called before every request; its headers are applied after [_headers].
  final BiometryHeadersProvider? _headersProvider;

  /// The session ID to be sent with all requests to encapsulate usage.
  final String sessionId;

  /// The opaque, customer-provided identity key sent to the API as `user_id`.
  final String _userId;

  /// The full name passed to [initialize], or an empty string.
  ///
  /// Not sent to the API since 2.0.0: the v2 API identifies users by `userId`.
  @Deprecated(
    'Not used by the v2 API, which identifies users by userId. '
    'Will be removed in a future major version.',
  )
  final String fullName;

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
    // ignore: deprecated_member_use_from_same_package
    this.fullName, {
    required String urlPrefix,
    required Map<ProxyOperation, String> paths,
    required bool proxyMode,
    required Map<String, String> headers,
    BiometryHeadersProvider? headersProvider,
    String? clientAppName,
    String? clientAppVersion,
  }) : _urlPrefix = urlPrefix,
       _paths = paths,
       _proxyMode = proxyMode,
       _headers = headers,
       _headersProvider = headersProvider,
       _clientAppName = clientAppName,
       _clientAppVersion = clientAppVersion;

  /// Starts a Biometry session for [userId] and returns a ready [Biometry].
  ///
  /// There are two ways to authenticate:
  ///
  /// * **Proxy mode (recommended for apps).** Pass [baseUrl], the address of
  ///   your own backend, and leave [token] out. Requests go to [baseUrl]
  ///   followed by the paths in [defaultProxyPaths], so a session start goes
  ///   to `<baseUrl>/sessions`. Your backend authenticates the app user,
  ///   rebuilds the request, adds `Authorization: Bearer <project token>` and
  ///   sends it to the matching `https://api.biometrysolutions.com/api-gateway/v2`
  ///   path (the default path, even when you rename the route with [paths]).
  ///   Use [headers] to send your app's own credentials (for
  ///   example your user's session token) to that backend.
  /// * **Direct mode.** Pass the project API [token] and no [baseUrl]. Requests
  ///   go straight to the Biometry API with `Authorization: Bearer <token>`.
  ///   Anyone who unpacks the app can extract the token, so only use this for
  ///   testing or internal apps.
  ///
  /// [token] is required when [baseUrl] is not set. If both are set, the
  /// token is sent to [baseUrl].
  ///
  /// [baseUrl] must use `https` in release builds; `http` is accepted there
  /// only for `localhost`, `127.0.0.1` and `::1`. Debug and profile builds
  /// accept any `http` address, so a local backend works during development.
  ///
  /// [headers] and [headersProvider] only apply in proxy mode (with
  /// [baseUrl]). Without [baseUrl] they are ignored and a warning is printed
  /// with `debugPrint`, so your app's credentials never go to Biometry.
  ///
  /// [paths] changes the path of some requests in proxy mode, so your backend
  /// can use its own route names, for example
  /// `{ProxyOperation.liveness: '/verify/liveness'}`. Operations you leave out
  /// keep their [defaultProxyPaths] entry. Each path must start with `/`,
  /// must not contain `?` or `#`, and must contain exactly the placeholders
  /// its default has (such as `{session_id}`), once each; the SDK fills them
  /// in URI-encoded. Like [headers], [paths] is ignored with a `debugPrint`
  /// warning without [baseUrl].
  ///
  /// [headers] are added to every request after `Authorization` and the
  /// client app headers, so a header with the same name (compared
  /// case-insensitively) replaces them. [headersProvider] is called before
  /// every request, including the session start, and its headers are applied
  /// last; use it when your app's session token can be refreshed while the
  /// [Biometry] instance is alive.
  ///
  /// [clientAppName] and [clientAppVersion] are optional. When provided, they
  /// are sent as `X-Client-App` and `X-Client-App-Version` headers on every
  /// request.
  ///
  /// [fullName] is deprecated and not sent to the API; it is only kept on the
  /// [fullName] field for apps that still read it.
  ///
  /// Throws an [ArgumentError] if neither [token] nor [baseUrl] is given, if
  /// [baseUrl] is not an absolute `http` or `https` URL, or if a path in
  /// [paths] is invalid (only checked with [baseUrl]).
  static Future<Biometry> initialize({
    String? token,
    required String userId,
    @Deprecated(
      'Not used by the v2 API, which identifies users by userId. '
      'Will be removed in a future major version.',
    )
    String? fullName,
    String? baseUrl,
    Map<String, String>? headers,
    BiometryHeadersProvider? headersProvider,
    Map<ProxyOperation, String>? paths,
    http.Client? client,
    String? clientAppName,
    String? clientAppVersion,
  }) async {
    final resolvedBaseUrl = _resolveBaseUrl(baseUrl);
    final String? authToken = (token == null || token.isEmpty) ? null : token;
    if (authToken == null && baseUrl == null) {
      throw ArgumentError.value(
        token,
        'token',
        'A token is required unless baseUrl points at your own backend',
      );
    }
    // headers and headersProvider are for your own backend (proxy mode). The
    // Biometry API needs only the token, so they are ignored without baseUrl.
    final bool proxyMode = baseUrl != null;
    if (!proxyMode &&
        ((headers != null && headers.isNotEmpty) || headersProvider != null)) {
      debugPrint(
        'Biometry: headers and headersProvider only apply with '
        'baseUrl (proxy mode); they are ignored.',
      );
    }
    final extraHeaders = Map<String, String>.unmodifiable(
      proxyMode ? (headers ?? const {}) : const <String, String>{},
    );
    final BiometryHeadersProvider? extraHeadersProvider = proxyMode
        ? headersProvider
        : null;
    // Proxy mode uses the v2 paths without the /api-gateway/v2 prefix, so
    // your backend names its own routes; direct mode calls the gateway.
    if (!proxyMode && paths != null && paths.isNotEmpty) {
      debugPrint(
        'Biometry: paths only apply with baseUrl (proxy mode); '
        'they are ignored.',
      );
    }
    final urlPrefix = proxyMode
        ? resolvedBaseUrl
        : '$resolvedBaseUrl$_apiGatewayV2Path';
    final requestPaths = proxyMode ? _resolvePaths(paths) : defaultProxyPaths;

    final http.Client httpClient = client ?? http.Client();
    final String id;
    try {
      id = await _fetchSessionId(
        _buildUri(
          urlPrefix,
          requestPaths[ProxyOperation.startSession]!,
          query: 'warmup=true',
        ),
        await _resolveHeaders(
          token: authToken,
          clientAppName: clientAppName,
          clientAppVersion: clientAppVersion,
          headers: extraHeaders,
          headersProvider: extraHeadersProvider,
        ),
        httpClient,
      );
    } catch (_) {
      if (client == null) httpClient.close();
      rethrow;
    }
    // Keep a challenge set with setChallenge() before initialize(); otherwise
    // fall back to the deprecated device-generated phrase.
    if (!_challengeSet) {
      _phrase = _generateDevicePhrase();
      _warnDeviceGeneratedChallenge();
    }

    return Biometry._(
      authToken,
      httpClient,
      client == null,
      id,
      userId,
      fullName ?? '',
      urlPrefix: urlPrefix,
      paths: requestPaths,
      proxyMode: proxyMode,
      headers: extraHeaders,
      headersProvider: extraHeadersProvider,
      clientAppName: clientAppName,
      clientAppVersion: clientAppVersion,
    );
  }

  /// Returns [baseUrl] without trailing slashes, or [defaultBaseUrl].
  static String _resolveBaseUrl(String? baseUrl) {
    if (baseUrl == null) return defaultBaseUrl;
    final trimmed = baseUrl.trim().replaceFirst(RegExp(r'/+$'), '');
    final uri = Uri.tryParse(trimmed);
    if (uri == null ||
        !(uri.scheme == 'https' || uri.scheme == 'http') ||
        uri.host.isEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError.value(
        baseUrl,
        'baseUrl',
        'Must be an absolute http or https URL without a query or fragment',
      );
    }
    // Flutter's HTTP client ignores the Android and iOS cleartext rules, so
    // an http baseUrl would send headers and recordings unencrypted. Debug
    // and profile builds accept any http address for local development
    // (for example the Android emulator's 10.0.2.2); release builds accept
    // http only for this device.
    if (uri.scheme == 'http' &&
        (debugReleaseModeOverride ?? kReleaseMode) &&
        !_isLoopbackHost(uri.host)) {
      throw ArgumentError.value(
        baseUrl,
        'baseUrl',
        'Must use https in release builds (http is only allowed for '
            'localhost, 127.0.0.1 and ::1)',
      );
    }
    return trimmed;
  }

  static bool _isLoopbackHost(String host) {
    final h = host.toLowerCase();
    // Only the exact name: *.localhost is not guaranteed to resolve to
    // this device.
    if (h == 'localhost') return true;
    final ip = InternetAddress.tryParse(h);
    return ip != null && ip.isLoopback;
  }

  /// Lets tests check the release-build rules for [baseUrl]; null uses the
  /// real build mode.
  @visibleForTesting
  static bool? debugReleaseModeOverride;

  /// [defaultProxyPaths] with each override in [overrides] applied after
  /// checking it. Throws an [ArgumentError] for an invalid path.
  static Map<ProxyOperation, String> _resolvePaths(
    Map<ProxyOperation, String>? overrides,
  ) {
    if (overrides == null || overrides.isEmpty) return defaultProxyPaths;
    final result = Map<ProxyOperation, String>.of(defaultProxyPaths);
    overrides.forEach((operation, path) {
      _validateProxyPath(operation, path);
      result[operation] = path;
    });
    return Map.unmodifiable(result);
  }

  /// The placeholder names in [path], sorted, with duplicates kept.
  static List<String> _placeholders(String path) =>
      _placeholderPattern.allMatches(path).map((m) => m[1]!).toList()..sort();

  static void _validateProxyPath(ProxyOperation operation, String path) {
    final name = 'paths[ProxyOperation.${operation.name}]';
    if (!path.startsWith('/')) {
      throw ArgumentError.value(path, name, 'must start with "/"');
    }
    if (path.contains('?') || path.contains('#')) {
      throw ArgumentError.value(
        path,
        name,
        'must not contain "?" or "#"; the SDK adds any query string itself',
      );
    }
    final expected = _placeholders(defaultProxyPaths[operation]!);
    final actual = _placeholders(path);
    final strayBrace = path
        .replaceAll(_placeholderPattern, '')
        .contains(RegExp(r'[{}]'));
    if (strayBrace || !listEquals(expected, actual)) {
      final wanted = expected.isEmpty
          ? 'no placeholders'
          : 'exactly the placeholders '
                '${expected.map((p) => '{$p}').join(', ')}, once each';
      throw ArgumentError.value(
        path,
        name,
        'must contain $wanted, like "${defaultProxyPaths[operation]}"',
      );
    }
  }

  /// [prefix] followed by [path] with each `{name}` placeholder replaced by
  /// the URI-encoded value from [values], then `?query` when [query] is set.
  static Uri _buildUri(
    String prefix,
    String path, {
    Map<String, String> values = const {},
    String? query,
  }) {
    final filled = path.replaceAllMapped(
      _placeholderPattern,
      (m) => Uri.encodeComponent(values[m[1]]!),
    );
    return Uri.parse('$prefix$filled${query == null ? '' : '?$query'}');
  }

  /// The URL of [operation] for this instance.
  Uri _uri(ProxyOperation operation, [Map<String, String> values = const {}]) =>
      _buildUri(_urlPrefix, _paths[operation]!, values: values);

  /// Headers sent on every request: `Authorization` (when there is a token),
  /// the client app headers, then [headers], then the result of
  /// [headersProvider]. Each layer replaces any earlier header with the same
  /// name (compared case-insensitively).
  static Future<Map<String, String>> _resolveHeaders({
    String? token,
    String? clientAppName,
    String? clientAppVersion,
    Map<String, String> headers = const {},
    BiometryHeadersProvider? headersProvider,
  }) async {
    final result = <String, String>{
      if (token != null) 'Authorization': 'Bearer $token',
      if (clientAppName != null && clientAppName.isNotEmpty)
        'X-Client-App': clientAppName,
      if (clientAppVersion != null && clientAppVersion.isNotEmpty)
        'X-Client-App-Version': clientAppVersion,
    };
    void apply(Map<String, String> layer) {
      layer.forEach((name, value) {
        result.removeWhere((k, _) => k.toLowerCase() == name.toLowerCase());
        result[name] = value;
      });
    }

    apply(headers);
    if (headersProvider != null) apply(await headersProvider());
    return result;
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

  /// The minimum number of digits accepted by [setChallenge].
  ///
  /// The voice engine's quality check needs at least 7 recognised words, so a
  /// shorter phrase can't be used for voice enrollment, and voice
  /// auto-enrollment skips it. We recommend issuing 8.
  static const int minChallengeDigits = 7;

  /// The maximum number of digits accepted by [setChallenge]. Longer phrases
  /// don't fit a sensible recording window.
  static const int maxChallengeDigits = 12;

  static final RegExp _challengePattern = RegExp(r'^[0-9]+$');

  /// Whether the current phrase came from [setChallenge], so [initialize]
  /// must not replace it.
  static bool _challengeSet = false;

  static const List<String> _digitWords = [
    'Zero', 'One', 'Two', 'Three', 'Four', //
    'Five', 'Six', 'Seven', 'Eight', 'Nine',
  ];

  static void _validateChallenge(String challenge) {
    if (!_challengePattern.hasMatch(challenge)) {
      throw ArgumentError.value(
        challenge,
        'challenge',
        'must contain only the digits 0-9, with no spaces or separators',
      );
    }
    if (challenge.length < minChallengeDigits ||
        challenge.length > maxChallengeDigits) {
      throw ArgumentError.value(
        challenge,
        'challenge',
        'must have $minChallengeDigits to $maxChallengeDigits digits '
            '(got ${challenge.length})',
      );
    }
  }

  /// Spells out a challenge from your backend as the words the user reads,
  /// e.g. `"48719352"` becomes `"Four Eight Seven One Nine Three Five Two"`.
  ///
  /// Needs no [Biometry] instance, so you can show the challenge before
  /// [initialize] has finished. Validates [challenge] like [setChallenge] and
  /// throws an [ArgumentError] for anything it would reject.
  static String challengeWords(String challenge) {
    _validateChallenge(challenge);
    return _toWords(challenge);
  }

  static String _toWords(String digits) => digits
      .split('')
      .map((d) => _digitWords[d.codeUnitAt(0) - 0x30])
      .join(' ');

  /// 7 distinct digits from 1-9, shuffled with a secure random source. The
  /// deprecated fallback when no challenge was set. 0 is left out because
  /// people say it in several ways ("zero", "oh"), which hurts voice matching.
  static String _generateDevicePhrase() {
    final digits = [1, 2, 3, 4, 5, 6, 7, 8, 9]..shuffle(Random.secure());
    return digits.take(7).join();
  }

  /// Link to the dev portal guide on backend-issued challenges.
  static const String _challengeDocsUrl =
      'https://developer.biometrysolutions.com/concepts/liveness-challenge/';

  /// Whether the device-generated challenge warning was already printed in
  /// this process.
  static bool _deviceChallengeWarned = false;

  /// Prints a one-time deprecation warning (once per process) when the SDK
  /// falls back to a phrase generated on the device.
  static void _warnDeviceGeneratedChallenge() {
    if (_deviceChallengeWarned) return;
    _deviceChallengeWarned = true;
    debugPrint(
      'Biometry: no liveness challenge was set, so the phrase was '
      'generated on the device. This is deprecated: device-generated '
      'challenges give no replay protection. Pass a challenge issued by '
      'your backend with Biometry.setChallenge(). See $_challengeDocsUrl',
    );
  }

  /// Lets tests see the one-time device-challenge warning again.
  @visibleForTesting
  static void debugResetDeviceChallengeWarning() {
    _deviceChallengeWarned = false;
  }

  /// The phrase as words, for calls that need the user to have spoken a
  /// challenge. Throws a [StateError] when there is none (for example after
  /// [clearChallenge]), instead of sending an empty phrase.
  static String _requirePhraseWords() {
    if (_phrase.isEmpty) {
      throw StateError(
        'No liveness challenge set: call '
        'Biometry.setChallenge() or Biometry.initialize() first.',
      );
    }
    return _toWords(_phrase);
  }

  /// Sets the liveness challenge issued by **your backend** as the phrase the
  /// user speaks.
  ///
  /// This is the recommended way to choose the phrase. Your backend generates
  /// the digits (we recommend 8 distinct digits from 1-9, from a
  /// cryptographically secure random source), stores them against the user's
  /// login attempt, expires them within 5 minutes, and uses them once. The app
  /// passes them here so the user sees and speaks exactly those digits.
  /// [phraseWords], [phraseAsIntList] and [phrase] then reflect [challenge]
  /// unchanged, and [livenessCheck], [faceVerify] and [voiceVerify] send it as
  /// `phrase`.
  ///
  /// The challenge stays set, including across [initialize] and across calls
  /// (one recording can go to [livenessCheck] and then [voiceVerify]), until
  /// you call [setChallenge] again or [clearChallenge]. Call [setChallenge]
  /// for every login attempt, and [clearChallenge] when abandoning one.
  ///
  /// [challenge] must contain only the ASCII digits `0`-`9` (no spaces or
  /// separators), between [minChallengeDigits] and [maxChallengeDigits] of
  /// them. Anything else throws an [ArgumentError] and leaves the current
  /// phrase unchanged; the SDK never silently replaces an invalid challenge
  /// with locally generated digits.
  ///
  /// Why: a phrase chosen on the device does not stop replays, because
  /// whoever controls the device can pair a pre-recorded video with the
  /// phrase it happens to say. Only a phrase your backend chose, and checks
  /// against its own stored copy, proves the video was recorded just now.
  /// For that check to hold, the liveness or verify call must use your
  /// backend's stored copy of the challenge, not a phrase that came back from
  /// the device. See the dev portal's "Liveness challenge" guide.
  static void setChallenge(String challenge) {
    _validateChallenge(challenge);
    _phrase = challenge;
    _challengeSet = true;
  }

  /// Forgets the challenge set with [setChallenge], e.g. when the user
  /// abandons a login attempt, so a stale challenge is never shown again.
  ///
  /// The current phrase is cleared, and the next [initialize] falls back to
  /// generating digits on the device (deprecated) unless you call
  /// [setChallenge] first. Until then, [phraseWords], [livenessCheck],
  /// [voiceVerify] and [enrolVoice] throw a [StateError] instead of using an
  /// empty phrase; [faceVerify] needs no challenge and still works.
  static void clearChallenge() {
    _phrase = '';
    _challengeSet = false;
  }

  /// Resets the internal phrase to a new random 7-digit sequence with unique
  /// digits (1-9), generated on the device, and forgets any challenge set
  /// with [setChallenge]. [initialize] uses the same logic when no challenge
  /// is set.
  ///
  /// Deprecated: a phrase generated on the device does not protect against
  /// replayed videos. Have your backend issue the challenge and pass it to
  /// [setChallenge] instead.
  @Deprecated(
    'Generate the challenge on your backend and pass it to '
    'Biometry.setChallenge(). Device-generated phrases do not stop replays.',
  )
  static void resetPhrase() {
    _phrase = _generateDevicePhrase();
    _challengeSet = false;
    _warnDeviceGeneratedChallenge();
  }

  /// Return the face path captured by docAuth
  String? get faceImagePath => _faceImagePath;

  /// Fetches a new session ID from the API.
  static Future<String> _fetchSessionId(
    Uri uri,
    Map<String, String> headers,
    http.Client client,
  ) async {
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
    final uri = _uri(ProxyOperation.endSession, {'session_id': sessionId});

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

  /// The phrase digits exactly as set, e.g. `"48719352"`.
  ///
  /// This is the challenge passed to [setChallenge] or, if none was set, the
  /// digits [initialize] generated on the device (deprecated).
  String get phrase => _phrase;

  /// Returns the phrase as a string of words. See also [challengeWords],
  /// which needs no instance.
  ///
  /// Throws a [StateError] when no phrase is set (after [clearChallenge]),
  /// so a scanner is never started with an empty phrase.
  String get phraseWords => _requirePhraseWords();

  /// Returns the phrase as a string of integers.
  String get phraseAsIntList {
    return _phrase.split('').join(', ');
  }

  /// Enrolls a face using the biometry service.
  ///
  /// Requires the user's authorization and storage consent; call
  /// [giveConsent] first, or this fails with 403.
  Future<http.Response> enrolFace() async {
    final faceImagePath = _requireFaceImage();

    final request =
        http.MultipartRequest('POST', _uri(ProxyOperation.enrollFace))
          ..fields['request'] = jsonEncode({'user_id': _userId})
          ..files.add(await _imagePart('face', faceImagePath));

    return _send(request, 'Face enrollment');
  }

  /// Enrolls voice using the biometry service.
  ///
  /// Requires the user's authorization and storage consent; call
  /// [giveConsent] first, or this fails with 403.
  Future<http.Response> enrolVoice({
    required File videoFile,
    String? vocabulary,
  }) async {
    final request =
        http.MultipartRequest('POST', _uri(ProxyOperation.enrollVoice))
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
        http.MultipartRequest('POST', _uri(ProxyOperation.checkDocument))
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
        http.MultipartRequest('POST', _uri(ProxyOperation.faceMatch))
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
    final request = http.MultipartRequest('POST', _uri(ProxyOperation.liveness))
      ..fields['request'] = jsonEncode({
        'user_id': _userId,
        'phrase': phraseWords,
        'session_id': sessionId,
        if (excludeServices != null) 'services': {'exclude': excludeServices},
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
        http.MultipartRequest('POST', _uri(ProxyOperation.faceVerify))
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            // Face verify needs no challenge, so an empty phrase is sent as is
            // rather than throwing like livenessCheck and voiceVerify.
            'phrase': _toWords(_phrase),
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
        http.MultipartRequest('POST', _uri(ProxyOperation.voiceVerify))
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
        http.MultipartRequest('POST', _uri(ProxyOperation.deepfakeCheck))
          ..fields['request'] = jsonEncode({
            'user_id': _userId,
            'session_id': sessionId,
          })
          ..files.add(await _videoPart('video', video));

    return _send(request, 'Deepfake check');
  }

  /// Records that the user has approved the custom consent template
  /// [consentId].
  ///
  /// This does not give the authorization and storage consent that
  /// [enrolFace] and [enrolVoice] require; use [giveConsent] for that. There
  /// is no way to withdraw a template approval.
  Future<http.Response> approveConsent({required String consentId}) async {
    final uri = _uri(ProxyOperation.approveConsent, {
      'consent_id': consentId,
      'user_id': _userId,
    });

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
    final uri = _uri(ProxyOperation.getConsentApprovals, {'user_id': _userId});

    final response = await _get(uri, 'Get consent approvals');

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

  /// Records that the user consents to Biometry processing ([authorization])
  /// and storing ([storage]) their biometric data. Both default to `true`.
  ///
  /// [enrolFace] and [enrolVoice] require both consents and fail with 403
  /// without them. Collect the user's agreement in your app first, then call
  /// this before enrolling. Giving a consent the user already gave is a no-op.
  ///
  /// This is not [approveConsent], which records a custom consent template
  /// and does not unlock enrollment.
  ///
  /// Returns the user's consent state after the change. Throws an
  /// [ArgumentError] if both are `false`, and a [BiometryApiException] if the
  /// API call fails.
  ///
  /// Direct mode only. In proxy mode (`baseUrl` set) this throws a
  /// [StateError] without sending a request: your backend records consent
  /// itself (the reference proxy has `POST /onboarding/consent`).
  Future<ConsentStatus> giveConsent({
    bool authorization = true,
    bool storage = true,
  }) async {
    _requireDirectMode('giveConsent');
    return _setConsents(true, authorization: authorization, storage: storage);
  }

  /// Withdraws the user's [authorization] and/or [storage] consent. Both
  /// default to `true` (withdraw both). Enrollment fails with 403 afterwards
  /// until [giveConsent] is called again. Withdrawing a consent the user never
  /// gave is a no-op.
  ///
  /// Returns the user's consent state after the change. Throws an
  /// [ArgumentError] if both are `false`, and a [BiometryApiException] if the
  /// API call fails.
  ///
  /// Direct mode only. In proxy mode (`baseUrl` set) this throws a
  /// [StateError] without sending a request; withdraw consent through your
  /// backend.
  Future<ConsentStatus> revokeConsent({
    bool authorization = true,
    bool storage = true,
  }) async {
    _requireDirectMode('revokeConsent');
    return _setConsents(false, authorization: authorization, storage: storage);
  }

  /// Retrieves whether the user has given authorization and storage consent.
  /// A user who never gave consent has both `false`.
  ///
  /// Direct mode only. In proxy mode (`baseUrl` set) this throws a
  /// [StateError] without sending a request; ask your backend instead.
  Future<ConsentStatus> getConsentStatus() async {
    _requireDirectMode('getConsentStatus');
    final response = await _get(_consentsUri, 'Get consent status');
    return _parseConsentStatus(response);
  }

  /// The direct-mode consents URL,
  /// `https://api.biometrysolutions.com/api-gateway/v2/users/{user_id}/consents`.
  Uri get _consentsUri =>
      _buildUri(_urlPrefix, _consentsPath, values: {'user_id': _userId});

  /// Throws a [StateError] in proxy mode. The reference proxy does not
  /// forward the SDK's consent calls, so consent goes through your backend.
  void _requireDirectMode(String method) {
    if (_proxyMode) {
      throw StateError(
        '$method is not available in proxy mode: your backend '
        'records consent (the reference proxy has POST /onboarding/consent)',
      );
    }
  }

  /// Sends `PUT /users/{user_id}/consents` setting each selected consent to
  /// [given].
  Future<ConsentStatus> _setConsents(
    bool given, {
    required bool authorization,
    required bool storage,
  }) async {
    if (!authorization && !storage) {
      throw ArgumentError(
        'At least one of authorization or storage must be true',
      );
    }
    final request = http.Request('PUT', _consentsUri)
      ..headers['Content-Type'] = 'application/json'
      ..body = jsonEncode({
        if (authorization) 'authorization': given,
        if (storage) 'storage': given,
      });
    final response = await _send(
      request,
      given ? 'Give consent' : 'Revoke consent',
    );
    return _parseConsentStatus(response);
  }

  ConsentStatus _parseConsentStatus(http.Response response) {
    final json = jsonDecode(response.body);
    final data = json is Map<String, dynamic> ? json['data'] : null;
    if (data is! Map<String, dynamic>) {
      throw BiometryApiException(
        'Unexpected consent response format',
        statusCode: response.statusCode,
        body: response.body,
      );
    }
    return ConsentStatus.fromJson(data);
  }

  /// Sends [request] with the headers from [_addHeaders], and returns the
  /// buffered response. Throws a [BiometryApiException] labelled with
  /// [operation] on a non-2xx status.
  Future<http.Response> _send(
    http.BaseRequest request,
    String operation,
  ) async {
    await _addHeaders(request);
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

  /// Sends a GET to [uri] with the headers from [_addHeaders]. Throws a
  /// [BiometryApiException] labelled with [operation] on a non-2xx status.
  Future<http.Response> _get(Uri uri, String operation) async {
    final response = await _client.get(uri, headers: await _requestHeaders());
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

  Future<Map<String, String>> _requestHeaders() => _resolveHeaders(
    token: _token,
    clientAppName: _clientAppName,
    clientAppVersion: _clientAppVersion,
    headers: _headers,
    headersProvider: _headersProvider,
  );

  /// Adds `Authorization` (when there is a token), the client app headers and
  /// the custom headers from [initialize] to [request].
  Future<void> _addHeaders(http.BaseRequest request) async {
    request.headers.addAll(await _requestHeaders());
  }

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

/// The user's authorization and storage consent, as returned by
/// [Biometry.getConsentStatus], [Biometry.giveConsent] and
/// [Biometry.revokeConsent]. Enrollment requires both.
class ConsentStatus {
  /// The user the consent belongs to.
  final String userId;

  /// Whether the user consents to Biometry processing their biometric data.
  final bool authorization;

  /// Whether the user consents to Biometry storing their biometric data for
  /// later verification.
  final bool storage;

  /// Creates a consent state with the given fields.
  const ConsentStatus({
    required this.userId,
    required this.authorization,
    required this.storage,
  });

  /// Whether both consents enrollment requires are given.
  bool get canEnrol => authorization && storage;

  /// Parses [ConsentStatus] from the API JSON shape.
  factory ConsentStatus.fromJson(Map<String, dynamic> json) => ConsentStatus(
    userId: json['user_id'] as String,
    authorization: json['authorization'] as bool,
    storage: json['storage'] as bool,
  );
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
