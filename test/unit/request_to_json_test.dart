import 'package:openapi_retrofit_generator/openapi_retrofit_generator.dart';
import 'package:openapi_retrofit_generator/src/generator/templates/dart_freezed_dto_template.dart';
import 'package:openapi_retrofit_generator/src/generator/utils/partial_update_classes.dart';
import 'package:test/test.dart';

/// A presence-tracked request holds its value fields as `Optional<T>`, which
/// json_serializable skips (`includeToJson: false`). Its generated `toJson()` used to
/// be the serializer's output alone, so a retrofit client sent `{}` for a rename. The
/// class's `toJson()` now adds the presence patch to the operation fields.
///
/// Freezed's concrete class *implements* the abstract one, so a `toJson()` written in the
/// abstract class is dead code unless freezed is told not to write its own
/// (`@Freezed(toJson: false)`) and the concrete class extends it (`const X._();`).
void main() {
  const spec = r'''
{
  "openapi": "3.1.0",
  "info": {"title": "t", "version": "1"},
  "paths": {},
  "components": {
    "schemas": {
      "UpdateChannelRequest": {
        "x-partial-update": true,
        "type": "object",
        "properties": {
          "id": {"type": "string"},
          "name": {"type": "string"},
          "invites": {"type": "array", "items": {"type": "string"}}
        }
      },
      "ChannelRef": {
        "type": "object",
        "required": ["id"],
        "properties": {"id": {"type": "string"}}
      },
      "UpdateTypedRequest": {
        "x-partial-update": true,
        "type": "object",
        "properties": {
          "kind": {"type": "string", "default": "typed"},
          "name": {"type": "string"}
        }
      },
      "UpdateOnlyOperationsRequest": {
        "x-partial-update": true,
        "type": "object",
        "properties": {}
      }
    }
  }
}
''';

  String generate(String name) {
    final classes = OpenApiParser(
      ParserConfig(spec, isJson: true),
    ).parseDataClasses();
    return dartFreezedDtoTemplate(
      classes.firstWhere((c) => c.name == name) as UniversalComponentClass,
      includeIfNull: false,
      customMetadataImportPath: 'package:novus_models/novus_models.dart',
      partialUpdateClasses: resolvePartialUpdateClasses(classes),
    ).replaceAll(RegExp(r'\s+'), ' ');
  }

  test('a presence-tracked request writes the presence patch', () {
    expect(
      generate('UpdateChannelRequest'),
      contains('Map<String, dynamic> toJson() => { ...toNestedPatch(), };'),
    );
  });

  test('its plain fields are written first, a defaulted one as it is', () {
    expect(
      generate('UpdateTypedRequest'),
      contains(
        'Map<String, dynamic> toJson() => { '
        "'kind': this.kind, "
        '...toNestedPatch(), };',
      ),
    );
  });

  test('freezed is told to leave toJson to the class, which extends it', () {
    final output = generate('UpdateChannelRequest');

    expect(output, contains('@Freezed(toJson: false)'));
    expect(output, contains('const UpdateChannelRequest._();'));
  });

  test('an ordinary class is serialised by json_serializable alone', () {
    final output = generate('ChannelRef');

    expect(
      output,
      contains(
        'Map<String, dynamic> toJson() => '
        '_\$ChannelRefToJson(this as _ChannelRef);',
      ),
    );
    expect(output, isNot(contains('toNestedPatch')));
    expect(output, contains('@Freezed()'));
    expect(output, isNot(contains('const ChannelRef._();')));
  });

  test('a request with no value fields keeps the serializer output', () {
    expect(
      generate('UpdateOnlyOperationsRequest'),
      isNot(contains('...toNestedPatch()')),
    );
  });
}
