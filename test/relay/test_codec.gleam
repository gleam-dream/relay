//// Codec shapes the tests share.

import json/blueprint/codec.{type Codec}

/// An object with one required property `name` holding `inner`.
pub fn property(name: String, inner: Codec(a)) -> Codec(a) {
  use <- codec.record
  use value <- codec.field(name, inner, get: fn(value) { value })
  codec.build(value)
}

/// The input of a tool without arguments.
pub fn no_input() -> Codec(Nil) {
  codec.record(fn() { codec.build(fn(_) { Nil }) })
}
