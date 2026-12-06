import 'package:openapi_retrofit_generator/openapi_retrofit_generator.dart';
import 'package:openapi_retrofit_generator/src/config/custom_metadata_config.dart';
import 'package:openapi_retrofit_generator/src/generator/templates/dart_freezed_dto_template.dart';
import 'package:openapi_retrofit_generator/src/generator/utils/partial_update_classes.dart';
import 'package:test/test.dart';

/// `encryptedFields`: the JSON keys of the fields the backend tagged `encrypted`
/// (`(novus.options.v1.encrypted) = true`), emitted beside `immutableFields` under
/// the same gate. The tag declares that the user-data scheme is to encrypt a field;
/// it encrypts nothing, so the const is metadata a consumer reads and no more.
void main() {
  const spec = r'''
{
  "openapi": "3.1.0",
  "info": {"title": "t", "version": "1"},
  "paths": {},
  "components": {
    "schemas": {
      "Tagged": {
        "type": "object",
        "properties": {
          "id": {
            "type": "string",
            "value_source": "VALUE_SOURCE_SYSTEM_GENERATED",
            "immutable": true
          },
          "original_md5_hash": {
            "type": "string",
            "value_source": "VALUE_SOURCE_CLIENT_PROVIDED",
            "encrypted": true
          },
          "also_tagged": {
            "type": "string",
            "value_source": "VALUE_SOURCE_CLIENT_PROVIDED",
            "encrypted": true,
            "immutable": true
          },
          "plain": {
            "type": "string",
            "value_source": "VALUE_SOURCE_CLIENT_PROVIDED"
          }
        }
      },
      "Untagged": {
        "type": "object",
        "properties": {
          "title": {
            "type": "string",
            "value_source": "VALUE_SOURCE_CLIENT_PROVIDED"
          }
        }
      },
      "NotEncrypted": {
        "type": "object",
        "properties": {
          "title": {
            "type": "string",
            "value_source": "VALUE_SOURCE_CLIENT_PROVIDED",
            "encrypted": false
          }
        }
      },
      "Partial": {
        "type": "object",
        "properties": {
          "secret": {"type": "string", "encrypted": true},
          "title": {"type": "string", "value_source": "VALUE_SOURCE_CLIENT_PROVIDED"}
        }
      }
    }
  }
}
''';

  /// Mirrors the novus config (`dart/apps/novus_app/openapi_generator.yaml`).
  const customMetadata = CustomMetadataConfig(
    enabled: true,
    fields: [
      CustomMetadataField(
        name: 'value_source',
        annotation: '@valueSource',
        annotationTemplate: "@ValueSource('{value}')",
      ),
      CustomMetadataField(name: 'immutable', annotation: '@dbImmutable'),
      CustomMetadataField(name: 'encrypted', annotation: '@dbEncrypted'),
    ],
  );

  late Map<String, String> generated;

  setUpAll(() {
    final classes = OpenApiParser(
      ParserConfig(spec, isJson: true, customMetadata: customMetadata),
    ).parseDataClasses().cast<UniversalComponentClass>().toList();
    generated = {
      for (final name in ['Tagged', 'Untagged', 'NotEncrypted', 'Partial'])
        name: dartFreezedDtoTemplate(
          classes.firstWhere((c) => c.name == name),
          includeIfNull: false,
          customMetadataImportPath: 'package:novus_models/novus_models.dart',
          partialUpdateClasses: resolvePartialUpdateClasses(classes),
          customMetadata: customMetadata,
        ),
    };
  });

  test('lists the tagged fields by their JSON keys, sorted', () {
    expect(
      generated['Tagged'],
      contains(
        'static const Set<String> encryptedFields = '
        '{alsoTaggedKey, originalMd5HashKey};',
      ),
    );
  });

  test('is emitted even when no field is tagged', () {
    expect(
      generated['Untagged'],
      contains('static const Set<String> encryptedFields = {};'),
      reason: '"this model has no encrypted field" is itself a fact',
    );
  });

  test('respects the == true guard (encrypted: false is not tagged)', () {
    expect(
      generated['NotEncrypted'],
      contains('static const Set<String> encryptedFields = {};'),
    );
  });

  test('is orthogonal to immutable: a field can be in both sets', () {
    final g = generated['Tagged']!;
    expect(
      g,
      contains(
        'static const Set<String> immutableFields = {alsoTaggedKey, idKey};',
      ),
    );
    expect(g, contains('{alsoTaggedKey, originalMd5HashKey};'));
  });

  test('is emitted only under the same gate as immutableFields', () {
    expect(
      generated['Partial'],
      isNot(contains('encryptedFields')),
      reason:
          'a model without a complete value_source partition under-reports; '
          'none is better than a wrong one',
    );
  });

  test('is annotated per field, as every custom-metadata field is', () {
    expect(generated['Tagged'], contains('@dbEncrypted'));
  });
}
