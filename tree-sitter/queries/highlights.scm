; Comments
(comment) @comment

; Keywords
[
  "import"
  "export"
  "from"
  "type"
  "function"
  "const"
  "let"
  "if"
  "else"
  "match"
  "for"
  "in"
  "return"
] @keyword

(break_statement) @keyword
(continue_statement) @keyword

; Builtin / primitive types
(primitive_type) @type.builtin
(null_type) @type.builtin
(string_type "string" @type.builtin)

; User-defined types
(type_declaration
  name: (type_identifier) @type.definition)
(type_identifier) @type

; Functions
(function_declaration
  name: (identifier) @function)

(call_expression
  function: (identifier) @function.builtin
  (#any-of? @function.builtin "sender" "blockTime" "emit" "log" "reject" "mulDiv"))

(call_expression
  function: (identifier) @function)

(cast_expression
  type: (primitive_type) @type.builtin)

; Parameters & fields
(parameter
  name: (identifier) @variable.parameter)

(type_field
  name: (field_identifier) @property)

(record_field_initializer
  name: (field_identifier) @property)

(field_expression
  field: (field_identifier) @property)

; Variables
(variable_declaration
  name: (identifier) @variable)

(for_statement
  iterator: (identifier) @variable)

(identifier) @variable

; Literals
(string_literal) @string
(escape_sequence) @string.escape
(integer_literal) @number
(boolean_literal) @boolean
(null_literal) @constant.builtin

; Operators & punctuation
[
  "+"
  "-"
  "*"
  "/"
  "%"
  "!"
  "~"
  "&"
  "^"
  "|"
  "<<"
  ">>"
  "<"
  "<="
  ">"
  ">="
  "=="
  "!="
  "&&"
  "||"
  "="
  "+="
  "-="
  ".."
  "=>"
] @operator

[
  "("
  ")"
  "{"
  "}"
  "["
  "]"
] @punctuation.bracket

[
  ","
  ":"
  "."
] @punctuation.delimiter
