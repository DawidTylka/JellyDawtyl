import 'package:flutter_test/flutter_test.dart';
import 'package:jellydawtyl/utils/download_file_name.dart';

void main() {
  const id = '3616a9d164b1e8123355545f440b9910';

  test('an episode is described by its file name', () {
    const path = '/d/Awatar/Awatar_Siedem_S001E007_${id}_720p.mp4';
    expect(metadataFromFileName(path), {
      'Id': id,
      'Type': 'Episode',
      'ParentIndexNumber': 1,
      'IndexNumber': 7,
    });
    expect(titleFromFileName(path), 'Awatar Siedem');
  });

  test('S000E000 means that the numbers were unknown', () {
    const path =
        r'C:\d\Awatar_S000E000_'
        '${id}_original.mp4';
    expect(metadataFromFileName(path), {'Id': id, 'Type': 'Episode'});
    expect(titleFromFileName(path), 'Awatar');
  });

  test('a special keeps its season 0', () {
    expect(
      metadataFromFileName('A_S000E002_${id}_720p.mp4')['ParentIndexNumber'],
      0,
    );
  });

  test('films and files of old versions', () {
    expect(metadataFromFileName('Film_${id}_720p.mp4'), {'Id': id});
    expect(titleFromFileName('Film_${id}_720p.mp4'), 'Film');
    expect(itemIdFromFileName('Show_S001E002_720p.mp4'), isNull);
    expect(titleFromFileName('Stary_film.mp4'), 'Stary film');
  });
}
