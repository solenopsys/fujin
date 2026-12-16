/// <reference types="tree-sitter-cli/dsl" />
// @ts-check

/**
 * Clean Tree-sitter grammar for the Fujin (.fjc) smart-contract language.
 * Matches docs/lang/{README,values,functions,contracts}.md and tools/fujin/ast.
 */

const PREC = {
  OR: 1,
  AND: 2,
  EQUALITY: 3,
  COMPARE: 4,
  BIT_OR: 5,
  BIT_XOR: 6,
  BIT_AND: 7,
  SHIFT: 8,
  ADD: 9,
  MUL: 10,
  UNARY: 11,
  POSTFIX: 12,
};

module.exports = grammar({
  name: "fujin",

  extras: ($) => [/[ \t\r\n]/, $.comment],

  word: ($) => $.identifier,

  rules: {
    source_file: ($) => repeat($._top_level_declaration),

    comment: (_) => token(seq("//", /[^\n]*/)),

    _top_level_declaration: ($) =>
      choice(
        $.import_declaration,
        $.type_declaration,
        $.function_declaration,
      ),

    // --- Imports ---

    import_declaration: ($) =>
      seq(
        "import",
        "{",
        optional(seq(commaSep1($.identifier), optional(","))),
        "}",
        "from",
        field("source", $.string_literal),
      ),

    // --- Type declarations ---

    type_declaration: ($) =>
      seq(
        optional("export"),
        "type",
        field("name", $._type_identifier),
        "=",
        field("value", $._type),
      ),

    _type: ($) => choice($.union_type, $._primary_type),

    union_type: ($) =>
      prec.left(
        seq(
          $._primary_type,
          repeat1(seq("|", $._primary_type)),
        ),
      ),

    _primary_type: ($) =>
      choice(
        $.primitive_type,
        $.string_type,
        $.array_type,
        $.record_type,
        $.null_type,
        $.string_literal,
        $._type_identifier,
      ),

    primitive_type: (_) =>
      choice(
        "u8",
        "u16",
        "u32",
        "u64",
        "u128",
        "i8",
        "i16",
        "i32",
        "i64",
        "i128",
        "bool",
        "Address",
      ),

    string_type: ($) =>
      seq(
        "string",
        "[",
        field("capacity", $.integer_literal),
        "]",
      ),

    array_type: ($) =>
      prec(
        1,
        seq(
          field("element", choice($.primitive_type, $._type_identifier, $.string_type, $.record_type)),
          "[",
          field("length", $.integer_literal),
          "]",
        ),
      ),

    null_type: (_) => "null",

    record_type: ($) =>
      seq(
        "{",
        repeat(seq($.type_field, optional(","))),
        "}",
      ),

    type_field: ($) =>
      seq(
        field("name", $._field_identifier),
        ":",
        field("type", $._type),
      ),

    // --- Functions ---

    function_declaration: ($) =>
      seq(
        optional("export"),
        "function",
        field("name", $.identifier),
        field("parameters", $.parameter_list),
        optional(seq(":", field("return_type", $._type))),
        field("body", $.block),
      ),

    parameter_list: ($) =>
      seq(
        "(",
        optional(seq(commaSep1($.parameter), optional(","))),
        ")",
      ),

    parameter: ($) =>
      seq(
        field("name", $.identifier),
        ":",
        field("type", $._type),
      ),

    // --- Statements ---

    block: ($) => seq("{", repeat($._statement), "}"),

    _statement: ($) =>
      choice(
        $.variable_declaration,
        $.if_statement,
        $.match_statement,
        $.for_statement,
        $.return_statement,
        $.break_statement,
        $.continue_statement,
        $.assignment_statement,
        $.expression_statement,
      ),

    variable_declaration: ($) =>
      seq(
        field("kind", choice("const", "let")),
        field("name", $.identifier),
        optional(seq(":", field("type", $._type))),
        "=",
        field("value", $._expression),
      ),

    if_statement: ($) =>
      seq(
        "if",
        "(",
        field("condition", $._expression),
        ")",
        field("consequence", $.block),
        optional(
          seq(
            "else",
            field("alternative", choice($.if_statement, $.block)),
          ),
        ),
      ),

    match_statement: ($) =>
      seq(
        "match",
        "(",
        field("subject", $._expression),
        ")",
        "{",
        repeat(seq($.match_arm, optional(","))),
        "}",
      ),

    match_arm: ($) =>
      seq(
        field("tag", $.string_literal),
        "=>",
        field("body", $.block),
      ),

    for_statement: ($) =>
      seq(
        "for",
        "(",
        field("iterator", $.identifier),
        "in",
        field("start", $._expression),
        "..",
        field("end", $._expression),
        ")",
        field("body", $.block),
      ),

    return_statement: ($) =>
      prec.right(seq("return", optional(field("value", $._expression)))),

    break_statement: (_) => "break",
    continue_statement: (_) => "continue",

    assignment_statement: ($) =>
      seq(
        field("left", choice($.identifier, $.field_expression, $.index_expression)),
        field("operator", choice("=", "+=", "-=")),
        field("right", $._expression),
      ),

    expression_statement: ($) => $._expression,

    // --- Expressions ---

    _expression: ($) =>
      choice(
        $.integer_literal,
        $.boolean_literal,
        $.string_literal,
        $.null_literal,
        $.identifier,
        $.parenthesized_expression,
        $.array_literal,
        $.record_literal,
        $.field_expression,
        $.index_expression,
        $.call_expression,
        $.cast_expression,
        $.unary_expression,
        $.binary_expression,
      ),

    parenthesized_expression: ($) => seq("(", $._expression, ")"),

    array_literal: ($) =>
      seq(
        "[",
        optional(seq(commaSep1($._expression), optional(","))),
        "]",
      ),

    record_literal: ($) =>
      seq(
        "{",
        optional(seq(commaSep1($.record_field_initializer), optional(","))),
        "}",
      ),

    record_field_initializer: ($) =>
      seq(
        field("name", $._field_identifier),
        ":",
        field("value", $._expression),
      ),

    field_expression: ($) =>
      prec.left(
        PREC.POSTFIX,
        seq(
          field("object", $._expression),
          ".",
          field("field", $._field_identifier),
        ),
      ),

    index_expression: ($) =>
      prec.left(
        PREC.POSTFIX,
        seq(
          field("object", $._expression),
          "[",
          field("index", $._expression),
          "]",
        ),
      ),

    call_expression: ($) =>
      prec.left(
        PREC.POSTFIX,
        seq(
          field("function", $.identifier),
          field("arguments", $.argument_list),
        ),
      ),

    cast_expression: ($) =>
      prec.left(
        PREC.POSTFIX,
        seq(
          field("type", $.primitive_type),
          "(",
          field("value", $._expression),
          ")",
        ),
      ),

    argument_list: ($) =>
      seq(
        "(",
        optional(seq(commaSep1($._expression), optional(","))),
        ")",
      ),

    unary_expression: ($) =>
      prec.right(
        PREC.UNARY,
        seq(
          field("operator", choice("!", "~", "-")),
          field("operand", $._expression),
        ),
      ),

    binary_expression: ($) =>
      choice(
        prec.left(PREC.MUL, seq(field("left", $._expression), field("operator", choice("*", "/", "%")), field("right", $._expression))),
        prec.left(PREC.ADD, seq(field("left", $._expression), field("operator", choice("+", "-")), field("right", $._expression))),
        prec.left(PREC.SHIFT, seq(field("left", $._expression), field("operator", choice("<<", ">>")), field("right", $._expression))),
        prec.left(PREC.BIT_AND, seq(field("left", $._expression), field("operator", "&"), field("right", $._expression))),
        prec.left(PREC.BIT_XOR, seq(field("left", $._expression), field("operator", "^"), field("right", $._expression))),
        prec.left(PREC.BIT_OR, seq(field("left", $._expression), field("operator", "|"), field("right", $._expression))),
        prec.left(PREC.COMPARE, seq(field("left", $._expression), field("operator", choice("<", "<=", ">", ">=")), field("right", $._expression))),
        prec.left(PREC.EQUALITY, seq(field("left", $._expression), field("operator", choice("==", "!=")), field("right", $._expression))),
        prec.left(PREC.AND, seq(field("left", $._expression), field("operator", "&&"), field("right", $._expression))),
        prec.left(PREC.OR, seq(field("left", $._expression), field("operator", "||"), field("right", $._expression))),
      ),

    // --- Tokens ---

    integer_literal: (_) =>
      token(choice(/0[xX][0-9a-fA-F]+/, /0[bB][01]+/, /[0-9]+/)),

    boolean_literal: (_) => choice("true", "false"),

    null_literal: (_) => "null",

    string_literal: ($) =>
      seq(
        '"',
        repeat(choice($.escape_sequence, /[^"\\\n]+/)),
        '"',
      ),

    escape_sequence: (_) => token.immediate(/\\["\\nrt0]/),

    identifier: (_) => /[A-Za-z_][A-Za-z0-9_]*/,
    _type_identifier: ($) => alias($.identifier, $.type_identifier),
    _field_identifier: ($) => alias($.identifier, $.field_identifier),
  },
});

function commaSep1(rule) {
  return seq(rule, repeat(seq(",", rule)));
}
