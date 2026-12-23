//// The tool arguments that MCP 2026-07-28 mirrors in `Mcp-Param-*` headers:
//// the ones whose input schema property declares `x-mcp-header`.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import json/blueprint/number
import json/blueprint/value.{type Value}
import relay/internal/header_value

/// One annotated property: its lowercase header name, its schema, and its
/// argument when the call has one.
pub type Parameter {
  Parameter(header: String, schema: Value, argument: Option(Value))
}

const prefix = "mcp-param-"

/// Every property that declares `x-mcp-header`, at any depth of `properties`.
pub fn annotated(schema: Value, argument: Option(Value)) -> List(Parameter) {
  case member(Some(schema), "properties") {
    Some(value.Object(properties)) ->
      list.flat_map(properties, fn(property) {
        let #(name, schema) = property
        let argument = member(argument, name)
        let nested = annotated(schema, argument)
        case member(Some(schema), "x-mcp-header") {
          Some(value.String(suffix)) -> [
            Parameter(prefix <> string.lowercase(suffix), schema, argument),
            ..nested
          ]
          _ -> nested
        }
      })
    _ -> []
  }
}

/// Whether the annotation names a header at all.
pub fn is_named(parameter: Parameter) -> Bool {
  parameter.header != prefix
}

/// This input schema with `x-mcp-header` set on the property that `path` names
/// from the root. Fails when there is no such property, when its type is behind
/// a `$ref`, and as `check` does.
pub fn annotate(
  schema: Value,
  path: List(String),
  header: String,
) -> Result(Value, String) {
  use annotated <- result.try(
    at_property(schema, path, fn(property) {
      case is_reference(value.Object(property)) {
        True -> Error("on a property whose type is behind a $ref")
        False ->
          Ok(list.key_set(property, "x-mcp-header", value.String(header)))
      }
    }),
  )
  check(annotated) |> result.replace(annotated)
}

// Whether a schema, or one of its alternatives, takes its type from elsewhere.
fn is_reference(schema: Value) -> Bool {
  member(Some(schema), "$ref") != None
  || ["anyOf", "oneOf", "allOf"]
  |> list.flat_map(schemas_of(schema, _))
  |> list.any(is_reference)
}

const missing = "on a property that the input schema does not have"

// Changes the members of the property schema that `path` names.
fn at_property(
  schema: Value,
  path: List(String),
  change: fn(List(#(String, Value))) -> Result(List(#(String, Value)), String),
) -> Result(Value, String) {
  case schema, path {
    value.Object(members), [name, ..rest] -> {
      use properties <- result.try(case list.key_find(members, "properties") {
        Ok(value.Object(properties)) -> Ok(properties)
        _ -> Error(missing)
      })
      use property <- result.try(
        list.key_find(properties, name) |> result.replace_error(missing),
      )
      use changed <- result.map(case rest, property {
        [], value.Object(members) -> change(members) |> result.map(value.Object)
        [], _ -> Error(missing)
        _, _ -> at_property(property, rest, change)
      })
      list.key_set(properties, name, changed)
      |> value.Object
      |> list.key_set(members, "properties", _)
      |> value.Object
    }
    _, _ -> Error(missing)
  }
}

/// Whether MCP allows every `x-mcp-header` annotation in this input schema.
/// The error says what is wrong. An HTTP client must not use such a tool.
pub fn check(schema: Value) -> Result(Nil, String) {
  use Nil <- result.try(check_names(schema, Root))
  let parameters = annotated(schema, None)
  use Nil <- result.try(
    list.try_each(parameters, fn(parameter) {
      case is_primitive(parameter.schema) {
        True -> Ok(Nil)
        False -> Error("on a property that is not a string, integer or boolean")
      }
    }),
  )
  let headers = list.map(parameters, fn(parameter) { parameter.header })
  case list.length(list.unique(headers)) == list.length(headers) {
    True -> Ok(Nil)
    False -> Error("with a header name that another property uses")
  }
}

/// Where a schema sits in its document. Only a property reached from the
/// root through `properties` alone may be annotated.
type Place {
  Root
  Property
  Elsewhere
}

fn check_names(schema: Value, place: Place) -> Result(Nil, String) {
  use Nil <- result.try(case member(Some(schema), "x-mcp-header"), place {
    None, _ -> Ok(Nil)
    Some(value.String(name)), Property ->
      case is_token(name) {
        True -> Ok(Nil)
        False -> Error("with a value that is not an HTTP header name")
      }
    Some(_), Property -> Error("with a value that is not a string")
    Some(_), _ ->
      Error("outside the properties reached through `properties` alone")
  })
  let below = case place {
    Root | Property -> Property
    Elsewhere -> Elsewhere
  }
  use Nil <- result.try(
    list.try_each(schemas_by_name(schema, "properties"), check_names(_, below)),
  )
  list.flat_map(keywords_by_name, schemas_by_name(schema, _))
  |> list.append(list.flat_map(keywords, schemas_of(schema, _)))
  |> list.try_each(check_names(_, Elsewhere))
}

// The JSON Schema keywords, other than `properties`, that hold schemas: one
// or a list of them, and an object of them. Every other member is data.
const keywords = [
  "items", "prefixItems", "additionalItems", "unevaluatedItems", "contains",
  "additionalProperties", "unevaluatedProperties", "propertyNames", "oneOf",
  "anyOf", "allOf", "not", "if", "then", "else", "contentSchema",
]

const keywords_by_name = [
  "patternProperties", "dependentSchemas", "dependencies", "$defs",
  "definitions",
]

fn schemas_of(schema: Value, keyword: String) -> List(Value) {
  case member(Some(schema), keyword) {
    Some(value.Array(schemas)) -> schemas
    Some(found) -> [found]
    None -> []
  }
}

fn schemas_by_name(schema: Value, keyword: String) -> List(Value) {
  case member(Some(schema), keyword) {
    Some(value.Object(schemas)) -> list.map(schemas, fn(entry) { entry.1 })
    _ -> []
  }
}

// MCP allows strings, integers and booleans, and gives `null` its own rule:
// no header. So `null` may join them but not stand alone. A schema that does
// not state its type gets the benefit of the doubt.
fn is_primitive(schema: Value) -> Bool {
  let types = stated_types(schema)
  !list.all(types, fn(found) { found == Some("null") })
  && list.all(types, fn(found) {
    case found {
      None -> True
      Some(name) ->
        list.contains(["string", "integer", "boolean", "null"], name)
    }
  })
}

// The types a schema admits, with `None` for a part that does not say.
fn stated_types(schema: Value) -> List(Option(String)) {
  let alternatives =
    list.append(schemas_of(schema, "anyOf"), schemas_of(schema, "oneOf"))
  case member(Some(schema), "type"), alternatives {
    Some(value.String(name)), _ -> [Some(name)]
    Some(value.Array(names)), _ ->
      list.map(names, fn(name) {
        case name {
          value.String(name) -> Some(name)
          _ -> None
        }
      })
    _, [] -> [None]
    _, _ -> list.flat_map(alternatives, stated_types)
  }
}

/// The headers a client sends with these arguments. An absent or null
/// argument has none. Fails when `check` does, and for an argument that has
/// no header form: one that is not a string, integer or boolean, or an
/// integer outside the range MCP allows.
pub fn encode(
  schema: Value,
  arguments: Value,
) -> Result(List(#(String, String)), String) {
  use Nil <- result.try(
    check(schema)
    |> result.map_error(fn(detail) {
      "the tool's input schema has an x-mcp-header annotation " <> detail
    }),
  )
  annotated(schema, Some(arguments))
  |> list.try_map(fn(parameter) {
    use text <- result.map(case parameter.argument {
      None | Some(value.Null) -> Ok(None)
      Some(value.String(text)) -> Ok(Some(header_value.encode(text)))
      Some(value.Bool(True)) -> Ok(Some("true"))
      Some(value.Bool(False)) -> Ok(Some("false"))
      Some(value.Number(found)) ->
        integer(found, parameter.header) |> result.map(Some)
      Some(value.Array(_)) | Some(value.Object(_)) ->
        Error(no_header_form(parameter.header))
    })
    option.map(text, fn(text) { #(parameter.header, text) })
  })
  |> result.map(option.values)
}

fn no_header_form(header: String) -> String {
  "the argument for the header "
  <> header
  <> " is not a string, a boolean or an integer from -(2^53 - 1) to 2^53 - 1"
}

const max_safe_integer = 9_007_199_254_740_991

fn integer(found: number.Number, header: String) -> Result(String, String) {
  // The allowed range has at most 16 digits.
  case number.to_int(found, 16) {
    Ok(whole) if whole <= max_safe_integer && whole >= -9_007_199_254_740_991 ->
      Ok(int.to_string(whole))
    _ -> Error(no_header_form(header))
  }
}

// An HTTP field name (RFC 9110 token).
fn is_token(name: String) -> Bool {
  name != ""
  && list.all(string.to_utf_codepoints(name), fn(codepoint) {
    let code = string.utf_codepoint_to_int(codepoint)
    code > 0x20
    && code < 0x7F
    && !string.contains(
      "\"(),/:;<=>?@[\\]{}",
      string.from_utf_codepoints([codepoint]),
    )
  })
}

fn member(container: Option(Value), name: String) -> Option(Value) {
  case container {
    Some(value.Object(members)) ->
      list.key_find(members, name) |> option.from_result
    _ -> None
  }
}
