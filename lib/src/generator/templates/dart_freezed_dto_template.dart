import 'package:collection/collection.dart';
import 'package:openapi_retrofit_generator/src/config/custom_metadata_config.dart';
import 'package:openapi_retrofit_generator/src/generator/exception/generator_exception.dart';
import 'package:openapi_retrofit_generator/src/generator/generator/union_family_resolver.dart';
import 'package:openapi_retrofit_generator/src/parser/model/normalized_identifier.dart';
import 'package:openapi_retrofit_generator/src/parser/openapi_parser_core.dart';
import 'package:openapi_retrofit_generator/src/utils/base_utils.dart';
import 'package:openapi_retrofit_generator/src/utils/type_utils.dart';

/// Provides template for generating dart DTO using freezed
String dartFreezedDtoTemplate(
  UniversalComponentClass dataClass, {
  required bool includeIfNull,
  required String? customMetadataImportPath,
  required Set<String> partialUpdateClasses,
  bool generateValidator = false,
  String? fallbackUnion,
  CustomMetadataConfig customMetadata = const CustomMetadataConfig(),
  bool generateMergeMethod = true,
  Map<String, String>? classFileOverrides,
  String? compositeIdFunction,
}) {
  final className = dataClass.name.toPascal;
  final discriminator = dataClass.discriminator;
  final isUndiscriminatedUnion =
      dataClass.undiscriminatedUnionVariants?.isNotEmpty ?? false;
  final isUnion = discriminator != null || isUndiscriminatedUnion;
  final base64Types = _getBase64FieldTypes(
    dataClass.parameters,
    discriminator: dataClass.discriminator,
  );
  final needsBase64Converter =
      base64Types.hasScalar ||
      base64Types.hasNullable ||
      base64Types.hasList ||
      base64Types.hasListNullable;
  final base64ConverterClass = needsBase64Converter
      ? '\n${_base64ConverterClass(hasScalar: base64Types.hasScalar, hasNullable: base64Types.hasNullable, hasList: base64Types.hasList, hasListNullable: base64Types.hasListNullable)}'
      : '';
  final dartCoreImports = _getDartCoreImports(
    dataClass.parameters,
    discriminator: dataClass.discriminator,
  );

  // For undiscriminated unions, use simple JSON wrapper pattern (no Freezed)
  if (isUndiscriminatedUnion) {
    final variantClasses = _generateUndiscriminatedVariantClasses(
      className,
      dataClass.undiscriminatedUnionVariants!,
      includeIfNull,
    );

    return '''
import 'package:json_annotation/json_annotation.dart';
$dartCoreImports${dartImports(imports: _filterUnionImportsForFreezed(dataClass), fileOverrides: classFileOverrides)}
part '${dataClass.name.toSnake}.g.dart';

${descriptionComment(dataClass.description)}class $className {
${_undiscriminatedUnionBody(className, dataClass.undiscriminatedUnionVariants!)}
}
$variantClasses$base64ConverterClass''';
  }

  // Check if we need to import custom metadata annotations
  // For discriminated unions, also check variant parameters
  // Every parameter whose annotations land in THIS file — the class's own plus,
  // for a discriminated union, each variant's. The `show` list is computed from
  // exactly this set, so it can never name a symbol the file does not use.
  final annotatedParameters = <UniversalType>{
    ...dataClass.parameters,
    if (discriminator != null)
      for (final variantParams in discriminator.refProperties.values)
        ...variantParams,
  };

  final makeIdSymbol = _makeIdImportSymbol(dataClass, compositeIdFunction);
  final customMetadataImport =
      (customMetadata.isActive &&
              annotatedParameters.any((p) => p.customMetadata.isNotEmpty)) ||
          makeIdSymbol != null
      ? _customMetadataImportDirective(
          customMetadata,
          customMetadataImportPath,
          annotatedParameters,
          extraSymbols: {if (makeIdSymbol != null) makeIdSymbol},
        )
      : '';

  // Generate merge method as an extension for regular classes (not unions) when enabled.
  // Must be an extension (not a class method) because Freezed 3.x generates the
  // concrete implementation class (_ClassName) using "implements" rather than "extends",
  // so any method added to the abstract class body would need to be re-implemented
  // in the generated class, which we cannot modify.
  // Partial-update requests (schemas marked `"x-partial-update": true`) get
  // presence-tracking Optional<T> on their value fields — the client
  // mass-assignment boundary. See [resolvePartialUpdateClasses].
  final wrapOptional = !isUnion && partialUpdateClasses.contains(className);
  final carriesPresence =
      wrapOptional && dataClass.parameters.any(_isWrappableOptionalField);
  final optionalImport = wrapOptional
      ? _optionalImportDirective(customMetadataImportPath)
      : '';

  final mergeExtension = (generateMergeMethod && !isUnion)
      ? _generateMergeExtension(
          className,
          dataClass.parameters,
          wrapOptional: wrapOptional,
        )
      : '';
  final patchExtension = wrapOptional
      ? _generateToPatchExtension(
          className,
          dataClass.parameters,
          partialUpdateClasses: partialUpdateClasses,
        )
      : '';

  return '''
import 'package:freezed_annotation/freezed_annotation.dart';
$dartCoreImports$customMetadataImport$optionalImport${dartImports(imports: _filterUnionImportsForFreezed(dataClass), fileOverrides: classFileOverrides)}
part '${dataClass.name.toSnake}.freezed.dart';
part '${dataClass.name.toSnake}.g.dart';

${descriptionComment(dataClass.description)}@Freezed(${[if (discriminator != null) "unionKey: '${discriminator.propertyName}'", if (discriminator != null && fallbackUnion != null && fallbackUnion.isNotEmpty) "fallbackUnion: '$fallbackUnion'", if (carriesPresence) _ownToJsonOption].join(', ')})
${_classModifier(isUnion: isUnion)}class $className with _\$$className {
${carriesPresence ? _privateConstructor(className) : ''}${_factories(dataClass, className, includeIfNull, fallbackUnion, customMetadata, isUnion: isUnion, wrapOptional: wrapOptional)}
${_unionDefaultConstants(dataClass, className)}
${_jsonFactories(className, dataClass.undiscriminatedUnionVariants, isUnion: isUnion, presenceFields: wrapOptional ? dataClass.parameters : null, partialUpdateClasses: partialUpdateClasses)}
${generateValidator ? dataClass.parameters.map(_validationString).nonNulls.join() : ''}${_fieldMetadataConsts(dataClass, compositeIdFunction)}}
${generateValidator ? _validateMethod(className, dataClass.parameters) : ''}$mergeExtension$patchExtension$base64ConverterClass''';
}

String _classModifier({required bool isUnion}) {
  return isUnion ? 'sealed ' : 'abstract ';
}

/// The name of the `static const String` holding [field]'s JSON wire key:
/// the Dart field name and `Key`, so `createdAt` is `createdAtKey`.
String _keyConstName(UniversalType field) => '${field.name}Key';

/// One `static const String <field>Key = '<wire key>';` per field of a model, the
/// one place the generator spells a stored field's name.
///
/// Every query, filter and sort in a consumer names a stored field, and a string
/// literal there that is renamed or misspelt compiles and then matches nothing.
/// The wire key comes from [_wireKey] — `jsonKey` when the field was renamed on
/// the wire, else the field name — so it is the key the stored document and the
/// patch actually use, escaped for the single-quoted literal emitted here (a raw
/// `$` would otherwise interpolate). Sorted by wire key, so output never depends
/// on parameter iteration order.
String _fieldKeyConsts(Iterable<UniversalType> fields) {
  final sorted = fields.toList()
    ..sort((a, b) => _wireKey(a).compareTo(_wireKey(b)));
  return sorted
      .map(
        (field) =>
            '\n  /// The JSON key of `${field.name}`.\n'
            "  static const String ${_keyConstName(field)} = '${_wireKey(field)}';\n",
      )
      .join();
}

/// Fails when a key constant would take the name of another member of the class:
/// a model declaring both `x` and `xKey` would otherwise emit a static `xKey`
/// beside the instance field `xKey`, which Dart rejects with an error that names
/// neither field. Naming both here is the fix's first step.
void _assertNoKeyNameCollision(
  String owner,
  Iterable<UniversalType> fields, {
  Iterable<String> otherMembers = const [],
}) {
  final taken = <String, String>{
    for (final field in fields) '${field.name}': 'the field `${field.name}`',
    for (final member in otherMembers) member: 'the member `$member`',
  };
  for (final field in fields) {
    final constName = _keyConstName(field);
    final clash = taken[constName];
    if (clash != null) {
      throw GeneratorException(
        "'$owner' declares both `${field.name}` and $clash: the key constant "
        'for `${field.name}` is named `$constName`. Rename one of them.',
      );
    }
  }
}

/// One `static const Set<String> [name]` of JSON wire keys, documented by [doc].
///
/// Built from the key constants of [_fieldKeyConsts] (`{createdAtKey, idKey}`),
/// so a key is spelled once per class and a set cannot drift from the constants.
/// Sorted by wire key, so output never depends on parameter iteration order.
String _wireKeySetConst(
  Iterable<UniversalType> fields, {
  required String name,
  required String doc,
}) {
  final sorted = fields.toList()
    ..sort((a, b) => _wireKey(a).compareTo(_wireKey(b)));
  final members = sorted.map(_keyConstName).join(', ');
  return '\n  /// $doc\n'
      '  static const Set<String> $name = {$members};\n';
}

/// A `static const Set<String> immutableFields` naming the JSON keys of this
/// model's write-once (`@dbImmutable`) fields. Immutability is a property of the
/// model (it sits with the `@dbImmutable` annotations), and Dart has no runtime
/// annotation reflection, so the persistence layer reads this constant to build
/// its write guard without hand-listing anything.
///
/// Emitted only for a model that passes the completeness check in
/// [_fieldMetadataConsts], and then INCLUDING when empty — "this model has no
/// write-once field" is itself a fact, and an absent const would force consumers
/// to distinguish it from "this generator predates the feature".
String _immutableFieldsConst(UniversalComponentClass dataClass) =>
    _wireKeySetConst(
      dataClass.parameters.where((p) => p.customMetadata['immutable'] == true),
      name: 'immutableFields',
      doc: "JSON keys of this model's write-once (`@dbImmutable`) fields.",
    );

/// A `static const Set<String> encryptedFields` naming the JSON keys of the fields
/// the backend tagged `encrypted` (`(novus.options.v1.encrypted)`): fields the
/// user-data scheme is to encrypt. The tag declares an intent and encrypts nothing.
///
/// Built exactly as [_immutableFieldsConst] is, and emitted under the same gate
/// ([_fieldMetadataConsts]) and, like it, INCLUDING when empty: "this model has no
/// encrypted field" is itself a fact, and an absent const would force consumers to
/// tell it from "this generator predates the feature".
String _encryptedFieldsConst(UniversalComponentClass dataClass) =>
    _wireKeySetConst(
      dataClass.parameters.where((p) => p.customMetadata['encrypted'] == true),
      name: 'encryptedFields',
      doc: "JSON keys of this model's `encrypted` fields.",
    );

/// The custom-metadata key the field-provenance taxonomy arrives under.
///
/// Must match the `name:` of the consumer's `value_source` custom_metadata
/// field: the parser keys its map by CONFIG name, not by schema key, so a
/// rename on either side silently empties these consts rather than failing.
const _valueSourceKey = 'value_source';

/// The "no information" member of the taxonomy. The backend never emits it (its
/// codegen hard-errors on an omitted value_source), but it is a legal enum
/// value, so it is recognized-but-uncategorized: the consts still emit and the
/// field simply belongs to no category. Contrast an UNRECOGNIZED string, which
/// throws.
const _valueSourceUnspecified = 'VALUE_SOURCE_UNSPECIFIED';

/// The `value_source` wire values, mapped to the const each one collects into.
///
/// Four DISJOINT categories, in the order the proto declares them — which is
/// also the emission order, so output never depends on parameter iteration.
/// The orthogonal `immutable` flag cross-cuts all four and is NOT a fifth
/// category; it has its own const. Adding a category appends here.
const _valueSourceConstNames = <String, String>{
  'VALUE_SOURCE_CLIENT_PROVIDED': 'clientProvidedFields',
  'VALUE_SOURCE_SYSTEM_GENERATED': 'systemGeneratedFields',
  'VALUE_SOURCE_AUTH': 'authFields',
  'VALUE_SOURCE_APPLICATION_MANAGED': 'applicationManagedFields',
};

/// The categories whose union is `writableFields` — everything a trusted or
/// admin writer may set. Excludes SYSTEM_GENERATED and AUTH, which no writer
/// supplies. Mirrors the backend's `get_writable_fields`.
const _writableValueSources = <String>[
  'VALUE_SOURCE_CLIENT_PROVIDED',
  'VALUE_SOURCE_APPLICATION_MANAGED',
];

/// Buckets this model's parameters by `value_source`, or null when the model
/// does not carry a COMPLETE partition — no parameters at all (e.g. a
/// sealed-union parent, which partitions nothing), or any parameter missing a
/// `value_source`.
///
/// Null is the signal that no field-metadata const may be emitted at all. See
/// [_fieldMetadataConsts] for why that gates `immutableFields` too.
Map<String, List<UniversalType>>? _valueSourcePartition(
  UniversalComponentClass dataClass,
) {
  if (dataClass.parameters.isEmpty) return null;

  final byCategory = <String, List<UniversalType>>{
    for (final category in _valueSourceConstNames.keys) category: [],
  };

  for (final parameter in dataClass.parameters) {
    final value = parameter.customMetadata[_valueSourceKey];
    // One unannotated field makes the whole partition untrustworthy.
    if (value == null) return null;
    if (value == _valueSourceUnspecified) continue;
    final bucket = byCategory[value];
    if (bucket == null) {
      throw GeneratorException(
        "Unrecognized $_valueSourceKey '$value' on "
        "'${dataClass.name}.${parameter.name}'. Add it to "
        '_valueSourceConstNames: dropping it would leave the emitted '
        'value_source consts claiming a partition that no longer covers '
        'every annotated field of this model.',
      );
    }
    bucket.add(parameter);
  }

  return byCategory;
}

/// One `static const Set<String>` per category of the backend's field-provenance
/// taxonomy, plus the derived `writableFields`.
///
/// Empty categories ARE emitted, so consumers get a complete partition and never
/// need a null check.
String _valueSourceFieldConsts(Map<String, List<UniversalType>> byCategory) {
  final consts = _valueSourceConstNames.entries
      .map(
        (entry) => _wireKeySetConst(
          byCategory[entry.key]!,
          name: entry.value,
          doc: "JSON keys of this model's `${entry.key}` fields.",
        ),
      )
      .join();

  final writable = _wireKeySetConst(
    [for (final source in _writableValueSources) ...byCategory[source]!],
    name: 'writableFields',
    doc:
        'JSON keys a trusted or admin writer may set: `clientProvidedFields` ∪ '
        '`applicationManagedFields`. Derived, so NOT a value_source category '
        'and NOT disjoint from them; a plain client may still set only '
        '`clientProvidedFields`.',
  );

  return '$consts$writable';
}

/// The field-metadata consts a model class carries at the end of its body: a key
/// constant per field, the write-once flag set, the encrypted flag set, then the
/// value_source partition.
///
/// ONE rule gates both: emit nothing unless EVERY parameter declares a
/// `value_source`. The partition obviously needs that. `immutableFields` needs
/// it too, which is less obvious and was originally got wrong: `immutable` and
/// `value_source` travel together in the same `json_schema_extra`, so whatever
/// drops one drops the other. A hydrated model that redeclares an inherited
/// field to widen its type loses BOTH, and its `immutableFields` then
/// under-reports — silently, while looking authoritative. That is strictly worse
/// than no const: a caller reaching for it gets a write guard missing real
/// fields. Completeness of the value_source annotation is therefore the proxy
/// for "this model's field metadata survived intact", and it gates everything.
///
/// The rule is self-maintaining: complete a model's annotations and every const
/// appears, with no change here.
///
/// A single seam because there are TWO emission sites — the standalone class
/// body and the family-file leaf — which must stay identical. They are identical
/// today only by hand, which is how `immutableFields` reached both while nothing
/// else did.
String _fieldMetadataConsts(
  UniversalComponentClass dataClass,
  String? compositeIdFunction,
) {
  final byCategory = _valueSourcePartition(dataClass);
  if (byCategory == null) return '';
  _assertNoKeyNameCollision(dataClass.name, dataClass.parameters);
  return '${_fieldKeyConsts(dataClass.parameters)}'
      '${_immutableFieldsConst(dataClass)}'
      '${_encryptedFieldsConst(dataClass)}'
      '${_valueSourceFieldConsts(byCategory)}'
      '${_compositeIdFieldsConst(dataClass)}'
      '${_compositeIdMakeId(dataClass, compositeIdFunction)}';
}

/// A `static const List<String> compositeIdFields` naming, in hash order, the
/// fields this model's composite id is derived from (`x-composite-id-fields`).
///
/// A consumer that checks a document's id against the fields it carries reads
/// this instead of hand-typing the list, so a field added to or reordered in the
/// schema cannot leave the check disagreeing with the server that minted the id.
/// Each member is the field's key constant ([_fieldKeyConsts]), so the list is
/// spelled by the constants and cannot drift from them.
///
/// **Declared order, never sorted**: the order is the hash input order. A segment
/// of the id that is a constant rather than a field is not in the schema's list, so
/// it is not here either. Emitted only when the schema declares the list, and
/// only where the key constants are (see [_fieldMetadataConsts]).
///
/// Fails generation for a name that is not a field of the model, or a model that
/// already has a member named `compositeIdFields`: either would emit a list that
/// does not mean what it says.
String _compositeIdFieldsConst(UniversalComponentClass dataClass) {
  final names = dataClass.compositeIdFields;
  if (names == null || names.isEmpty) return '';
  const constName = 'compositeIdFields';
  if (dataClass.parameters.any((field) => field.name == constName)) {
    throw GeneratorException(
      "'${dataClass.name}' declares a field named `$constName`, which is the "
      'name of the composite-id constant. Rename the field.',
    );
  }
  final fieldByWireKey = {
    for (final field in dataClass.parameters) _wireKey(field): field,
  };
  final members = [
    for (final name in names)
      _keyConstName(
        fieldByWireKey[name] ??
            (throw GeneratorException(
              "'${dataClass.name}' lists '$name' in x-composite-id-fields, but "
              'has no field with that key.',
            )),
      ),
  ];
  return '\n  /// JSON keys of the fields the composite id is hashed from, in hash '
      'order.\n'
      '  static const List<String> $constName = [${members.join(', ')}];\n';
}

/// Whether [dataClass] gets a `makeId`: the `composite_id_function` is configured,
/// the schema declares composite-id segments, and the model carries its field
/// metadata (the same completeness gate as every other constant, see
/// [_fieldMetadataConsts]).
bool _emitsMakeId(
  UniversalComponentClass dataClass,
  String? compositeIdFunction,
) =>
    compositeIdFunction != null &&
    (dataClass.compositeIdSegments?.isNotEmpty ?? false) &&
    _valueSourcePartition(dataClass) != null;

/// The class of the `composite_id_function` (`CouchbaseIdUtils` of
/// `CouchbaseIdUtils.composite`) when [dataClass] emits a `makeId`, which the file
/// must import; null when it does not.
String? _makeIdImportSymbol(
  UniversalComponentClass dataClass,
  String? compositeIdFunction,
) => _emitsMakeId(dataClass, compositeIdFunction)
    ? compositeIdFunction!.split('.').first
    : null;

/// A single-quoted Dart string literal for [value]: `\`, `$` and `'` escaped.
String _singleQuoted(String value) =>
    "'${protectJsonKey(value)!.replaceAll("'", r"\'").replaceAll('\n', r'\n')}'";

/// A `static String makeId({required String a, required String b})` that derives the
/// model's composite id by handing the `composite_id_function` the hash domain and
/// the id's parts, in hash order.
///
/// A part is a record: `('userId', userId)` for a property (the name is for the
/// function's error message) or `(null, 'human')` for a `literal:` segment, which is
/// hashed as text and is not a parameter. The parameters are named, in hash order, and
/// take the property's own name, so a swapped argument, a segment the schema adds or
/// drops, and a renamed property are all compile errors at the call site. The
/// generator knows nothing of how the hash is made: that stays in the function.
///
/// Emitted only where [_emitsMakeId]. Fails generation for a schema that lacks the
/// domain, names a property the model does not have or one that is not a non-null
/// `String`, lists a property twice, has no property at all, or already has a member
/// named `makeId`: each would emit a function that does not mean what it says.
String _compositeIdMakeId(
  UniversalComponentClass dataClass,
  String? compositeIdFunction,
) {
  if (!_emitsMakeId(dataClass, compositeIdFunction)) return '';
  const memberName = 'makeId';
  final owner = dataClass.name;
  final domain = dataClass.compositeIdDomain;
  if (domain == null) {
    throw GeneratorException(
      "'$owner' lists x-composite-id-fields but no x-composite-id-domain, which "
      '`$memberName` needs because composite_id_function is set.',
    );
  }
  if (dataClass.parameters.any((field) => field.name == memberName)) {
    throw GeneratorException(
      "'$owner' declares a field named `$memberName`, which is the name of the "
      'composite-id function. Rename the field.',
    );
  }
  final fieldByWireKey = {
    for (final field in dataClass.parameters) _wireKey(field): field,
  };
  final parameters = <String>[];
  final parts = <String>[];
  final seen = <String>{};
  for (final segment in dataClass.compositeIdSegments!) {
    if (segment.startsWith(UniversalComponentClass.compositeIdLiteralPrefix)) {
      final text = segment.substring(
        UniversalComponentClass.compositeIdLiteralPrefix.length,
      );
      parts.add('(null, ${_singleQuoted(text)})');
      continue;
    }
    final field =
        fieldByWireKey[segment] ??
        (throw GeneratorException(
          "'$owner' lists '$segment' in x-composite-id-fields, but has no field "
          'with that key.',
        ));
    // The type the model declares for the field, nullability included: `String?`
    // for an optional property, `DateTime` for a `date-time` one.
    final dartType = field.toSuitableType();
    if (dartType != 'String') {
      throw GeneratorException(
        "'$owner' lists '$segment' in x-composite-id-fields, but `${field.name}` "
        'is `$dartType`: every part of a composite id must be a non-null String.',
      );
    }
    if (!seen.add(field.name!)) {
      throw GeneratorException(
        "'$owner' lists '$segment' twice in x-composite-id-fields.",
      );
    }
    parameters.add('required String ${field.name}');
    parts.add('(${_singleQuoted(field.name!)}, ${field.name})');
  }
  if (parameters.isEmpty) {
    throw GeneratorException(
      "'$owner' has no property among its x-composite-id-fields, so there is "
      'nothing for `$memberName` to take.',
    );
  }
  return '\n  /// The composite id of the document these fields identify: the hash of '
      '`$domain` and these parts, in order. Missing parts are a compile error; an '
      'empty one is refused by the function that hashes them.\n'
      '  static String $memberName({${parameters.join(', ')}}) =>\n'
      '      $compositeIdFunction(${_singleQuoted(domain)}, [${parts.join(', ')}]);\n';
}

/// Provides template for generating one sealed-ref-union family file.
///
/// Emits, into a single library (Dart requires all direct subtypes of a
/// `sealed` class in the same library):
/// - a plain (non-Freezed) `sealed class` per union with redirecting factory
///   constructors to the leaf classes, `static const` variant constants, a
///   hand-rolled `fromJson` switch on the discriminator, abstract getters for
///   the fields shared by every variant, and an abstract `toJson`
/// - a `final class <Union>Unknown` fallback per union carrying the raw JSON
///   (returned by `fromJson` for unrecognized discriminator values)
/// - every leaf class of the family — regular Freezed emission plus an
///   `implements` clause for the union(s) that reference it
/// - `copyWith` / `map`-style compatibility extensions per union
String dartFreezedUnionFamilyTemplate(
  UnionFamily family, {
  required bool includeIfNull,
  required String? customMetadataImportPath,
  required Set<String> partialUpdateClasses,
  required Map<String, String> classFileOverrides,
  required bool unknownEnumValue,
  Map<String, String> enumWireTypes = const {},
  bool generateValidator = false,
  CustomMetadataConfig customMetadata = const CustomMetadataConfig(),
  bool generateMergeMethod = true,
  bool unionFieldGetters = false,
  Map<String, UnionDiscriminatorEnum> unionDiscriminatorEnums = const {},
  String? compositeIdFunction,
}) {
  final allMemberParameters = <UniversalType>{
    for (final union in family.unions) ...union.parameters,
    for (final leaf in family.leaves) ...leaf.parameters,
  };

  final base64Types = _getBase64FieldTypes(allMemberParameters);
  final needsBase64Converter =
      base64Types.hasScalar ||
      base64Types.hasNullable ||
      base64Types.hasList ||
      base64Types.hasListNullable;
  final base64ConverterClass = needsBase64Converter
      ? '\n${_base64ConverterClass(hasScalar: base64Types.hasScalar, hasNullable: base64Types.hasNullable, hasList: base64Types.hasList, hasListNullable: base64Types.hasListNullable)}'
      : '';
  final dartCoreImports = _getDartCoreImports(allMemberParameters);

  final needsCustomMetadataImport =
      customMetadata.isActive &&
      allMemberParameters.any((p) => p.customMetadata.isNotEmpty);
  // The function's class, once, if any leaf of the family emits a `makeId`.
  final makeIdSymbols = {
    for (final leaf in family.leaves)
      if (_makeIdImportSymbol(leaf, compositeIdFunction) case final symbol?)
        symbol,
  };
  final customMetadataImport =
      needsCustomMetadataImport || makeIdSymbols.isNotEmpty
      ? _customMetadataImportDirective(
          customMetadata,
          customMetadataImportPath,
          allMemberParameters,
          extraSymbols: makeIdSymbols,
        )
      : '';

  bool isPartialUpdate(UniversalComponentClass c) =>
      partialUpdateClasses.contains(c.name.toPascal);

  // Any request leaf now carries `Optional<T>` fields, so the family file needs the
  // same import the single-class path adds.
  final familyOptionalImport = family.leaves.any(isPartialUpdate)
      ? _optionalImportDirective(customMetadataImportPath)
      : '';

  // The enum a discriminator getter returns lives in its own file.
  final discriminatorEnumImports = [
    for (final union in family.unions)
      if (!isPartialUpdate(union))
        if (unionDiscriminatorEnums[union.name.toPascal] case final enumType?)
          enumType.className,
  ];
  final modelImports = _familyModelImports(
    family,
    classFileOverrides,
    extraImports: discriminatorEnumImports,
  );

  final commonFieldsByUnion = <String, List<UniversalType>>{
    for (final union in family.unions) union.name: _commonUnionFields(union),
  };

  final sealedClasses = family.unions
      .map(
        (union) => _sealedUnionClass(
          union,
          commonFieldsByUnion[union.name]!,
          leaves: _unionLeaves(union, family),
          isPatchUnion: isPartialUpdate(union),
        ),
      )
      .join('\n');
  final unknownClasses = family.unions
      .map(
        (union) => _unknownVariantClass(
          union,
          commonFieldsByUnion[union.name]!,
          isPatchUnion: isPartialUpdate(union),
          unknownEnumValue: unknownEnumValue,
          enumWireTypes: enumWireTypes,
        ),
      )
      .join('\n');
  final leafClasses = family.leaves
      .map(
        (leaf) => _leafClassChunk(
          leaf,
          implementsClause: _implementsClause(leaf, family),
          isPartialUpdate: isPartialUpdate(leaf),
          partialUpdateClasses: partialUpdateClasses,
          includeIfNull: includeIfNull,
          customMetadata: customMetadata,
          generateMergeMethod: generateMergeMethod,
          generateValidator: generateValidator,
          compositeIdFunction: compositeIdFunction,
        ),
      )
      .join('\n');
  // A leaf folded into a family file still needs its `toPatch()`: the single-class
  // template emits this extension, and before this the family path did not — so a
  // request type silently lost `toPatch()` merely by joining a discriminated union.
  //
  // A leaf's patch also carries its discriminator: a list of union elements is
  // replaced whole, so an element written without it can't be decoded again.
  final discriminatorKeys = {
    for (final union in family.unions)
      if (union.discriminator case final discriminator?)
        discriminator.propertyName,
  };
  final leafPatchExtensions = family.leaves
      .where(isPartialUpdate)
      .map(
        (leaf) => _generateToPatchExtension(
          leaf.name.toPascal,
          leaf.parameters,
          partialUpdateClasses: partialUpdateClasses,
          discriminatorKeys: discriminatorKeys,
        ),
      )
      .join();

  // And the union itself dispatches to whichever leaf it holds, so a caller can
  // patch through the union without switching on the variant.
  //
  // An EXTENSION, not an abstract member on the sealed class: `toPatch()` is an
  // extension on every leaf, and a Dart extension can never satisfy an abstract
  // interface member — declaring it on the supertype makes every freezed impl class
  // fail with `non_abstract_class_inherits_abstract_member`.
  final unionPatchExtensions = family.unions
      .where(isPartialUpdate)
      .map((union) => _unionToPatchExtension(union))
      .join();

  // Same reasoning as the factories/getters: `copyWith`/`map` over a patch union
  // assume plain data-model field types, and you would copyWith the LEAF anyway.
  final compatExtensions = family.unions
      .where((union) => !isPartialUpdate(union))
      .map(
        (union) =>
            _unionCompatExtensions(union, commonFieldsByUnion[union.name]!),
      )
      .join('\n');

  // Read-only conveniences over a union, so no consumer hand-writes a switch
  // over its variants. Not for patch unions, which are dispatch types.
  final fieldExtensions = family.unions
      .where((union) => !isPartialUpdate(union))
      .map(
        (union) => _unionFieldsExtension(
          union,
          commonFieldsByUnion[union.name]!,
          fieldGetters: unionFieldGetters,
          discriminatorEnum: unionDiscriminatorEnums[union.name.toPascal],
        ),
      )
      .join();

  return '''
import 'package:freezed_annotation/freezed_annotation.dart';
$dartCoreImports$customMetadataImport$familyOptionalImport$modelImports
part '${family.fileBaseName}.freezed.dart';
part '${family.fileBaseName}.g.dart';

$sealedClasses
$unknownClasses
$leafClasses
$compatExtensions$fieldExtensions$leafPatchExtensions$unionPatchExtensions$base64ConverterClass''';
}

/// The enum a union's discriminator decodes to (`union_discriminator_enums`):
/// its class name, and each value's Dart name by its JSON value.
class UnionDiscriminatorEnum {
  /// Creates the description of one discriminator enum.
  const UnionDiscriminatorEnum({
    required this.className,
    required this.valueNameByJson,
  });

  /// The generated enum's class name, e.g. `EventType`.
  final String className;

  /// The Dart name of each enum value by its JSON value, e.g.
  /// `'message.new' → 'messageNew'`.
  final Map<String, String> valueNameByJson;
}

/// The `<Union>FieldsX` extension: a nullable getter for each field only some
/// variants declare ([fieldGetters]), and the discriminator as an enum
/// ([discriminatorEnum]). Empty when neither applies.
///
/// A field whose declaring variants disagree on its type gets no getter; a
/// comment in the extension names it, so the conflict shows in review.
String _unionFieldsExtension(
  UniversalComponentClass union,
  List<UniversalType> commonFields, {
  required bool fieldGetters,
  required UnionDiscriminatorEnum? discriminatorEnum,
}) {
  final className = union.name.toPascal;
  final discriminator = union.discriminator!;
  final leaves = discriminator.discriminatorValueToRefMapping.entries.toList();

  final members = <String>[];
  if (discriminatorEnum != null) {
    final enumName = discriminatorEnum.className;
    final arms = <String>[];
    for (final MapEntry(key: value, value: ref) in leaves) {
      final valueName = discriminatorEnum.valueNameByJson[value];
      if (valueName == null) {
        throw GeneratorException(
          "Union '${union.name}': enum '$enumName' has no value '$value' for "
          "its discriminator '${discriminator.propertyName}' "
          '(union_discriminator_enums).',
        );
      }
      arms.add('    ${ref.toPascal}() => $enumName.$valueName,');
    }
    final rawDiscriminator = protectJsonKey(discriminator.propertyName);
    arms.add(
      "    ${className}Unknown(:final json) => $enumName.fromJson(json['$rawDiscriminator'] as String),",
    );
    members.add('''
  /// The `${discriminator.propertyName}` of this variant, as a [$enumName].
  $enumName get ${discriminator.propertyName.toCamel} => switch (this) {
${arms.join('\n')}
  };''');
  }

  final skipped = <String>[];
  if (fieldGetters) {
    final commonNames = {for (final field in commonFields) field.name};
    // Every non-shared field, in the order variants first declare it.
    final declarations = <String, List<(String, UniversalType)>>{};
    for (final MapEntry(value: ref) in leaves) {
      final parameters = discriminator.refProperties[ref]!;
      for (final param in parameters.sorted((a, b) => a.compareTo(b))) {
        final name = param.name;
        if (name == null || commonNames.contains(name)) continue;
        if ((param.jsonKey ?? name) == discriminator.propertyName) continue;
        (declarations[name] ??= []).add((ref.toPascal, param));
      }
    }
    for (final MapEntry(key: name, value: declared) in declarations.entries) {
      final types = {
        for (final (_, param) in declared)
          _nonNullable(_freezedSuitableType(param)),
      };
      if (types.length > 1) {
        skipped.add(
          '  // No `$name` getter: its variants disagree on its type '
          '(${declared.map((d) => '${d.$1}: ${_freezedSuitableType(d.$2)}').join(', ')}).',
        );
        continue;
      }
      final type = types.single;
      final nullableType = type == 'dynamic' ? type : '$type?';
      final arms = declared
          .map((d) => '    ${d.$1}(:final $name) => $name,')
          .join('\n');
      members.add('''
  /// The `${declared.first.$2.jsonKey ?? name}` of a variant that declares it; null for one that doesn't.
  $nullableType get $name => switch (this) {
$arms
    _ => null,
  };''');
    }
  }

  if (members.isEmpty && skipped.isEmpty) return '';
  final skippedBlock = skipped.isEmpty ? '' : '${skipped.join('\n')}\n\n';
  return '''

/// What a [$className] says, whatever its variant: fields only some variants
/// declare, read as null from the others.
extension ${className}FieldsX on $className {
$skippedBlock${members.join('\n\n')}
}
''';
}

/// [type] without a trailing `?`.
String _nonNullable(String type) =>
    type.endsWith('?') ? type.substring(0, type.length - 1) : type;

/// The `import` directives a family file needs: every member's imports minus
/// the family's own classes, remapped through [classFileOverrides] so imports
/// of other families' members point at their family file.
String _familyModelImports(
  UnionFamily family,
  Map<String, String> classFileOverrides, {
  Iterable<String> extraImports = const [],
}) {
  final importNames = <String>{
    for (final union in family.unions) ...union.imports,
    for (final leaf in family.leaves) ...leaf.imports,
    ...extraImports,
  };
  // Anything that resolves into this very file (members of this family, and
  // the primary itself) must not be imported.
  final external = importNames.where((name) {
    final base = name.toSnake;
    return (classFileOverrides[base] ?? base) != family.fileBaseName;
  }).toList()..sort();
  return dartImports(
    imports: external.toSet(),
    fileOverrides: classFileOverrides,
  );
}

/// The fields shared by every variant of [union]: same name, same wire key,
/// same rendered type, and same default — excluding the discriminator itself
/// (consumers may expose a typed discriminator getter as an extension, which
/// an abstract `String` getter would shadow).
List<UniversalType> _commonUnionFields(UniversalComponentClass union) {
  final discriminator = union.discriminator!;
  final refs = discriminator.discriminatorValueToRefMapping.values.toList();
  final firstLeafParameters = discriminator.refProperties[refs.first]!;

  final common = <UniversalType>[];
  for (final param in firstLeafParameters.sorted((a, b) => a.compareTo(b))) {
    final name = param.name;
    if (name == null) continue;
    if ((param.jsonKey ?? name) == discriminator.propertyName) continue;
    final renderedType = _freezedSuitableType(param);
    final isCommon = refs.every((ref) {
      final parameters = discriminator.refProperties[ref]!;
      return parameters.any(
        (p) =>
            p.name == name &&
            (p.jsonKey ?? p.name) == (param.jsonKey ?? name) &&
            p.defaultValue == param.defaultValue &&
            _freezedSuitableType(p) == renderedType,
      );
    });
    if (isCommon) common.add(param);
  }
  return common;
}

/// The `implements` clause for a leaf: every union of the family that lists
/// the leaf in its discriminator mapping.
String _implementsClause(UniversalComponentClass leaf, UnionFamily family) {
  final unionNames = family.unions
      .where(
        (union) => union.discriminator!.discriminatorValueToRefMapping.values
            .contains(leaf.name),
      )
      .map((union) => union.name.toPascal)
      .toList();
  return ' implements ${unionNames.join(', ')}';
}

/// One leaf class emitted inside a family file: today's regular Freezed
/// emission plus [implementsClause] (no per-file header/imports/parts).
String _leafClassChunk(
  UniversalComponentClass dataClass, {
  required String implementsClause,
  required bool isPartialUpdate,
  required Set<String> partialUpdateClasses,
  required bool includeIfNull,
  required CustomMetadataConfig customMetadata,
  required bool generateMergeMethod,
  required bool generateValidator,
  required String? compositeIdFunction,
}) {
  final className = dataClass.name.toPascal;
  final carriesPresence =
      isPartialUpdate && dataClass.parameters.any(_isWrappableOptionalField);
  final mergeExtension = generateMergeMethod
      ? _generateMergeExtension(className, dataClass.parameters)
      : '';
  return '''
${descriptionComment(dataClass.description)}@Freezed(${carriesPresence ? _ownToJsonOption : ''})
abstract class $className with _\$$className$implementsClause {
${carriesPresence ? _privateConstructor(className) : ''}${_factories(dataClass, className, includeIfNull, null, customMetadata, isUnion: false, wrapOptional: isPartialUpdate)}
${_jsonFactories(className, null, isUnion: false, presenceFields: isPartialUpdate ? dataClass.parameters : null, partialUpdateClasses: partialUpdateClasses)}
${generateValidator ? dataClass.parameters.map(_validationString).nonNulls.join() : ''}${_fieldMetadataConsts(dataClass, compositeIdFunction)}}
${generateValidator ? _validateMethod(className, dataClass.parameters) : ''}$mergeExtension''';
}

/// The plain `sealed class` for one union: redirecting factories, constants,
/// `fromJson` dispatch, common-field getters and abstract `toJson`.
String _sealedUnionClass(
  UniversalComponentClass union,
  List<UniversalType> commonFields, {
  required List<UniversalComponentClass> leaves,
  required bool isPatchUnion,
}) {
  final className = union.name.toPascal;
  final discriminator = union.discriminator!;
  final discriminatorPropertyName = discriminator.propertyName;

  // See the note below _sealedUnionClass's return: a patch-request union
  // ([isPatchUnion]) is a DISPATCH type, so it emits no factories, constants, or
  // shared getters.

  // A union OVER update-request leaves is itself an update request: every leaf
  // already emits `toPatch()`, so declaring it here is what lets a caller hold
  // the union and patch through it without switching on the variant. Without
  // this the union is useless as a DAO seam parameter — which is why consumers
  // were hand-writing sealed wrappers over the generated leaves.

  final factories = <String>[];
  final constants = <String>[];
  final constantNames = <String>[];
  final fromJsonArms = <String>[];
  for (final entry in discriminator.discriminatorValueToRefMapping.entries) {
    final discriminatorValue = entry.key;
    final leafClassName = entry.value.toPascal;
    final factoryName = discriminatorValue.toCamel;
    final allParameters = discriminator.refProperties[entry.value]!;
    // The discriminator is omitted from the redirect signature so the leaf's
    // default supplies it — unless the leaf *requires* it, in which case the
    // redirect must keep the parameter to stay valid.
    final factoryParameters = allParameters
        .where(
          (param) =>
              (param.jsonKey ?? param.name) != discriminatorPropertyName ||
              (param.isRequired && param.defaultValue == null),
        )
        .toSet();

    factories.add('''
  /// The `$discriminatorValue` variant; returns a [$leafClassName] instance.
  const factory $className.$factoryName(${factoryParameters.isNotEmpty ? '{' : ''}${_redirectParametersToString(factoryParameters)}${factoryParameters.isNotEmpty ? '\n  }' : ''}) = $leafClassName;
''');

    final hasRequiredParameter = factoryParameters.any(
      (param) => param.isRequired && param.defaultValue == null,
    );
    if (!hasRequiredParameter) {
      constantNames.add('type${discriminatorValue.toPascal}');
      constants.add(
        '  static const type${discriminatorValue.toPascal} = $className.$factoryName();',
      );
    }

    fromJsonArms.add(
      "        '${protectJsonKey(discriminatorValue)}' => $leafClassName.fromJson(json),",
    );
  }
  fromJsonArms.add(
    '        _ => ${className}Unknown(Map<String, dynamic>.from(json)),',
  );

  final constantsBlock = (constants.isEmpty || isPatchUnion)
      ? ''
      : '\n${constants.join('\n')}\n';

  final commonGetters = commonFields
      .map((param) {
        final description = _showableDescription(param);
        return '${descriptionComment(description, tab: '  ')}  ${_freezedSuitableType(param)} get ${param.name};';
      })
      .join('\n');
  // A union over update-request leaves is a DISPATCH type: you build a patch by
  // constructing the leaf, and you consume it by calling `toPatch()`. It therefore
  // emits neither redirecting factories nor shared getters —
  //
  //   * a redirecting factory must restate the leaf's constructor signature exactly,
  //     and a request leaf's fields are `Optional<T>?` while a data model's are plain;
  //   * a shared getter would have to declare `Optional<T>? get id`, which is not a
  //     useful thing to read off a patch.
  //
  // Emitting either is what made request unions and `Optional` irreconcilable.
  final factoriesBlock = isPatchUnion ? '' : factories.join('\n');

  final commonGettersBlock = commonFields.isEmpty
      ? ''
      : '''

  // Fields shared by every variant.
$commonGetters
''';

  final gettersBlock = isPatchUnion ? '' : commonGettersBlock;
  final metadataBlock = isPatchUnion
      ? ''
      : _unionFieldMetadataConsts(
          className,
          _sharedKeyFields(union),
          leaves,
          otherMembers: constantNames,
        );

  return '''
${descriptionComment(union.description)}sealed class $className {
$factoriesBlock$constantsBlock
  /// Deserializes by switching on `$discriminatorPropertyName`; unrecognized values yield a
  /// [${className}Unknown] carrying the raw JSON instead of throwing.
  factory $className.fromJson(Map<String, dynamic> json) =>
      switch (json['${protectJsonKey(discriminatorPropertyName)}']) {
${fromJsonArms.join('\n')}
      };
$gettersBlock$metadataBlock
  Map<String, dynamic> toJson();
}
''';
}

/// The fields every variant of [union] declares under the same name and wire key,
/// the discriminator included.
///
/// Wider than [_commonUnionFields] on purpose: a shared getter needs one type and
/// default across variants and omits the discriminator (it is read as an enum),
/// but a KEY is only a name, and a query by `type` needs `Union.typeKey`.
List<UniversalType> _sharedKeyFields(UniversalComponentClass union) {
  final discriminator = union.discriminator!;
  final refs = discriminator.discriminatorValueToRefMapping.values.toList();
  final firstLeafParameters = discriminator.refProperties[refs.first]!;
  return [
    for (final param in firstLeafParameters.sorted((a, b) => a.compareTo(b)))
      if (param.name != null &&
          refs.every(
            (ref) => discriminator.refProperties[ref]!.any(
              (p) =>
                  p.name == param.name &&
                  (p.jsonKey ?? p.name) == (param.jsonKey ?? param.name),
            ),
          ))
        param,
  ];
}

/// The leaf classes of [union] among [family]'s leaves, in the family's order.
List<UniversalComponentClass> _unionLeaves(
  UniversalComponentClass union,
  UnionFamily family,
) {
  final names = {
    for (final ref
        in union.discriminator!.discriminatorValueToRefMapping.values)
      ref.toPascal,
  };
  return [
    for (final leaf in family.leaves)
      if (names.contains(leaf.name.toPascal)) leaf,
  ];
}

/// The field-metadata consts of a union's sealed supertype: a key constant for
/// each field every variant declares ([sharedFields]), and each set as the union
/// of its variants' sets, so a consumer that holds the union never hand-unions them.
///
/// Each set lists a wire key ONCE: Dart rejects equal elements in a constant set
/// literal even through spreads, so `{...A.immutableFields, ...B.immutableFields}`
/// does not compile when two variants share `id`. A member is named by the
/// supertype's own key constant when every variant declares the field, and by the
/// first variant that declares it otherwise (`DbImageFile.widthKey`).
///
/// The same completeness rule as [_fieldMetadataConsts], applied to the whole
/// family: a variant without a complete `value_source` partition makes the union's
/// sets untrustworthy (they would silently omit that variant's fields), so then
/// none are emitted.
String _unionFieldMetadataConsts(
  String className,
  List<UniversalType> sharedFields,
  List<UniversalComponentClass> leaves, {
  required Iterable<String> otherMembers,
}) {
  if (leaves.isEmpty) return '';
  final partitions = {
    for (final leaf in leaves) leaf.name: _valueSourcePartition(leaf),
  };
  if (partitions.values.any((partition) => partition == null)) return '';
  _assertNoKeyNameCollision(
    className,
    sharedFields,
    otherMembers: otherMembers,
  );

  final sharedWireKeys = {for (final field in sharedFields) _wireKey(field)};

  String unionOf(
    String name,
    String doc,
    Iterable<UniversalType> Function(UniversalComponentClass leaf) pick,
  ) {
    // wire key -> the constant that names it, first variant first.
    final members = <String, String>{};
    for (final leaf in leaves) {
      for (final field in pick(leaf)) {
        final wireKey = _wireKey(field);
        members.putIfAbsent(
          wireKey,
          () => sharedWireKeys.contains(wireKey)
              ? _keyConstName(field)
              : '${leaf.name.toPascal}.${_keyConstName(field)}',
        );
      }
    }
    final sorted = members.keys.toList()..sort();
    return '\n  /// $doc\n'
        '  static const Set<String> $name = '
        '{${sorted.map((key) => members[key]).join(', ')}};\n';
  }

  final sets = [
    unionOf(
      'immutableFields',
      'JSON keys of the write-once (`@dbImmutable`) fields of every variant.',
      (leaf) => leaf.parameters.where(
        (parameter) => parameter.customMetadata['immutable'] == true,
      ),
    ),
    unionOf(
      'encryptedFields',
      'JSON keys of the `encrypted` fields of every variant.',
      (leaf) => leaf.parameters.where(
        (parameter) => parameter.customMetadata['encrypted'] == true,
      ),
    ),
    for (final entry in _valueSourceConstNames.entries)
      unionOf(
        entry.value,
        'JSON keys of the `${entry.key}` fields of every variant.',
        (leaf) => partitions[leaf.name]![entry.key]!,
      ),
    unionOf(
      'writableFields',
      'JSON keys a trusted or admin writer may set, of every variant.',
      (leaf) => [
        for (final source in _writableValueSources)
          ...partitions[leaf.name]![source]!,
      ],
    ),
  ];
  return '${_fieldKeyConsts(sharedFields)}${sets.join()}';
}

/// Redirecting-factory parameters: same names, types and `required`ness as the
/// leaf constructor, but no `@Default`/`@JsonKey` annotations — a redirecting
/// factory cannot declare defaults; the leaf side owns them.
String _redirectParametersToString(Set<UniversalType> parameters) {
  final sortedByRequired = parameters.sorted((a, b) => a.compareTo(b));
  return sortedByRequired.map((e) {
    final description = _showableDescription(e);
    return '\n${descriptionComment(description, tab: '    ')}'
        '${e.deprecated ? "    @Deprecated('This is marked as deprecated')\n" : ''}'
        '    ${_required(e)}${_freezedSuitableType(e)} ${e.name},';
  }).join();
}

/// Filters out auto-generated parser descriptions (normalization messages).
String? _showableDescription(UniversalType e) {
  final shouldShowDescription =
      e.description != null &&
      !e.description!.contains('Normalized from:') &&
      !e.description!.contains('The name has been replaced') &&
      !e.description!.contains('Name not received') &&
      !e.description!.contains('Incorrect name has been replaced');
  return shouldShowDescription ? e.description : null;
}

/// `toPatch()` and `toNestedPatch()` extensions on a union over update-request
/// leaves, dispatching to whichever variant it holds.
///
/// Inside each `switch` arm the static type is the leaf, so the call resolves to
/// that leaf's own extension. `<Union>Unknown` declares both as real instance
/// members, and an instance member wins over an extension, so its arm resolves there.
String _unionToPatchExtension(UniversalComponentClass union) {
  final className = union.name.toPascal;
  String arms(String method) => [
    for (final leafName
        in union.discriminator!.discriminatorValueToRefMapping.values)
      '        ${leafName.toPascal}() => (this as ${leafName.toPascal}).$method(),',
    '        ${className}Unknown() => (this as ${className}Unknown).$method(),',
  ].join('\n');

  return '''

/// Builds the sparse presence patch for whichever variant this union holds.
extension ${className}PatchX on $className {
  Map<String, dynamic> toPatch() => switch (this) {
${arms('toPatch')}
      };

  Map<String, dynamic> toNestedPatch() => switch (this) {
${arms('toNestedPatch')}
      };
}
''';
}

/// The `final class <Union>Unknown` fallback: wraps the raw JSON losslessly
/// and decodes the union's common fields lazily from it.
String _unknownVariantClass(
  UniversalComponentClass union,
  List<UniversalType> commonFields, {
  required bool isPatchUnion,
  required bool unknownEnumValue,
  required Map<String, String> enumWireTypes,
}) {
  final className = union.name.toPascal;
  final unknownClassName = '${className}Unknown';

  // Mirrors [toJson]: an unrecognized variant round-trips its raw payload rather
  // than silently patching nothing.
  final patchImpl = isPatchUnion
      ? '\n  /// No `@override`: the sealed supertype deliberately does NOT declare\n'
            '  /// `toPatch()` (an extension cannot satisfy an abstract member), so this\n'
            '  /// is a plain instance member the union extension dispatches to.\n'
            "  Map<String, dynamic> toPatch() => {...json}..remove('id');\n"
            '\n'
            '  /// As [toPatch], keeping `id` for a value nested inside another patch.\n'
            '  Map<String, dynamic> toNestedPatch() => json;\n'
      : '';

  // The parent declares no shared getters for a patch union (see _sealedUnionClass),
  // so Unknown must not emit `@override` versions of them either.
  final getters = (isPatchUnion ? const <UniversalType>[] : commonFields)
      .map(
        (param) =>
            '  @override\n'
            '  ${_freezedSuitableType(param)} get ${param.name} => ${_unknownGetterBody(param, unknownClassName, unknownEnumValue: unknownEnumValue, enumWireTypes: enumWireTypes)};\n',
      )
      .join('\n');
  final gettersBlock = getters.isEmpty ? '' : '\n$getters';

  return '''
/// Fallback [$className] variant for unrecognized `${union.discriminator!.propertyName}` values.
///
/// Preserves the raw wire payload losslessly: [toJson] returns it unchanged,
/// so unknown variants survive persistence and re-serialization. Common
/// fields are decoded lazily from the raw JSON.
final class $unknownClassName implements $className {
  const $unknownClassName(this.json);

  /// The raw wire payload.
  final Map<String, dynamic> json;

  @override
  Map<String, dynamic> toJson() => json;
$patchImpl
$gettersBlock
  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is $unknownClassName &&
          const DeepCollectionEquality().equals(json, other.json);

  @override
  int get hashCode => const DeepCollectionEquality().hash(json);

  @override
  String toString() => '$unknownClassName(json: \$json)';
}
''';
}

/// The body of one common-field getter on an Unknown class: decodes the value
/// from the raw JSON by wire key, or throws [StateError] for shapes that have
/// no general raw-JSON decoding (collections, binary).
String _unknownGetterBody(
  UniversalType param,
  String unknownClassName, {
  required bool unknownEnumValue,
  required Map<String, String> enumWireTypes,
}) {
  final wireKey = protectJsonKey(param.jsonKey ?? param.name)!;
  final rawAccess = "json['$wireKey']";
  final renderedType = _freezedSuitableType(param);
  final isNullable = renderedType.endsWith('?');
  final nonNullType = isNullable
      ? renderedType.substring(0, renderedType.length - 1)
      : renderedType;

  String undecodable() =>
      "throw StateError('${param.name} is not decodable on $unknownClassName')";

  const directCastTypes = {
    'String',
    'int',
    'double',
    'num',
    'bool',
    'Map<String, dynamic>',
  };

  // Enum detection: the registry of generated enum classes is authoritative.
  // param.enumType is NOT a reliable wire type — for allOf-wrapped $refs with
  // a schema default the parser stores the referenced CLASS name there (even
  // for non-enum refs), while for inline enums it stores the wire type.
  const scalarWireTypes = {'String', 'int', 'double', 'num', 'bool'};
  final registryWireType = enumWireTypes[nonNullType];
  final inlineEnumWireType = param.enumType?.toDartType();
  final enumCast =
      registryWireType ??
      (scalarWireTypes.contains(inlineEnumWireType)
          ? inlineEnumWireType
          : null);

  final String? decodeNonNull;
  if (nonNullType == 'dynamic') {
    decodeNonNull = rawAccess;
  } else if (nonNullType == 'Object') {
    decodeNonNull = '$rawAccess as Object';
  } else if (directCastTypes.contains(nonNullType)) {
    decodeNonNull = '$rawAccess as $nonNullType';
  } else if (nonNullType == 'DateTime') {
    decodeNonNull = 'DateTime.parse($rawAccess as String)';
  } else if (param.wrappingCollections.isNotEmpty ||
      nonNullType == 'Uint8List') {
    decodeNonNull = null;
  } else if (enumCast != null) {
    // Enums expose fromJson only when unknown_enum_value is enabled; without
    // it there is no safe raw-JSON decoding.
    decodeNonNull = unknownEnumValue
        ? '$nonNullType.fromJson($rawAccess as $enumCast)'
        : null;
  } else {
    // A referenced component class with its own fromJson.
    decodeNonNull = '$nonNullType.fromJson($rawAccess as Map<String, dynamic>)';
  }

  if (decodeNonNull == null) return undecodable();

  if (param.defaultValue != null) {
    return '$rawAccess == null ? ${_defaultValue(param)} : $decodeNonNull';
  }
  if (isNullable) {
    if (directCastTypes.contains(nonNullType)) {
      return '$rawAccess as $renderedType';
    }
    return '$rawAccess == null ? null : $decodeNonNull';
  }
  return decodeNonNull;
}

/// The `copyWith`/`map` compatibility extensions for one union, mirroring the
/// Freezed union API consumers already use on union-typed values.
String _unionCompatExtensions(
  UniversalComponentClass union,
  List<UniversalType> commonFields,
) {
  final className = union.name.toPascal;
  final discriminator = union.discriminator!;
  final variants = discriminator.discriminatorValueToRefMapping.entries
      .map(
        (entry) => (
          factoryName: entry.key.toCamel,
          leafClassName: entry.value.toPascal,
        ),
      )
      .toList();

  if (variants.any((v) => v.factoryName == 'unknown')) {
    throw GeneratorException(
      "Union '${union.name}' has a variant named 'unknown', which collides "
      'with the generated unknown-variant handler in the map extension.',
    );
  }

  final copyWith = commonFields.isEmpty
      ? ''
      : _unionCopyWithExtension(className, variants, commonFields);
  return '$copyWith${_unionMapExtension(className, variants)}';
}

String _unionCopyWithExtension(
  String className,
  List<({String factoryName, String leafClassName})> variants,
  List<UniversalType> commonFields,
) {
  final parameters = commonFields
      .map((field) => '    Object? ${field.name} = freezed,')
      .join('\n');
  final arms = variants
      .map((variant) {
        final args = commonFields
            .map((field) {
              final renderedType = _freezedSuitableType(field);
              final value = renderedType == 'dynamic'
                  ? field.name
                  : '${field.name} as $renderedType';
              return '        ${field.name}: identical(${field.name}, freezed) ? v.${field.name} : $value,';
            })
            .join('\n');
        return '''
      ${variant.leafClassName} v => v.copyWith(
$args
      ),''';
      })
      .join('\n');

  return '''
/// `copyWith` over the fields shared by every [$className] variant.
extension ${className}CopyWithX on $className {
  /// Returns a copy of this variant with the provided common fields replaced.
  ///
  /// Throws [UnsupportedError] for [${className}Unknown]: an unknown payload
  /// cannot be reconstructed field-by-field.
  $className copyWith({
$parameters
  }) => switch (this) {
$arms
      ${className}Unknown _ => throw UnsupportedError(
        'Cannot copyWith an unknown $className variant',
      ),
    };
}
''';
}

String _unionMapExtension(
  String className,
  List<({String factoryName, String leafClassName})> variants,
) {
  final unknownClassName = '${className}Unknown';

  final mapParameters = variants
      .map(
        (v) =>
            '    required TResult Function(${v.leafClassName} value) ${v.factoryName},',
      )
      .join('\n');
  final mapArms = variants
      .map((v) => '      ${v.leafClassName} v => ${v.factoryName}(v),')
      .join('\n');

  final mapOrNullParameters = variants
      .map(
        (v) =>
            '    TResult? Function(${v.leafClassName} value)? ${v.factoryName},',
      )
      .join('\n');
  final mapOrNullArms = variants
      .map((v) => '      ${v.leafClassName} v => ${v.factoryName}?.call(v),')
      .join('\n');

  final maybeMapParameters = variants
      .map(
        (v) =>
            '    TResult Function(${v.leafClassName} value)? ${v.factoryName},',
      )
      .join('\n');
  final maybeMapArms = variants
      .map(
        (v) =>
            '      ${v.leafClassName} v when ${v.factoryName} != null => ${v.factoryName}(v),',
      )
      .join('\n');

  return '''
/// Freezed-style `map` dispatch with leaf-typed callbacks.
extension ${className}MapX on $className {
  /// Dispatches to the callback matching this variant.
  ///
  /// [unknown] handles [$unknownClassName]; when omitted, an unknown variant
  /// throws a [StateError].
  TResult map<TResult extends Object?>({
$mapParameters
    TResult Function($unknownClassName value)? unknown,
  }) => switch (this) {
$mapArms
      $unknownClassName v => unknown != null
          ? unknown(v)
          : throw StateError('Unhandled unknown $className variant: \$v'),
    };

  /// Like [map] but returns null for variants without a callback.
  TResult? mapOrNull<TResult extends Object?>({
$mapOrNullParameters
    TResult? Function($unknownClassName value)? unknown,
  }) => switch (this) {
$mapOrNullArms
      $unknownClassName v => unknown?.call(v),
    };

  /// Like [map] but falls back to [orElse] for variants without a callback.
  TResult maybeMap<TResult extends Object?>({
$maybeMapParameters
    TResult Function($unknownClassName value)? unknown,
    required TResult Function() orElse,
  }) => switch (this) {
$maybeMapArms
      $unknownClassName v when unknown != null => unknown(v),
      _ => orElse(),
    };
}
''';
}

/// Builds the `show`-scoped import for custom-metadata annotation symbols.
///
/// The `show` list is derived from the annotations [parameters] actually emit —
/// via the same [_customAnnotationFor] the emitter uses — never from the config
/// alone. Showing a name the file does not use is not merely untidy: an
/// unresolvable one (a templated config's plain symbol, which is never emitted
/// and need not exist) is an `undefined_shown_name` warning in every generated
/// file, and an unused-but-real one is `unused_shown_name`.
///
/// [extraSymbols] are further names the file uses from the same library (the class
/// of the `composite_id_function`); they are listed even when no annotation is.
///
/// Returns '' when [parameters] carry no custom metadata, so an empty
/// `show ;` clause can never be emitted.
String _customMetadataImportDirective(
  CustomMetadataConfig customMetadata,
  String? customMetadataImportPath,
  Iterable<UniversalType> parameters, {
  Set<String> extraSymbols = const {},
}) {
  if (customMetadataImportPath == null ||
      customMetadataImportPath.trim().isEmpty) {
    throw StateError(
      "Config parameter 'converter_hydrated_model_prefix' is required when "
      "'custom_metadata' is enabled or 'composite_id_function' is set.",
    );
  }
  final importPath = customMetadataImportPath.trim();
  final symbols = <String>{...extraSymbols};
  for (final parameter in parameters) {
    for (final fieldConfig in customMetadata.fields) {
      final rendered = _customAnnotationFor(parameter, fieldConfig);
      if (rendered != null && rendered.symbol.isNotEmpty) {
        symbols.add(rendered.symbol);
      }
    }
  }
  if (symbols.isEmpty) return '';
  final show = symbols.toList()..sort();
  return "import '$importPath' show ${show.join(', ')};\n";
}

String _validateMethod(String className, Set<UniversalType> types) {
  final bodyBuffer = StringBuffer();

  for (final type in types) {
    final staticName = '$className.${type.name}';
    final nullCheckCondition = type.nullable ? '${type.name} != null &&' : '';
    final typeName = type.nullable ? '${type.name}!' : type.name;

    if (type.min != null) {
      bodyBuffer
        ..write('try {\n')
        ..write('  if ($nullCheckCondition $typeName < ${staticName}Min) {\n')
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.max != null) {
      bodyBuffer
        ..write('try {\n')
        ..write('  if ($nullCheckCondition $typeName > ${staticName}Max) {\n')
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.minItems != null) {
      bodyBuffer
        ..write('try {\n')
        ..write(
          '  if ($nullCheckCondition $typeName.length < ${staticName}MinItems) {\n',
        )
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.maxItems != null) {
      bodyBuffer
        ..write('try {\n')
        ..write(
          '  if ($nullCheckCondition $typeName.length > ${staticName}MaxItems) {\n',
        )
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.minLength != null) {
      bodyBuffer
        ..write('try {\n')
        ..write(
          '  if ($nullCheckCondition $typeName.length < ${staticName}MinLength) {\n',
        )
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.maxLength != null) {
      bodyBuffer
        ..write('try {\n')
        ..write(
          '  if ($nullCheckCondition $typeName.length > ${staticName}MaxLength) {\n',
        )
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.pattern != null) {
      bodyBuffer
        ..write('try {\n')
        ..write(
          '  if ($nullCheckCondition !RegExp(${staticName}Pattern).hasMatch($typeName)) {\n',
        )
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }

    if (type.uniqueItems != null) {
      bodyBuffer
        ..write('try {\n')
        ..write(
          '  if ($nullCheckCondition ${staticName}UniqueItems && $typeName.toSet().length != $typeName.length) {\n',
        )
        ..write('    return false;\n')
        ..write('  }\n')
        ..write('} catch (e) {\n')
        ..write('  return false;\n')
        ..write('}\n');
    }
  }

  if (bodyBuffer.isEmpty) {
    return '';
  }

  final funcBuffer = StringBuffer()
    ..write('extension ${className}ValidationX on $className {\n')
    ..write('bool validate() {\n')
    ..write(bodyBuffer)
    ..write('  return true;\n}\n')
    ..write('}\n');

  return funcBuffer.toString();
}

String _factories(
  UniversalComponentClass dataClass,
  String className,
  bool includeIfNull,
  String? fallbackUnion,
  CustomMetadataConfig customMetadata, {
  required bool isUnion,
  bool wrapOptional = false,
}) {
  if (!isUnion) {
    return '''
  const factory $className(${dataClass.parameters.isNotEmpty ? '{' : ''}${_parametersToString(dataClass.parameters, includeIfNull, customMetadata, wrapOptional: wrapOptional)}${dataClass.parameters.isNotEmpty ? '\n  }' : ''}) = _$className;''';
  }

  if (dataClass.undiscriminatedUnionVariants case final variants?
      when variants.isNotEmpty) {
    return _createFactoriesForUndiscriminatedUnion(
      className,
      variants,
      includeIfNull,
    );
  }

  final factories = <String>[];
  final discriminatorPropertyName = dataClass.discriminator!.propertyName;
  for (final discriminatorValue
      in dataClass.discriminator!.discriminatorValueToRefMapping.keys) {
    final factoryName = discriminatorValue.toCamel;
    final discriminatorRef = dataClass
        .discriminator!
        .discriminatorValueToRefMapping[discriminatorValue]!;
    final allParameters =
        dataClass.discriminator!.refProperties[discriminatorRef]!;
    final factoryParameters = allParameters
        .where((param) => param.jsonKey != discriminatorPropertyName)
        .toSet();
    final unionItemClassName = className + discriminatorValue.toPascal;

    factories.add('''
  @FreezedUnionValue('$discriminatorValue')
  const factory $className.$factoryName(${factoryParameters.isNotEmpty ? '{' : ''}${_parametersToString(factoryParameters, includeIfNull, customMetadata)}${factoryParameters.isNotEmpty ? '\n  }' : ''}) = $unionItemClassName;
''');
  }

  if (fallbackUnion != null && fallbackUnion.isNotEmpty) {
    final unionItemClassName = className + fallbackUnion.toPascal;
    factories.add('''
  const factory $className.$fallbackUnion() = $unionItemClassName;
''');
  }

  return factories.join('\n');
}

String _unionDefaultConstants(
  UniversalComponentClass dataClass,
  String className,
) {
  final discriminator = dataClass.discriminator;
  if (discriminator == null) return '';

  final constants = <String>[];
  final discriminatorPropertyName = discriminator.propertyName;

  for (final entry in discriminator.discriminatorValueToRefMapping.entries) {
    final discriminatorValue = entry.key;
    final discriminatorRef = entry.value;
    final allParameters = discriminator.refProperties[discriminatorRef];
    if (allParameters == null) continue;

    final factoryParameters = allParameters
        .where((param) => param.jsonKey != discriminatorPropertyName)
        .toSet();
    final hasRequiredParameter = factoryParameters.any(
      (param) => param.isRequired && param.defaultValue == null,
    );
    if (hasRequiredParameter) continue;

    final constName = 'type${discriminatorValue.toPascal}';
    final factoryName = discriminatorValue.toCamel;
    constants.add('  static const $constName = $className.$factoryName();');
  }

  if (constants.isEmpty) return '';
  return '\n${constants.join('\n')}\n';
}

String _createFactoriesForUndiscriminatedUnion(
  String className,
  Map<String, Set<UniversalType>> variants,
  bool includeIfNull,
) {
  // Undiscriminated unions don't use Freezed factories
  // They use a simple JSON wrapper pattern instead
  return '';
}

/// Freezed's option to leave `toJson()` to the class. A presence-tracked request
/// writes it by hand (see [_jsonFactories]): freezed's own would be
/// json_serializable's output, which leaves out every `Optional` field.
const _ownToJsonOption = 'toJson: false';

/// The `toJson()` of a presence-tracked request: its plain fields (a union leaf's
/// discriminator, a defaulted operation field, a required one), then the presence
/// patch (`toNestedPatch()`): what is set, an explicit null for a clear, nothing for
/// what is absent. `fromJson` is its inverse.
///
/// It is written out here, not delegated to json_serializable's generated function:
/// freezed leaves that function out when told not to write `toJson()` itself (the
/// option that lets this body be the one that runs), and it would have none of the
/// `Optional` fields anyway. The plain fields use the same serializer rules as a
/// nested value in a patch ([_patchSerializer]); a nullable one is left out when null.
String _presenceToJson(
  Set<UniversalType> parameters,
  Set<String> partialUpdateClasses,
) {
  final entries = parameters
      .where((p) => !_isWrappableOptionalField(p))
      .map((p) {
        final key = _wireKey(p);
        final nullable = p.nullable || p.referencedNullable;
        final value = _plainValueExpression(p, partialUpdateClasses, nullable);
        return nullable
            ? "    if (this.${p.name} != null) '$key': $value,"
            : "    '$key': $value,";
      })
      .join('\n');
  return 'Map<String, dynamic> toJson() => {\n'
      '${entries.isEmpty ? '' : '$entries\n'}'
      '    ...toNestedPatch(),\n'
      '  };';
}

/// How a plain (not presence-tracked) field is written to JSON: a primitive as it
/// is, a `DateTime` as its ISO string, anything else through [_patchSerializer],
/// element by element for a collection. [nullable] says whether the field can be
/// null: the accesses are null-aware only then, or the analyzer flags a dead `?.`.
String _plainValueExpression(
  UniversalType t,
  Set<String> partialUpdateClasses,
  bool nullable,
) {
  final access = 'this.${t.name}';
  final value = nullable ? '$access!' : access;
  final dartType = t.type.toDartType(format: t.format);
  final collection = t.wrappingCollections.isEmpty
      ? null
      : t.wrappingCollections.last;
  if (dartType == 'DateTime' && collection == null) {
    return '$value.toIso8601String()';
  }
  if (isPrimitiveTypeName(dartType)) return value;
  final serializer = _patchSerializer(dartType, partialUpdateClasses);
  if (collection == null) return '$value.$serializer()';
  final item = collection.itemIsNullable ? '?.' : '.';
  if (collection.isMap) {
    return '$value.map((key, value) => MapEntry(key, value$item$serializer()))';
  }
  return '$value.map((e) => e$item$serializer()).toList()';
}

/// The private constructor that lets the class body carry its own `toJson()`.
///
/// Freezed gives a class with no private constructor a concrete class that
/// *implements* it, so a method body written in the abstract class is never
/// inherited (the concrete class's `toJson()` wins, and was `{}` for a request).
/// With `const X._();` the concrete class *extends* it and inherits the body.
String _privateConstructor(String className) => '  const $className._();\n';

String _jsonFactories(
  String className,
  Map<String, Set<UniversalType>>? undiscriminatedUnionVariants, {
  required bool isUnion,
  Set<UniversalType>? presenceFields,
  Set<String> partialUpdateClasses = const {},
}) {
  if (undiscriminatedUnionVariants case final unionVariants?
      when unionVariants.isNotEmpty) {
    return '${_fromJsonUndiscriminatedUnion(className)}\n'
        '${_toJsonUndiscriminatedUnion(className, unionVariants)}';
  }

  // A presence-tracked request (`x-partial-update`) holds its value fields as
  // `Optional<T>`, which json_serializable cannot express (`includeToJson: false`),
  // so the serializer's own output has none of them: a rename sent through a
  // generated client was `{}`. See [_presenceToJson].
  final carriesPresence =
      presenceFields?.any(_isWrappableOptionalField) ?? false;

  // For discriminated unions, use stub - each variant implements toJson.
  // For regular classes, delegate to json_serializable-generated ToJson.
  final toJsonBody = isUnion
      ? 'Map<String, dynamic> toJson() => throw UnimplementedError();'
      : carriesPresence
      ? _presenceToJson(presenceFields!, partialUpdateClasses)
      : 'Map<String, dynamic> toJson() => _\$${className}ToJson(this as _$className);';

  final fromJson = presenceFields == null
      ? '  factory $className.fromJson(Map<String, Object?> json) => _\$${className}FromJson(json);'
      : _presenceFromJsonFactory(className, presenceFields);
  return '  \n'
      '  $toJsonBody\n'
      '$fromJson';
}

/// `fromJson` for a presence-tracked request: the inverse of `toNestedPatch()`.
///
/// A key present in [json] becomes `Optional(value)`, an explicit null included
/// (`Optional(null)`, a clear); an absent key stays `null`, so it is left
/// untouched. Keys the request doesn't declare are ignored, so the request
/// TYPE is still the whole boundary — the Dart analogue of the server's
/// `UpdateX.model_validate(data)` with `extra="ignore"`. This is what lets a
/// caller turn a stored document's JSON into the update of exactly the fields
/// the request may write: `UpdateXRequest.fromJson(model.toJson())`.
///
/// json_serializable can't decode `Optional<T>` (the fields are
/// `includeFromJson: false`), so it still decodes the plain operation fields
/// and `copyWith` adds the presence-tracked ones. Each is one call to the
/// runtime's `Optional.fromJsonKey(json, key, decode)`, which owns the
/// presence and null handling; only the per-type `decode` of a non-null value
/// is generated.
String _presenceFromJsonFactory(
  String className,
  Set<UniversalType> parameters,
) {
  final wrapped = parameters.where(_isWrappableOptionalField).toList();
  if (wrapped.isEmpty) {
    return '  factory $className.fromJson(Map<String, Object?> json) => _\$${className}FromJson(json);';
  }
  final arguments = wrapped
      .map((p) {
        final key = _wireKey(p);
        return "        ${p.name}: Optional.fromJsonKey(json, '$key', "
            "(v) => ${_fromJsonValueExpression(p, 'v')}),";
      })
      .join('\n');
  return '  factory $className.fromJson(Map<String, Object?> json) =>\n'
      '      _\$${className}FromJson(json).copyWith(\n'
      '$arguments\n'
      '      );';
}

/// Decodes the non-null JSON [value] of field [t] (`Optional.fromJsonKey`
/// handles null, so a clear survives). The inverse of [_patchValueExpression],
/// applied through every collection wrapper.
String _fromJsonValueExpression(UniversalType t, String value) {
  final baseType = t.type.toDartType(format: t.format);

  String decode(String v, int depth) {
    if (depth == t.wrappingCollections.length) {
      return _fromJsonElementExpression(baseType, v);
    }
    final collection = t.wrappingCollections[depth];
    final innerNullable =
        depth == t.wrappingCollections.length - 1 && collection.itemIsNullable;
    final element = 'e$depth';
    final inner = decode(element, depth + 1);
    final item = innerNullable ? '$element == null ? null : $inner' : inner;
    if (collection.isMap) {
      final keyType = t.mapKeyType;
      final key = keyType == null
          ? 'k$depth as String'
          : '$keyType.fromJson(k$depth as dynamic)';
      return '($v as Map).map((k$depth, $element) => MapEntry($key, $item))';
    }
    return '($v as List).map(($element) => $item).toList()';
  }

  return decode(value, 0);
}

/// Decodes one non-null element of Dart type [dartType]. A generated enum takes
/// its wire `String` and a model or nested request its `Map`, so both are
/// handed over as `dynamic` to the type's own `fromJson`.
String _fromJsonElementExpression(String dartType, String value) =>
    switch (dartType) {
      'int' => '($value as num).toInt()',
      'double' => '($value as num).toDouble()',
      'DateTime' => 'DateTime.parse($value as String)',
      'dynamic' || 'Object' => value,
      _ when isPrimitiveTypeName(dartType) => '$value as $dartType',
      _ => '$dartType.fromJson($value as dynamic)',
    };

String _fromJsonUndiscriminatedUnion(String className) =>
    '''

  factory $className.fromJson(Map<String, Object?> json) =>
      // TODO: Deserialization must be implemented by the user, because the OpenAPI specification did not provide a discriminator.
      // Use _\$\$$className<UnionName>ImplFromJson(json) to deserialize the union <UnionName>.
      throw UnimplementedError();
''';

String _toJsonUndiscriminatedUnion(
  String className,
  Map<String, Set<UniversalType>> undiscriminatedUnionVariants,
) {
  final cases = {
    for (final variant in undiscriminatedUnionVariants.keys)
      '        $className${variant.toPascal}() => _\$$className${variant.toPascal}ToJson(this as $className${variant.toPascal}),',
  };

  return '''
  Map<String, Object?> toJson() => switch (this) {
${cases.join('\n')}
      };''';
}

String _undiscriminatedUnionBody(
  String className,
  Map<String, Set<UniversalType>> variants,
) {
  final conversionMethods = variants.keys
      .map((variantName) {
        return '  $className${variantName.toPascal} to${variantName.toPascal}() => $className${variantName.toPascal}.fromJson(_json);';
      })
      .join('\n');

  return '''
  final Map<String, dynamic> _json;

  const $className(this._json);

  factory $className.fromJson(Map<String, dynamic> json) => $className(json);

  Map<String, dynamic> toJson() => _json;

$conversionMethods''';
}

String _generateUndiscriminatedVariantClasses(
  String className,
  Map<String, Set<UniversalType>> variants,
  bool includeIfNull,
) {
  return variants.entries
      .map((entry) {
        final variantName = entry.key;
        final properties = entry.value;
        final variantClassName = '$className${variantName.toPascal}';

        // Include @JsonKey annotation when jsonKey differs from name
        final fields = properties
            .map((prop) {
              return '${_jsonKeyForWrapper(prop)}  final ${prop.toSuitableType()} ${prop.name};';
            })
            .join('\n');

        final constructorParams = properties.isEmpty
            ? ''
            : '{\n${properties.map((prop) => '    required this.${prop.name},').join('\n')}\n  }';

        return '''

@JsonSerializable()
class $variantClassName {
$fields

  const $variantClassName($constructorParams);

  factory $variantClassName.fromJson(Map<String, Object?> json) =>
      _\$${variantClassName}FromJson(json);

  Map<String, Object?> toJson() => _\$${variantClassName}ToJson(this);
}''';
      })
      .join('\n');
}

String? _validationString(UniversalType type) {
  final sb = StringBuffer();
  if (type.min != null) {
    final numType = type.type == 'integer' ? int : double;
    final min = numType == int ? type.min?.toInt() : type.min;
    sb.write('  static const $numType ${type.name}Min = $min;\n');
  }

  if (type.max != null) {
    final numType = type.type == 'integer' ? int : double;
    final max = numType == int ? type.max?.toInt() : type.max;
    sb.write('  static const $numType ${type.name}Max = $max;\n');
  }

  if (type.minItems != null) {
    sb.write('  static const int ${type.name}MinItems = ${type.minItems};\n');
  }

  if (type.maxItems != null) {
    sb.write('  static const int ${type.name}MaxItems = ${type.maxItems};\n');
  }

  if (type.minLength != null) {
    sb.write('  static const int ${type.name}MinLength = ${type.minLength};\n');
  }

  if (type.maxLength != null) {
    sb.write('  static const int ${type.name}MaxLength = ${type.maxLength};\n');
  }

  if (type.pattern != null) {
    sb.write(
      '  static const String ${type.name}Pattern = r"${type.pattern}";\n',
    );
  }

  if (type.uniqueItems != null) {
    sb.write(
      '  static const bool ${type.name}UniqueItems = ${type.uniqueItems};\n',
    );
  }

  return sb.isEmpty ? null : sb.toString();
}

String _parametersToString(
  Set<UniversalType> parameters,
  bool includeIfNull,
  CustomMetadataConfig customMetadata, {
  bool wrapOptional = false,
}) {
  final sortedByRequired = Set<UniversalType>.from(
    parameters.sorted((a, b) => a.compareTo(b)),
  );
  return sortedByRequired.mapIndexed((i, e) {
    // Filter out auto-generated descriptions (normalization messages, conflict resolutions, etc.)
    final shouldShowDescription =
        e.description != null &&
        !e.description!.contains('Normalized from:') &&
        !e.description!.contains('The name has been replaced') &&
        !e.description!.contains('Name not received') &&
        !e.description!.contains('Incorrect name has been replaced');

    final description = shouldShowDescription ? e.description : null;

    // Presence-tracking wrap for a value field of a partial-update request.
    final wrap = wrapOptional && _isWrappableOptionalField(e);
    final renderedType = wrap ? _optionalFieldType(e) : _freezedSuitableType(e);

    return '\n${descriptionComment(description, tab: '    ')}'
        '${_customAnnotations(e, customMetadata)}'
        '${_jsonKey(e, includeIfNull, wrapOptional: wrap)}    ${_required(e)}'
        '$renderedType ${e.name},';
  }).join();
}

String _freezedSuitableType(UniversalType type) {
  final baseType = type.toSuitableType();

  if (!type.isRequired &&
      type.defaultValue == null &&
      !type.nullable &&
      !type.referencedNullable) {
    if (baseType.endsWith('?')) {
      return baseType;
    }
    if (baseType == 'dynamic') {
      return baseType;
    }
    return '$baseType?';
  }

  return baseType;
}

/// Simplified JsonKey for wrapper classes - only handles name mapping
String _jsonKeyForWrapper(UniversalType t) {
  if (t.jsonKey != null && t.name != t.jsonKey) {
    return "  @JsonKey(name: '${protectJsonKey(t.jsonKey)}')\n";
  }
  return '';
}

String _jsonKey(
  UniversalType t,
  bool includeIfNull, {
  bool wrapOptional = false,
}) {
  final sb = StringBuffer();
  final jsonKeyParams = <String, String?>{};

  // Presence-tracked Optional<T> value field: json_serializable cannot express
  // the absent/clear/set tri-state (null-omission collapses absent and clear)
  // and cannot (de)serialize Optional<T> generically, so the field is fully
  // excluded from it (includeToJson/includeFromJson: false). The generated
  // `toPatch()` is the authoritative serializer for these fields (the client
  // write-path patch); json_serializable's own output carries only the operation
  // (@Default) fields, so the class's `toJson()` adds the presence patch to it
  // (see [_jsonFactories]) and a retrofit @Body is complete. json_serializable skips these
  // fields on decode too; the generated `fromJson` adds them back with presence
  // tracking (a present key becomes `Optional`, an explicit null clears), making
  // it the inverse of `toNestedPatch()` — see [_presenceFromJsonFactory].
  if (wrapOptional) {
    if (t.jsonKey != null && t.name != t.jsonKey) {
      jsonKeyParams['name'] = "'${protectJsonKey(t.jsonKey)}'";
    }
    jsonKeyParams['includeToJson'] = 'false';
    jsonKeyParams['includeFromJson'] = 'false';
    sb.write(
      "    @JsonKey(${jsonKeyParams.entries.map((e) => '${e.key}: ${e.value}').join(',')})\n",
    );
    return sb.toString();
  }

  if (includeIfNull) {
    if (t.isRequired && (t.nullable || t.referencedNullable)) {
      jsonKeyParams['includeIfNull'] = 'true';
    } else if (!t.isRequired && (t.nullable || t.referencedNullable)) {
      jsonKeyParams['includeIfNull'] = 'false';
    }
  }

  if (t.jsonKey != null && t.name != t.jsonKey) {
    jsonKeyParams['name'] = "'${protectJsonKey(t.jsonKey)}'";
  }

  if ((t.format == 'binary' || t.format == 'byte') || t.type == 'Uint8List') {
    final isNullable = !t.isRequired && t.defaultValue == null;
    final isList =
        t.wrappingCollections.isNotEmpty &&
        t.wrappingCollections.first.collectionPrefix.startsWith('List<');

    if (isList) {
      if (isNullable) {
        jsonKeyParams['fromJson'] =
            '_Base64Converter.staticFromJsonListNullable';
        jsonKeyParams['toJson'] = '_Base64Converter.staticToJsonListNullable';
      } else {
        jsonKeyParams['fromJson'] = '_Base64Converter.staticFromJsonList';
        jsonKeyParams['toJson'] = '_Base64Converter.staticToJsonList';
      }
    } else {
      if (isNullable) {
        jsonKeyParams['fromJson'] = '_Base64Converter.staticFromJsonNullable';
        jsonKeyParams['toJson'] = '_Base64Converter.staticToJsonNullable';
      } else {
        jsonKeyParams['fromJson'] = '_Base64Converter.staticFromJson';
        jsonKeyParams['toJson'] = '_Base64Converter.staticToJson';
      }
    }
  }

  if (jsonKeyParams.isNotEmpty) {
    sb.write(
      "    @JsonKey(${jsonKeyParams.entries.map((e) => '${e.key}: ${e.value}').join(',')})\n",
    );
  }

  if (t.defaultValue != null) {
    sb.write('    @Default(${_defaultValue(t)})\n');
  }

  if (t.deprecated) {
    sb.write("    @Deprecated('This is marked as deprecated')\n");
  }

  return sb.toString();
}

/// return required if isRequired
String _required(UniversalType t) =>
    t.isRequired && t.defaultValue == null ? 'required ' : '';

/// return defaultValue if have
String _defaultValue(UniversalType t) {
  if (t.defaultValue == null) {
    return '';
  }

  final defaultValueStr = t.defaultValue.toString();

  if (t.enumType != null) {
    if (defaultValueStr.startsWith('[') && defaultValueStr.endsWith(']')) {
      final values = defaultValueStr
          .substring(1, defaultValueStr.length - 1)
          .split(',')
          .map((v) => v.trim())
          .where((v) => v.isNotEmpty)
          .map((v) => '${t.type}.${protectDefaultEnum(v)?.toCamel}')
          .join(', ');
      return 'const [$values]';
    }
    return '${t.type}.${protectDefaultEnum(t.defaultValue)?.toCamel}';
  }

  final protectedValue = protectDefaultValue(t.defaultValue, type: t.type);

  // Add const prefix for collections (arrays/maps) to make them compile-time constants
  if (t.wrappingCollections.isNotEmpty && protectedValue != null) {
    if (protectedValue.startsWith('[') || protectedValue.startsWith('{')) {
      return 'const $protectedValue';
    }
  }

  return '$protectedValue';
}

/// Filters out union imports for freezed classes to avoid circular dependencies
Set<String> _filterUnionImportsForFreezed(UniversalComponentClass dataClass) {
  final filteredImports = <String>{};

  // If this class has a discriminatorValue, it means it's part of a union and
  // shouldn't import the union file (to avoid circular dependencies)
  final shouldFilterUnionImports = dataClass.discriminatorValue != null;

  for (final import in dataClass.imports) {
    // If this is a model that's part of a union, skip union imports
    // Otherwise, allow all imports (including union imports for classes that use unions)
    final shouldSkip =
        shouldFilterUnionImports && import.toLowerCase().contains('union');

    if (!shouldSkip) {
      filteredImports.add(import);
    }
  }

  return filteredImports;
}

({bool hasScalar, bool hasNullable, bool hasList, bool hasListNullable})
_getBase64FieldTypes(
  Set<UniversalType> parameters, {
  Discriminator? discriminator,
}) {
  bool hasScalar = false;
  bool hasNullable = false;
  bool hasList = false;
  bool hasListNullable = false;

  // Check top-level parameters
  for (final param in parameters) {
    if ((param.format == 'binary' || param.format == 'byte') ||
        param.type == 'Uint8List') {
      final isNullable = !param.isRequired && param.defaultValue == null;
      final isList =
          param.wrappingCollections.isNotEmpty &&
          param.wrappingCollections.first.collectionPrefix.startsWith('List<');

      if (isList) {
        if (isNullable) {
          hasListNullable = true;
        } else {
          hasList = true;
        }
      } else {
        if (isNullable) {
          hasNullable = true;
        } else {
          hasScalar = true;
        }
      }
    }
  }

  // Also check discriminator variant parameters for union types
  if (discriminator != null) {
    for (final variantParams in discriminator.refProperties.values) {
      for (final param in variantParams) {
        if ((param.format == 'binary' || param.format == 'byte') ||
            param.type == 'Uint8List') {
          final isNullable = !param.isRequired && param.defaultValue == null;
          final isList =
              param.wrappingCollections.isNotEmpty &&
              param.wrappingCollections.first.collectionPrefix.startsWith(
                'List<',
              );

          if (isList) {
            if (isNullable) {
              hasListNullable = true;
            } else {
              hasList = true;
            }
          } else {
            if (isNullable) {
              hasNullable = true;
            } else {
              hasScalar = true;
            }
          }
        }
      }
    }
  }

  return (
    hasScalar: hasScalar,
    hasNullable: hasNullable,
    hasList: hasList,
    hasListNullable: hasListNullable,
  );
}

String _getDartCoreImports(
  Set<UniversalType> parameters, {
  Discriminator? discriminator,
}) {
  final imports = <String>[];

  final base64Types = _getBase64FieldTypes(
    parameters,
    discriminator: discriminator,
  );
  final hasAnyBase64 =
      base64Types.hasScalar ||
      base64Types.hasNullable ||
      base64Types.hasList ||
      base64Types.hasListNullable;

  if (hasAnyBase64) {
    imports.add("import 'dart:convert';");
    imports.add("import 'dart:typed_data';");
  }

  return imports.isEmpty ? '' : '${imports.join('\n')}\n';
}

/// The annotation [fieldConfig] contributes to [t], and the symbol that
/// annotation actually references — or null when it contributes nothing.
///
/// The symbol matters as much as the text: it is what the generated file must
/// `show` from the custom-metadata library. Resolving both here is what keeps
/// the emitted annotations and the import's `show` list from drifting — deriving
/// the list from the *config* instead produced two failure modes at once:
/// showing `valueSource` (the plain symbol of a templated config, which is never
/// emitted and does not exist -> `undefined_shown_name`) and showing symbols no
/// field in the file uses (-> `unused_shown_name`).
({String annotation, String symbol})? _customAnnotationFor(
  UniversalType t,
  CustomMetadataField fieldConfig,
) {
  final metadataValue = t.customMetadata[fieldConfig.name];
  if (metadataValue == null) return null;

  // A templated config renders the CLASS form (`@ValueSource('...')`), so the
  // class name is the symbol. Note the `!= true` guard: a templated config whose
  // value is boolean `true` falls through to the plain form below, and then the
  // plain symbol genuinely is the one used.
  if (fieldConfig.annotationTemplate != null && metadataValue != true) {
    final template = fieldConfig.annotationTemplate!;
    final match = RegExp(r'@([A-Z][a-zA-Z0-9]*)').firstMatch(template);
    return (
      annotation: template.replaceAll('{value}', metadataValue.toString()),
      // A template with no `@ClassName` has no symbol to show; '' is filtered out
      // by the caller rather than emitting an unresolvable name.
      symbol: match?.group(1) ?? '',
    );
  }

  return (
    annotation: fieldConfig.annotation,
    symbol: fieldConfig.annotation.replaceFirst('@', ''),
  );
}

/// Generate custom annotations for a field based on custom metadata
String _customAnnotations(
  UniversalType t,
  CustomMetadataConfig customMetadata,
) {
  if (!customMetadata.isActive || t.customMetadata.isEmpty) {
    return '';
  }

  final buffer = StringBuffer();

  for (final fieldConfig in customMetadata.fields) {
    final rendered = _customAnnotationFor(t, fieldConfig);
    if (rendered != null) buffer.write('    ${rendered.annotation}\n');
  }

  return buffer.toString();
}

/// A wrappable value field of a partial-update request: optional (not required)
/// with no schema default. Operation fields (`@Default(...)`) and required
/// fields keep their plain type — presence tracking is meaningless for them.
bool _isWrappableOptionalField(UniversalType t) =>
    !t.isRequired && t.defaultValue == null;

/// The non-null inner type Optional wraps (strip one trailing `?`).
String _optionalInnerType(UniversalType t) {
  final base = _freezedSuitableType(t);
  return base.endsWith('?') ? base.substring(0, base.length - 1) : base;
}

/// The rendered field type for a wrapped value field: `Optional<T>?`.
String _optionalFieldType(UniversalType t) =>
    'Optional<${_optionalInnerType(t)}>?';

/// The wire (JSON) key for a field — what the stored document and patch use.
String _wireKey(UniversalType t) {
  final key = t.jsonKey ?? t.name ?? '';
  return protectJsonKey(key) ?? key;
}

/// The `show`-scoped import for the Optional value type + its json helpers,
/// reusing the custom-metadata import path (the consumer's model barrel).
String _optionalImportDirective(String? importPath) {
  if (importPath == null || importPath.trim().isEmpty) {
    throw StateError(
      "Config parameter 'converter_hydrated_model_prefix' is required to "
      'generate Optional<T> update-request fields.',
    );
  }
  return "import '${importPath.trim()}' show Optional;\n";
}

/// The expression that turns a present `Optional<T>`'s value into a **storable**
/// JSON value for `toPatch()`.
///
/// A patch is handed straight to the persistence layer, which stores raw JSON. A
/// primitive passes through, but a generated **enum** or **model** must be converted
/// first: Couchbase Lite's `CblConversions.convertToCblObject` accepts only
/// `String | num | bool | null | Map | Iterable | DateTime | Uint8List`
/// and throws `ArgumentError('cannot be stored in a Couchbase Lite Document')` on
/// anything else. Emitting the raw object (the behaviour before 2026-07-25) made every
/// managed/update write carrying a nested typed value or an enum a runtime crash — see
/// `docs/plans/managed-request-superset.md` D5.
///
/// *Which* converter depends on the type — see [_patchSerializer]. A nested
/// partial-update request patches with `toNestedPatch()`; everything else uses `toJson()`.
/// Using `toJson()` for both (the behaviour before 2026-07-26) silently wrote `{}` for
/// the former — `docs/plans/managed-request-superset.md` D5a.
///
/// `DateTime` is deliberately treated as a primitive: CBL converts it itself
/// (`toIso8601String()`), and `DateTime` has no `toJson()`.
String _patchValueExpression(
  UniversalType t,
  Set<String> partialUpdateClasses,
) {
  final value = 'this.${t.name}!.value';
  // `UniversalType.type` is the RAW OpenAPI type ("string", "integer", …), not the
  // Dart one — map it first, or every primitive is mistaken for a model and gets a
  // `.toJson()` that does not compile. For a `$ref` this is the schema/class name,
  // which is what `_patchSerializer` needs.
  final dartType = t.type.toDartType(format: t.format);
  if (isPrimitiveTypeName(dartType)) return value;

  final serializer = _patchSerializer(dartType, partialUpdateClasses);

  // Collections wrap the element type; convert element-wise. Only the innermost
  // (last) wrapper matters here — nested collections of models do not occur in the
  // generated request surface, and a Map's values are converted the same way.
  //
  // `Optional<T>.value` is always `T?` (null = clear), so the OUTER access is always
  // null-aware. The ELEMENT access must not be unless the collection actually holds
  // nullable items, or the analyzer flags `invalid_null_aware_operator`.
  final collection = t.wrappingCollections.isEmpty
      ? null
      : t.wrappingCollections.last;
  if (collection == null) return '$value?.$serializer()';
  final item = collection.itemIsNullable ? '?.' : '.';
  if (collection.isMap) {
    return '$value?.map((key, value) => MapEntry(key, value$item$serializer()))';
  }
  return '$value?.map((e) => e$item$serializer()).toList()';
}

/// The serializer that converts a nested value into its patch representation.
///
/// A nested **partial-update request** is presence-tracked exactly like the request
/// enclosing it: every one of its value fields is `Optional<T>` and carries
/// `includeToJson: false`, so json_serializable emits
/// `Map<String, dynamic> _$XToJson(...) => <String, dynamic>{};` — a literal empty map.
/// Calling `toJson()` on it therefore writes `{}` and BLANKS the nested field instead
/// of patching it, silently and with no analyzer complaint. `toPatch()` is its
/// authoritative serializer, for the same reason it is the enclosing request's.
///
/// It uses `toNestedPatch()`, not `toPatch()`: inside a whole-list rewrite an element's
/// `id` is that element's identity, and dropping it would regenerate list identity on
/// every update. See [_generateToPatchExtension].
///
/// Everything else — a generated enum, a plain model — has a real `toJson()`.
///
/// The rule reads [partialUpdateClasses], the same set that decides which classes
/// GET a `toPatch()`, so the two can never disagree: a type is serialized as a patch
/// iff the generator gave it one.
String _patchSerializer(String dartType, Set<String> partialUpdateClasses) =>
    partialUpdateClasses.contains(dartType.toPascal)
    ? 'toNestedPatch'
    : 'toJson';

/// Generates a `toPatch()` extension: the sparse presence patch built from the
/// *present* Optionals only (keeping an explicit null as a clear) — the Dart
/// analogue of `model_dump(exclude_unset=True)`, consumed by
/// `BaseDao.applyUpdate`. Operation (`@Default`) fields are intentionally
/// excluded: they are backend commands, not stored document fields. See
/// docs/plans/client-write-path-enforcement.md G1.2.
///
/// `toPatch()` drops a top-level `id`: on a document-level request it is the
/// **correlation key** naming the document to update, never a value to write. It is
/// the client analogue of the server's `build_update_patch`, which strips it too.
/// `toNestedPatch()` keeps it, because a nested request's `id` is the identity of a
/// list element. A parent therefore serializes its children with `toNestedPatch()`.
/// See novus docs/plans/client-write-path-enforcement.md G19.5.
String _generateToPatchExtension(
  String className,
  Set<UniversalType> parameters, {
  required Set<String> partialUpdateClasses,
  Set<String> discriminatorKeys = const {},
}) {
  // A union leaf's discriminator (`type`) is a plain defaulted field, not a
  // presence-tracked one, so the nested patch writes it unconditionally:
  // without it a union element in a replaced list can't be decoded again. The
  // document-level `toPatch()` drops it, like `id`: the stored document already
  // says what it is, and a mismatched request must not change that.
  final discriminatorFields = parameters
      .where(
        (p) =>
            !_isWrappableOptionalField(p) &&
            discriminatorKeys.contains(_wireKey(p)),
      )
      .toList();
  final discriminatorLines = discriminatorFields.map(
    (p) => "    patch['${_wireKey(p)}'] = this.${p.name};",
  );
  // `this.` qualifies every field access: a bare field name (e.g. `deprecated`)
  // can collide with a dart:core top-level constant and resolve to it instead.
  final lines = [
    ...discriminatorLines,
    ...parameters
        .where(_isWrappableOptionalField)
        .map(
          (p) =>
              "    if (this.${p.name} != null) { patch['${_wireKey(p)}'] = ${_patchValueExpression(p, partialUpdateClasses)}; }",
        ),
  ].join('\n');
  final hasId = parameters
      .where(_isWrappableOptionalField)
      .any((p) => _wireKey(p) == 'id');
  final dropId = [
    if (hasId) "..remove('id')",
    for (final p in discriminatorFields) "..remove('${_wireKey(p)}')",
  ].join();
  return '''
extension ${className}PatchX on $className {
  /// The sparse update patch: only the fields explicitly set (present
  /// Optionals), keeping an explicit null as a clear. The Dart analogue of
  /// `model_dump(exclude_unset=True)`; consumed by `BaseDao.applyUpdate`.
  Map<String, dynamic> toPatch() => toNestedPatch()$dropId;

  /// As [toPatch], keeping `id` for a value nested inside another patch, where it
  /// is the identity of a list element.
  Map<String, dynamic> toNestedPatch() {
    final patch = <String, dynamic>{};
$lines
    return patch;
  }
}
''';
}

/// Generates a merge() extension method that creates a new instance by copying
/// all fields from another instance using Freezed's copyWith().
///
/// This must be an extension rather than a class method because Freezed 3.x
/// generates the concrete class (_ClassName) with "implements" instead of "extends",
/// meaning any method added to the abstract class body must be re-implemented
/// in the generated concrete class (which we cannot modify).
String _generateMergeExtension(
  String className,
  Set<UniversalType> parameters, {
  bool wrapOptional = false,
}) {
  // Freezed doesn't generate copyWith() for classes with zero fields,
  // so skip the merge extension entirely for empty classes.
  if (parameters.isEmpty) return '';

  final copyWithParams = parameters
      .map((param) {
        final name = param.name;
        // Presence-aware for wrapped fields: `other` wins only where it is
        // present (an absent Optional must not clobber this instance's value).
        // `this.` qualifies the fallback: a bare field name (e.g. `deprecated`)
        // can collide with a dart:core top-level constant.
        if (wrapOptional && _isWrappableOptionalField(param)) {
          return '      $name: other.$name ?? this.$name,';
        }
        return '      $name: other.$name,';
      })
      .join('\n');

  return '''
extension ${className}MergeX on $className {
  /// Returns a new [$className] that is a combination of this instance and the
  /// given [other] instance. All fields from [other] are copied to the new instance.
  $className merge($className other) {
    return copyWith(
$copyWithParams
    );
  }
}
''';
}

String _base64ConverterClass({
  required bool hasScalar,
  required bool hasNullable,
  required bool hasList,
  required bool hasListNullable,
}) {
  final methods = <String>[];

  methods.add('  const _Base64Converter();');
  methods.add('');
  methods.add('  static const instance = _Base64Converter();');

  if (hasScalar) {
    methods.add('');
    methods.add(
      '  static Uint8List staticFromJson(String json) => instance.fromJson(json);',
    );
    methods.add('');
    methods.add(
      '  static String staticToJson(Uint8List object) => instance.toJson(object);',
    );
  }

  if (hasNullable) {
    methods.add('');
    methods.add(
      '  static Uint8List? staticFromJsonNullable(String? json) => json == null ? null : instance.fromJson(json);',
    );
    methods.add('');
    methods.add(
      '  static String? staticToJsonNullable(Uint8List? object) => object == null ? null : instance.toJson(object);',
    );
  }

  if (hasList) {
    methods.add('');
    methods.add(
      '  static List<Uint8List> staticFromJsonList(List<dynamic> json) => json.map((e) => instance.fromJson(e as String)).toList();',
    );
    methods.add('');
    methods.add(
      '  static List<String> staticToJsonList(List<Uint8List> object) => object.map((e) => instance.toJson(e)).toList();',
    );
  }

  if (hasListNullable) {
    methods.add('');
    methods.add(
      '  static List<Uint8List>? staticFromJsonListNullable(List<dynamic>? json) => json?.map((e) => instance.fromJson(e as String)).toList();',
    );
    methods.add('');
    methods.add(
      '  static List<String>? staticToJsonListNullable(List<Uint8List>? object) => object?.map((e) => instance.toJson(e)).toList();',
    );
  }

  return '''
class _Base64Converter implements JsonConverter<Uint8List, String> {
${methods.join('\n')}

  @override
  Uint8List fromJson(String json) => base64Decode(json);

  @override
  String toJson(Uint8List object) => base64Encode(object);
}''';
}
