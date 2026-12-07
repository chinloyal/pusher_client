/// Web: there are no `dart:io` network exceptions; `package:http` reports
/// failures as `ClientException`, which the caller checks itself.
bool isIoNetworkError(Object error) => false;
