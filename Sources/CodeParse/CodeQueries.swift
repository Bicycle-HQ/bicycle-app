/// Adapted from each grammar's `queries/tags.scm`; Swift (no call patterns) and Kotlin (no tags.scm) are written here.
enum CodeQueries {
    static func source(_ grammar: CodeGrammar) -> String {
        switch grammar {
        case .swift: swift
        case .typescript, .tsx: typescript
        case .javascript: javascript
        case .python: python
        case .go: go
        case .rust: rust
        case .java: java
        case .kotlin: kotlin
        case .c: c
        case .cpp: cpp
        case .ruby: ruby
        }
    }

    static let swift = #"""
    (class_declaration declaration_kind: "extension" name: (user_type) @name) @definition.extension
    (class_declaration declaration_kind: ["class" "struct" "enum" "actor"] name: (type_identifier) @name) @definition.class
    (protocol_declaration name: (type_identifier) @name) @definition.interface
    (typealias_declaration name: (type_identifier) @name) @definition.type
    (function_declaration name: (simple_identifier) @name) @definition.function
    (protocol_function_declaration name: (simple_identifier) @name) @definition.function
    (init_declaration name: "init" @name) @definition.function
    (property_declaration name: (pattern bound_identifier: (simple_identifier) @name)) @definition.property
    (call_expression . (simple_identifier) @name) @reference.call
    (call_expression . (navigation_expression suffix: (navigation_suffix suffix: (simple_identifier) @name))) @reference.call
    (import_declaration (identifier) @name) @reference.import
    (inheritance_specifier inherits_from: (user_type (type_identifier) @name)) @reference.inherit
    """#

    static let javascriptCommon = #"""
    (function_declaration name: (identifier) @name) @definition.function
    (generator_function_declaration name: (identifier) @name) @definition.function
    (method_definition name: (property_identifier) @name) @definition.method
    (lexical_declaration (variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)])) @definition.function
    (variable_declaration (variable_declarator name: (identifier) @name value: [(arrow_function) (function_expression)])) @definition.function
    (program (lexical_declaration (variable_declarator name: (identifier) @name)) @definition.constant)
    (program (export_statement (lexical_declaration (variable_declarator name: (identifier) @name)) @definition.constant))
    (call_expression function: (identifier) @name) @reference.call
    (call_expression function: (member_expression property: (property_identifier) @name)) @reference.call
    (new_expression constructor: (identifier) @name) @reference.call
    (import_statement source: (string (string_fragment) @name)) @reference.import
    ((call_expression function: (identifier) @_require arguments: (arguments (string (string_fragment) @name))) @reference.import
      (#eq? @_require "require"))
    """#

    static let javascript = javascriptCommon + "\n" + #"""
    (class_declaration name: (identifier) @name) @definition.class
    (class_heritage (identifier) @name) @reference.inherit
    """#

    static let typescript = javascriptCommon + "\n" + #"""
    (class_declaration name: (type_identifier) @name) @definition.class
    (abstract_class_declaration name: (type_identifier) @name) @definition.class
    (interface_declaration name: (type_identifier) @name) @definition.interface
    (type_alias_declaration name: (type_identifier) @name) @definition.type
    (enum_declaration name: (identifier) @name) @definition.type
    (internal_module name: (identifier) @name) @definition.module
    (method_signature name: (property_identifier) @name) @definition.method
    (abstract_method_signature name: (property_identifier) @name) @definition.method
    (function_signature name: (identifier) @name) @definition.function
    (extends_clause value: (identifier) @name) @reference.inherit
    (implements_clause (type_identifier) @name) @reference.inherit
    (extends_type_clause type: (type_identifier) @name) @reference.inherit
    """#

    static let python = #"""
    (class_definition name: (identifier) @name) @definition.class
    (function_definition name: (identifier) @name) @definition.function
    (module (expression_statement (assignment left: (identifier) @name)) @definition.constant)
    (call function: (identifier) @name) @reference.call
    (call function: (attribute attribute: (identifier) @name)) @reference.call
    (import_statement name: (dotted_name) @name) @reference.import
    (import_statement name: (aliased_import name: (dotted_name) @name)) @reference.import
    (import_from_statement module_name: (dotted_name) @name) @reference.import
    (import_from_statement module_name: (relative_import) @name) @reference.import
    (class_definition superclasses: (argument_list (identifier) @name)) @reference.inherit
    (class_definition superclasses: (argument_list (attribute attribute: (identifier) @name))) @reference.inherit
    """#

    static let go = #"""
    (function_declaration name: (identifier) @name) @definition.function
    (method_declaration receiver: (parameter_list (parameter_declaration type: [(type_identifier) @container (pointer_type (type_identifier) @container) (generic_type type: (type_identifier) @container) (pointer_type (generic_type type: (type_identifier) @container))])) name: (field_identifier) @name) @definition.method
    (type_spec name: (type_identifier) @name) @definition.class
    (type_alias name: (type_identifier) @name) @definition.type
    (source_file (const_declaration (const_spec name: (identifier) @name)) @definition.constant)
    (source_file (var_declaration (var_spec name: (identifier) @name)) @definition.constant)
    (call_expression function: (identifier) @name) @reference.call
    (call_expression function: (selector_expression field: (field_identifier) @name)) @reference.call
    (import_spec path: (interpreted_string_literal) @name) @reference.import
    """#

    static let rust = #"""
    (struct_item name: (type_identifier) @name) @definition.class
    (enum_item name: (type_identifier) @name) @definition.class
    (union_item name: (type_identifier) @name) @definition.class
    (type_item name: (type_identifier) @name) @definition.type
    (trait_item name: (type_identifier) @name) @definition.interface
    (mod_item name: (identifier) @name) @definition.module
    (macro_definition name: (identifier) @name) @definition.macro
    (function_item name: (identifier) @name) @definition.function
    (function_signature_item name: (identifier) @name) @definition.function
    (const_item name: (identifier) @name) @definition.constant
    (static_item name: (identifier) @name) @definition.constant
    (impl_item type: (type_identifier) @name) @definition.impl
    (impl_item type: (generic_type type: (type_identifier) @name)) @definition.impl
    (call_expression function: (identifier) @name) @reference.call
    (call_expression function: (field_expression field: (field_identifier) @name)) @reference.call
    (call_expression function: (scoped_identifier name: (identifier) @name)) @reference.call
    (macro_invocation macro: (identifier) @name) @reference.call
    (impl_item trait: (type_identifier) @name) @reference.inherit
    (use_declaration argument: (_) @name) @reference.import
    """#

    static let java = #"""
    (class_declaration name: (identifier) @name) @definition.class
    (interface_declaration name: (identifier) @name) @definition.interface
    (enum_declaration name: (identifier) @name) @definition.class
    (record_declaration name: (identifier) @name) @definition.class
    (method_declaration name: (identifier) @name) @definition.method
    (constructor_declaration name: (identifier) @name) @definition.method
    (method_invocation name: (identifier) @name) @reference.call
    (object_creation_expression type: (type_identifier) @name) @reference.call
    (superclass (type_identifier) @name) @reference.inherit
    (super_interfaces (type_list (type_identifier) @name)) @reference.inherit
    (import_declaration (scoped_identifier) @name) @reference.import
    """#

    static let kotlin = #"""
    (class_declaration (type_identifier) @name) @definition.class
    (object_declaration (type_identifier) @name) @definition.class
    (type_alias (type_identifier) @name) @definition.type
    (function_declaration (simple_identifier) @name) @definition.function
    (call_expression . (simple_identifier) @name) @reference.call
    (call_expression . (navigation_expression (navigation_suffix (simple_identifier) @name))) @reference.call
    (import_header (identifier) @name) @reference.import
    (delegation_specifier (user_type (type_identifier) @name)) @reference.inherit
    (delegation_specifier (constructor_invocation (user_type (type_identifier) @name))) @reference.inherit
    """#

    static let cCommon = #"""
    (struct_specifier name: (type_identifier) @name body: (_)) @definition.class
    (union_specifier name: (type_identifier) @name body: (_)) @definition.class
    (enum_specifier name: (type_identifier) @name body: (_)) @definition.type
    (type_definition declarator: (type_identifier) @name) @definition.type
    (function_definition declarator: (function_declarator declarator: (identifier) @name)) @definition.function
    (function_definition declarator: (pointer_declarator declarator: (function_declarator declarator: (identifier) @name))) @definition.function
    (preproc_def name: (identifier) @name) @definition.constant
    (preproc_function_def name: (identifier) @name) @definition.macro
    (call_expression function: (identifier) @name) @reference.call
    (call_expression function: (field_expression field: (field_identifier) @name)) @reference.call
    (preproc_include path: (_) @name) @reference.import
    """#

    static let c = cCommon

    static let cpp = cCommon + "\n" + #"""
    (class_specifier name: (type_identifier) @name body: (_)) @definition.class
    (namespace_definition name: (namespace_identifier) @name) @definition.module
    (function_definition declarator: (function_declarator declarator: (field_identifier) @name)) @definition.method
    (function_definition declarator: (function_declarator declarator: (qualified_identifier scope: (_) @container name: (identifier) @name))) @definition.method
    (function_definition declarator: (function_declarator declarator: (qualified_identifier name: (qualified_identifier scope: (_) @container name: (identifier) @name)))) @definition.method
    (function_definition declarator: (reference_declarator (function_declarator declarator: (qualified_identifier scope: (_) @container name: (identifier) @name)))) @definition.method
    (function_definition declarator: (pointer_declarator (function_declarator declarator: (qualified_identifier scope: (_) @container name: (identifier) @name)))) @definition.method
    (call_expression function: (qualified_identifier name: (identifier) @name)) @reference.call
    (call_expression function: (template_function name: (identifier) @name)) @reference.call
    (new_expression type: (type_identifier) @name) @reference.call
    (base_class_clause (type_identifier) @name) @reference.inherit
    """#

    static let ruby = #"""
    (method name: (_) @name) @definition.method
    (singleton_method name: (_) @name) @definition.method
    (class name: [(constant) @name (scope_resolution name: (_) @name)]) @definition.class
    (module name: [(constant) @name (scope_resolution name: (_) @name)]) @definition.module
    (call method: (identifier) @name) @reference.call
    (class superclass: (superclass (constant) @name)) @reference.inherit
    (class superclass: (superclass (scope_resolution name: (constant) @name))) @reference.inherit
    ((call method: (identifier) @_require arguments: (argument_list (string (string_content) @name))) @reference.import
      (#match? @_require "^require(_relative)?$"))
    """#
}
