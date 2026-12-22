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

/// The headers a client sends with these arguments. An absent or null
/// argument has none, and neither has an annotation MCP does not allow: an
/// invalid or repeated header name, or a value or type other than string,
/// integer and boolean. Fails for an integer outside the range MCP allows.
pub fn encode(
  schema: Value,
  arguments: Value,
) -> Result(List(#(String, String)), String) {
  let parameters = annotated(schema, Some(arguments))
  parameters
  |> list.filter(fn(parameter) {
    is_token(string.drop_start(parameter.header, string.length(prefix)))
    && !allows_type(parameter.schema, "number")
    && list.count(parameters, fn(other) { other.header == parameter.header })
    == 1
  })
  |> list.try_map(fn(parameter) {
    use text <- result.map(case parameter.argument {
      Some(value.String(text)) -> Ok(Some(header_value.encode(text)))
      Some(value.Bool(True)) -> Ok(Some("true"))
      Some(value.Bool(False)) -> Ok(Some("false"))
      Some(value.Number(found)) -> integer(found, parameter.header)
      _ -> Ok(None)
    })
    option.map(text, fn(text) { #(parameter.header, text) })
  })
  |> result.map(option.values)
}

const max_safe_integer = 9_007_199_254_740_991

fn integer(
  found: number.Number,
  header: String,
) -> Result(Option(String), String) {
  // The allowed range has at most 16 digits.
  let whole =
    number.to_int(found, 16)
    |> result.replace_error(Nil)
    |> result.try(fn(whole) {
      case int.absolute_value(whole) <= max_safe_integer {
        True -> Ok(whole)
        False -> Error(Nil)
      }
    })
  case number.is_integer(found), whole {
    False, _ -> Ok(None)
    True, Ok(whole) -> Ok(Some(int.to_string(whole)))
    True, Error(Nil) ->
      Error(
        "the integer for the header "
        <> header
        <> " is outside -(2^53 - 1) to 2^53 - 1",
      )
  }
}

fn allows_type(schema: Value, name: String) -> Bool {
  case member(Some(schema), "type") {
    Some(value.String(found)) -> found == name
    Some(value.Array(found)) -> list.contains(found, value.String(name))
    _ -> False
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
