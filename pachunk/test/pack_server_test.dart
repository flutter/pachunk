import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:pachunk/server/pack_server.dart';

void main() {
  group('PackServer HTTP Delivery & Range Requests Unit Tests', () {
    late Directory tempDir;
    late PackServer server;
    late HttpClient httpClient;
    late File testFile;
    late Uint8List testData;

    setUp(() async {
      tempDir = Directory.systemTemp.createTempSync('pack_server_test_');
      testData = Uint8List.fromList(
        List.generate(1000, (i) => (i * 7 + 3) & 0xFF),
      );
      testFile = File(p.join(tempDir.path, 'packs', 'test.pack'))
        ..parent.createSync(recursive: true);
      testFile.writeAsBytesSync(testData);

      server = await PackServer.startServer(rootDir: tempDir, port: 0);
      httpClient = HttpClient();
    });

    tearDown(() async {
      httpClient.close(force: true);
      await server.stop();
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'Health and status endpoint returns 200 JSON without rootDir leak',
      () async {
        final req = await httpClient.getUrl(
          server.url.replace(path: '/status'),
        );
        final res = await req.close();
        expect(res.statusCode, equals(HttpStatus.ok));
        final body = await utf8.decoder.bind(res).join();
        final json = jsonDecode(body) as Map<String, dynamic>;
        expect(json['status'], equals('ok'));
        expect(json['port'], equals(server.port));
        expect(json.containsKey('rootDir'), isFalse);
        expect(json['requestsServed'], isA<int>());
        expect(json['bytesServed'], isA<int>());
        expect(json['rangeRequestsServed'], isA<int>());
      },
    );

    test('Rejects symlink escape outside rootDir with 404', () async {
      final outsideDir = Directory.systemTemp.createTempSync('outside_secret_');
      addTearDown(() {
        if (outsideDir.existsSync()) outsideDir.deleteSync(recursive: true);
      });
      final secretFile = File(p.join(outsideDir.path, 'secret.pack'))
        ..writeAsStringSync('top-secret');
      final link = Link(p.join(tempDir.path, 'packs', 'escape.pack'));
      link.createSync(secretFile.path);

      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/escape.pack'),
      );
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, equals(HttpStatus.notFound));
    });

    test(
      'Ignores unknown Range unit (non-bytes=) and serves 200 OK per RFC 9110',
      () async {
        final req = await httpClient.getUrl(
          server.url.replace(path: '/packs/test.pack'),
        );
        req.headers.set(HttpHeaders.rangeHeader, 'items=0-5');
        final res = await req.close();
        final bb = BytesBuilder();
        await for (final chunk in res) {
          bb.add(chunk);
        }
        expect(res.statusCode, equals(HttpStatus.ok));
        expect(bb.toBytes(), equals(testData));
      },
    );

    test(
      'Rejects non-digit signed range offsets (bytes=+2-10) with 416',
      () async {
        final req = await httpClient.getUrl(
          server.url.replace(path: '/packs/test.pack'),
        );
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=+2-10');
        final res = await req.close();
        await res.drain<void>();
        expect(res.statusCode, equals(HttpStatus.requestedRangeNotSatisfiable));
      },
    );

    test('Suffix range on empty file returns 416', () async {
      File(p.join(tempDir.path, 'packs', 'empty.pack'))
          .writeAsBytesSync(const []);
      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/empty.pack'),
      );
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=-5');
      final res = await req.close();
      await res.drain<void>();
      expect(res.statusCode, equals(HttpStatus.requestedRangeNotSatisfiable));
    });

    test('Multi-range request filters out-of-bounds range when at least one range is satisfiable', () async {
      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-9, 5000-6000');
      final res = await req.close();
      final bb = BytesBuilder();
      await for (final chunk in res) {
        bb.add(chunk);
      }
      expect(res.statusCode, equals(HttpStatus.partialContent));
      expect(bb.toBytes(), equals(testData.sublist(0, 10)));
    });

    test('Rejects multi-range amplification (> kMaxMultiRanges or > 2x fileLength) with 416', () async {
      final tooManyRanges = List.generate(70, (i) => '$i-$i').join(',');
      final req1 = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      req1.headers.set(HttpHeaders.rangeHeader, 'bytes=$tooManyRanges');
      final res1 = await req1.close();
      await res1.drain<void>();
      expect(res1.statusCode, equals(HttpStatus.requestedRangeNotSatisfiable));

      final amplifiedRanges = 'bytes=0-999,0-999,0-999';
      final req2 = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      req2.headers.set(HttpHeaders.rangeHeader, amplifiedRanges);
      final res2 = await req2.close();
      await res2.drain<void>();
      expect(res2.statusCode, equals(HttpStatus.requestedRangeNotSatisfiable));
    });

    test('Full GET returns 200 OK and complete file payload', () async {
      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      final res = await req.close();
      expect(res.statusCode, equals(HttpStatus.ok));
      expect(
        res.headers.value(HttpHeaders.acceptRangesHeader),
        equals('bytes'),
      );
      expect(res.headers.contentLength, equals(1000));

      final bb = BytesBuilder();
      await for (final chunk in res) {
        bb.add(chunk);
      }
      expect(bb.toBytes(), equals(testData));
    });

    test('HEAD request returns headers without body', () async {
      final req = await httpClient.headUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      final res = await req.close();
      expect(res.statusCode, equals(HttpStatus.ok));
      expect(res.headers.contentLength, equals(1000));
      expect(
        res.headers.value(HttpHeaders.acceptRangesHeader),
        equals('bytes'),
      );

      final bb = BytesBuilder();
      await for (final chunk in res) {
        bb.add(chunk);
      }
      expect(bb.isEmpty, isTrue);
    });

    test(
      'Single Range request (bytes=100-199) returns 206 Partial Content',
      () async {
        final req = await httpClient.getUrl(
          server.url.replace(path: '/packs/test.pack'),
        );
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=100-199');
        final res = await req.close();

        expect(res.statusCode, equals(HttpStatus.partialContent));
        expect(
          res.headers.value(HttpHeaders.contentRangeHeader),
          equals('bytes 100-199/1000'),
        );
        expect(res.headers.contentLength, equals(100));

        final bb = BytesBuilder();
        await for (final chunk in res) {
          bb.add(chunk);
        }
        final bytes = bb.toBytes();
        expect(bytes.length, equals(100));
        expect(bytes, equals(testData.sublist(100, 200)));
      },
    );

    test(
      'Prefix Range request (bytes=900-) returns bytes to end of file',
      () async {
        final req = await httpClient.getUrl(
          server.url.replace(path: '/packs/test.pack'),
        );
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=900-');
        final res = await req.close();

        expect(res.statusCode, equals(HttpStatus.partialContent));
        expect(
          res.headers.value(HttpHeaders.contentRangeHeader),
          equals('bytes 900-999/1000'),
        );
        expect(res.headers.contentLength, equals(100));

        final bb = BytesBuilder();
        await for (final chunk in res) {
          bb.add(chunk);
        }
        expect(bb.toBytes(), equals(testData.sublist(900, 1000)));
      },
    );

    test('Suffix Range request (bytes=-50) returns last 50 bytes', () async {
      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=-50');
      final res = await req.close();

      expect(res.statusCode, equals(HttpStatus.partialContent));
      expect(
        res.headers.value(HttpHeaders.contentRangeHeader),
        equals('bytes 950-999/1000'),
      );
      expect(res.headers.contentLength, equals(50));

      final bb = BytesBuilder();
      await for (final chunk in res) {
        bb.add(chunk);
      }
      expect(bb.toBytes(), equals(testData.sublist(950, 1000)));
    });

    test('Invalid Range returns 416 Requested Range Not Satisfiable', () async {
      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=2000-3000');
      final res = await req.close();

      expect(res.statusCode, equals(HttpStatus.requestedRangeNotSatisfiable));
      expect(
        res.headers.value(HttpHeaders.contentRangeHeader),
        equals('bytes */1000'),
      );
    });

    test('Multi-Range request returns 206 with multipart/byteranges', () async {
      final req = await httpClient.getUrl(
        server.url.replace(path: '/packs/test.pack'),
      );
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-9, 50-59');
      final res = await req.close();

      expect(res.statusCode, equals(HttpStatus.partialContent));
      expect(res.headers.contentType?.mimeType, equals('multipart/byteranges'));

      final bb = BytesBuilder();
      await for (final chunk in res) {
        bb.add(chunk);
      }
      final raw = bb.toBytes();
      expect(raw, isNotEmpty);
      final rawString = utf8.decode(raw, allowMalformed: true);
      expect(rawString, contains('Content-Range: bytes 0-9/1000'));
      expect(rawString, contains('Content-Range: bytes 50-59/1000'));
    });

    test('Non-existent file returns 404 Not Found', () async {
      final req = await httpClient.getUrl(
        server.url.replace(path: '/non_existent.pack'),
      );
      final res = await req.close();
      expect(res.statusCode, equals(HttpStatus.notFound));
    });
  });
}
