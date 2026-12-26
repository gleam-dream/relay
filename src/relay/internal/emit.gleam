//// Emission helpers for the events in `relay/telemetry`.

import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option}
import json/blueprint/codec
import relay/telemetry
import sinal
import sinal/correlation.{type Correlation}

pub fn frame_rejected(
  exchange_id: Int,
  problem: telemetry.FrameProblem,
  listener: Option(String),
) -> Nil {
  sinal.emit(
    telemetry.frame_rejected_event(),
    Nil,
    telemetry.FrameRejectedMeta(exchange_id:, problem:, listener:),
  )
}

pub fn request_admitted(
  exchange_id: Int,
  method: String,
  correlation: Correlation,
  listener: Option(String),
) -> Nil {
  sinal.emit(
    telemetry.request_admitted_event(),
    Nil,
    telemetry.RequestAdmittedMeta(
      exchange_id:,
      method:,
      correlation:,
      listener:,
    ),
  )
}

pub fn invocation_started(meta: telemetry.InvocationStartedMeta) -> Nil {
  sinal.emit(telemetry.invocation_started_event(), Nil, meta)
}

pub fn invocation_completed(
  duration_ms: Int,
  meta: telemetry.InvocationCompletedMeta,
) -> Nil {
  sinal.emit(
    telemetry.invocation_completed_event(),
    telemetry.InvocationCompletedMeasurements(duration_ms:),
    meta,
  )
}

pub fn invocation_cancelled(meta: telemetry.InvocationCancelledMeta) -> Nil {
  sinal.emit(telemetry.invocation_cancelled_event(), Nil, meta)
}

pub fn invocation_crashed(meta: telemetry.InvocationCrashedMeta) -> Nil {
  sinal.emit(telemetry.invocation_crashed_event(), Nil, meta)
}

pub fn exchange_closed(
  exchange_id: Int,
  correlation: Correlation,
  listener: Option(String),
) -> Nil {
  sinal.emit(
    telemetry.exchange_closed_event(),
    Nil,
    telemetry.ExchangeClosedMeta(exchange_id:, correlation:, listener:),
  )
}

pub fn http_rejected(
  status: Int,
  reason: telemetry.RejectReason,
  correlation: Correlation,
  listener: Option(String),
) -> Nil {
  sinal.emit(
    telemetry.http_rejected_event(),
    Nil,
    telemetry.HttpRejectedMeta(status:, reason:, correlation:, listener:),
  )
}

pub fn authorization_decided(
  verifier: String,
  decision: telemetry.Decision,
  correlation: Correlation,
  listener: Option(String),
) -> Nil {
  sinal.emit(
    telemetry.authorization_decided_event(),
    Nil,
    telemetry.AuthorizationDecidedMeta(
      verifier:,
      decision:,
      correlation:,
      listener:,
    ),
  )
}

pub fn client_call(duration_ms: Int, meta: telemetry.ClientCallMeta) -> Nil {
  sinal.emit(
    telemetry.client_call_event(),
    telemetry.ClientCallMeasurements(duration_ms:),
    meta,
  )
}

pub fn client_output_rejected(meta: telemetry.ClientOutputRejectedMeta) -> Nil {
  sinal.emit(telemetry.client_output_rejected_event(), Nil, meta)
}

pub fn client_tool_hidden(meta: telemetry.ClientToolHiddenMeta) -> Nil {
  sinal.emit(telemetry.client_tool_hidden_event(), Nil, meta)
}

pub fn arguments_rejected(
  error: codec.DecodeError,
  invocation_id: Int,
  tool: String,
  correlation: Correlation,
  listener: Option(String),
) -> Nil {
  sinal.emit(
    telemetry.arguments_rejected_event(),
    Nil,
    telemetry.ArgumentsRejectedMeta(
      invocation_id:,
      tool:,
      path: path_text(error.path),
      detail: codec.describe_decode_error(error),
      correlation:,
      listener:,
    ),
  )
}

// The JSON path Blueprint writes in its descriptions, such as `$["a"][0]`.
fn path_text(path: List(codec.PathSegment)) -> String {
  list.fold(path, "$", fn(text, segment) {
    case segment {
      codec.Field(name) ->
        text <> "[" <> json.to_string(json.string(name)) <> "]"
      codec.Index(index) -> text <> "[" <> int.to_string(index) <> "]"
    }
  })
}
