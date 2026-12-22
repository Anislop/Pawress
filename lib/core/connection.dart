import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// An HTTP client that keeps idle connections for a minute instead of
/// Dart's 15 seconds. Opening one costs about three round trips before a
/// request can even be sent, which reading a post or two between requests
/// otherwise pays every time.
http.Client keepAliveClient() =>
    IOClient(HttpClient()..idleTimeout = const Duration(seconds: 60));
