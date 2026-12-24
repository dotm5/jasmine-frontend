import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jasmine/basic/favorites_xlsx.dart';
import 'package:xml/xml.dart';

void main() {
  test(
    'favorite export preserves text and produces linked workbook parts',
    () async {
      final folder = await Directory.systemTemp.createTemp('jasmine-xlsx-');
      addTearDown(() => folder.delete(recursive: true));
      const title = '=A1 & <测试> 📖';
      final output = await writeFavoritesXlsx(folder.path, [
        {'jm_code': 'JM42', 'title': title, 'author': '作者\x00'},
      ]);
      final book = ZipDecoder().decodeBytes(
        await File(output).readAsBytes(),
        verify: true,
      );
      XmlDocument read(String path) =>
          XmlDocument.parse(utf8.decode(book.findFile(path)!.content));
      expect(
        read(
          '_rels/.rels',
        ).findAllElements('Relationship').single.getAttribute('Target'),
        'xl/workbook.xml',
      );
      expect(
        read(
          'xl/workbook.xml',
        ).findAllElements('sheet').single.getAttribute('name'),
        '收藏夹',
      );
      expect(
        read(
          'xl/_rels/workbook.xml.rels',
        ).findAllElements('Relationship').single.getAttribute('Target'),
        'worksheets/sheet1.xml',
      );
      final sheet = read('xl/worksheets/sheet1.xml');
      expect(sheet.findAllElements('row'), hasLength(2));
      expect(sheet.findAllElements('f'), isEmpty);
      expect(
        sheet
            .findAllElements('t')
            .skip(8)
            .take(3)
            .map((cell) => cell.innerText),
        ['JM42', title, '作者'],
      );
    },
  );
}
