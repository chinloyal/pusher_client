// Whether [error] is a platform network error (no response from the server).
//
// `dart:io` exception types are only checked on platforms that have
// `dart:io`, so the core library never imports it and stays web and WASM
// compatible.
export 'network_errors_stub.dart' if (dart.library.io) 'network_errors_io.dart';
