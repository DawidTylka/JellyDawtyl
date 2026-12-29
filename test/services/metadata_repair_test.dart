import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jellydawtyl/services/download_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const missing = '3616a9d164b1e8123355545f440b9910';
  const damaged = 'a71d0479674855fd0d1af5a7b12da704';
  const healthy = '8279c1866a563214f11969950256b761';

  test('downloads without a readable description get it back', () async {
    HttpOverrides.global = null; // the test binding blocks real requests
    final asked = <String>[];
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) {
      final parts = request.uri.pathSegments;
      final response = request.response;
      if (parts.length == 2 && parts.first == 'Items') {
        asked.add(parts.last);
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'Id': parts.last,
            'Name': 'Tytuł',
            'Type': 'Episode',
            'SeriesId': 'series',
          }),
        );
      } else {
        response.statusCode = 404;
      }
      response.close();
    });
    final dir = await Directory.systemTemp.createTemp('jd_repair');
    addTearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });
    FlutterSecureStorage.setMockInitialValues({
      'setting_download_path': dir.path,
    });
    final folder = Directory('${dir.path}/JellyDawtyl/Show');
    await folder.create(recursive: true);
    File video(String id) =>
        File('${folder.path}/Show_S001E007_${id}_720p.mp4');
    for (final id in [missing, damaged, healthy]) {
      await video(id).writeAsString('x');
    }
    await File('${video(damaged).path}.json').writeAsString('{"Id": "a7');
    await File('${video(healthy).path}.json').writeAsString('{"Name":"Mój"}');

    await DownloadService().repairMissingMetadata({
      'baseUrl': 'http://127.0.0.1:${server.port}',
      'token': 't',
      'userId': 'u',
    });

    Future<Map<String, dynamic>> sidecar(String id) async =>
        jsonDecode(await File('${video(id).path}.json').readAsString())
            as Map<String, dynamic>;
    expect((await sidecar(missing))['Name'], 'Tytuł');
    expect((await sidecar(damaged))['Name'], 'Tytuł');
    expect(await sidecar(healthy), {'Name': 'Mój'});
    expect(asked, isNot(contains(healthy)));
    expect(File('${folder.path}/series.json').existsSync(), isTrue);
  });
}
