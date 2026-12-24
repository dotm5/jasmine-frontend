import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

const _columns = {
  'jm_code': '编号',
  'title': '标题',
  'author': '作者',
  'description': '简介',
  'category_title': '分类',
  'category_sub_title': '子分类',
  'update_at': '更新时间',
  'addtime': '添加时间',
};

/// Write the export locally. The independent JNI backend already exposes
/// paged favorites, so no additional bridge service or upload is necessary.
Future<String> writeFavoritesXlsx(
  String dir,
  List<Map<String, dynamic>> rows,
) => Isolate.run(() async {
  final archive = Archive();
  void part(String name, String body) {
    archive.addFile(ArchiveFile.bytes(name, utf8.encode(body)));
  }

  const sheetNs = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
  const relNs = 'http://schemas.openxmlformats.org/package/2006/relationships';
  const officeNs =
      'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
  part('[Content_Types].xml', '''
<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
  <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
  <Default Extension="xml" ContentType="application/xml"/>
  <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
  <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
</Types>''');
  part('_rels/.rels', '''
<Relationships xmlns="$relNs">
  <Relationship Id="rId1" Type="$officeNs/officeDocument" Target="xl/workbook.xml"/>
</Relationships>''');
  part('xl/workbook.xml', '''
<workbook xmlns="$sheetNs" xmlns:r="$officeNs">
  <sheets><sheet name="收藏夹" sheetId="1" r:id="rId1"/></sheets>
</workbook>''');
  part('xl/_rels/workbook.xml.rels', '''
<Relationships xmlns="$relNs">
  <Relationship Id="rId1" Type="$officeNs/worksheet" Target="worksheets/sheet1.xml"/>
</Relationships>''');

  final sheet = StringBuffer('<worksheet xmlns="$sheetNs"><cols>');
  const widths = [16, 46, 24, 55, 16, 16, 22, 22];
  for (int i = 0; i < widths.length; i++) {
    final col = i + 1;
    sheet.write(
      '<col min="$col" max="$col" width="${widths[i]}" customWidth="1"/>',
    );
  }
  sheet.write('</cols><sheetData>');
  final controls = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]');
  void addRow(int rowNumber, Iterable<Object?> values) {
    sheet.write('<row r="$rowNumber">');
    var column = 65;
    for (final value in values) {
      final ref = '${String.fromCharCode(column++)}$rowNumber';
      final text = (value?.toString() ?? '').replaceAll(controls, '');
      // Inline strings keep comic titles literal, including leading "=".
      final escaped = XmlText(text).toXmlString();
      sheet.write(
        '<c r="$ref" t="inlineStr"><is><t xml:space="preserve">$escaped</t></is></c>',
      );
    }
    sheet.write('</row>');
  }

  addRow(1, _columns.values);
  for (var i = 0; i < rows.length; i++) {
    addRow(i + 2, _columns.keys.map((key) => rows[i][key]));
  }
  sheet.write('</sheetData></worksheet>');
  part('xl/worksheets/sheet1.xml', sheet.toString());
  final bytes = ZipEncoder().encodeBytes(archive);
  final file = File(
    '$dir/favorites-${DateTime.now().microsecondsSinceEpoch}.xlsx',
  );
  await file.create(exclusive: true);
  try {
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  } catch (_) {
    await file.delete();
    rethrow;
  }
});
