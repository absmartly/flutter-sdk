import 'package:absmartly_dart/src/http_client.dart';

class TestResponse implements Response {
  TestResponse(
      {required this.statusCode,
      required this.statusMessage,
      required this.contentType,
      required this.content});

  final int statusCode;
  final String statusMessage;
  final String contentType;
  final List<int> content;

  @override
  int getStatusCode() => statusCode;
  @override
  String getStatusMessage() => statusMessage;
  @override
  String getContentType() => contentType;
  @override
  List<int> getContent() => content;
}
