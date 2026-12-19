// cypher_ast_port: stdio JSON bridge for decypher.
// Protocol: 4-byte big-endian length-prefixed JSON packets (Elixir Port {packet,4}).
// Ops: {"op":"parse","query":...} and {"op":"analyze","query":...,"catalog":...}.
// Responds with {"ok":true,...} or {"ok":false,"error":{kind,message,span,...}}.
use decypher::sema::{Catalog, Signature};
use decypher::{parse, sema};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::io::{self, Read, Write};

#[derive(Deserialize)]
struct Request {
    #[serde(default = "default_op")]
    op: String,
    query: String,
    #[serde(default)]
    catalog: Option<CatalogSpec>,
}

fn default_op() -> String {
    "parse".to_string()
}

#[derive(Deserialize, Default)]
struct CatalogSpec {
    #[serde(default)]
    functions: Vec<FunctionSpec>,
    #[serde(default)]
    strict: bool,
}

#[derive(Deserialize)]
struct FunctionSpec {
    name: String,
    #[serde(default = "default_min_args")]
    min_args: usize,
    #[serde(default)]
    max_args: Option<usize>,
    #[serde(default)]
    aggregate: bool,
}

fn default_min_args() -> usize {
    0
}

#[derive(Serialize)]
struct SuccessResponse<'a> {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    ast: Option<&'a decypher::ast::Query>,
}

#[derive(Serialize)]
struct AnalyzeSuccessResponse {
    ok: bool,
}

#[derive(Serialize)]
struct ErrorSpan {
    start: usize,
    end: usize,
}

#[derive(Serialize)]
struct ErrorDetail {
    message: String,
    kind: String,
    span: Option<ErrorSpan>,
    #[serde(skip_serializing_if = "Option::is_none")]
    diagnostics: Option<Vec<DiagnosticDetail>>,
}

#[derive(Serialize)]
struct DiagnosticDetail {
    message: String,
    kind: String,
    span: Option<ErrorSpan>,
}

#[derive(Serialize)]
struct ErrorResponse {
    ok: bool,
    error: ErrorDetail,
}

fn main() -> io::Result<()> {
    let stdin = io::stdin();
    let mut stdin = stdin.lock();
    let stdout = io::stdout();
    let mut stdout = stdout.lock();

    loop {
        let mut length_buffer = [0u8; 4];
        match stdin.read_exact(&mut length_buffer) {
            Ok(()) => {}
            Err(error) if error.kind() == io::ErrorKind::UnexpectedEof => return Ok(()),
            Err(error) => return Err(error),
        }

        let length = u32::from_be_bytes(length_buffer) as usize;
        let mut payload_buffer = vec![0u8; length];
        stdin.read_exact(&mut payload_buffer)?;

        let payload_text = match String::from_utf8(payload_buffer) {
            Ok(text) => text,
            Err(error) => {
                write_error(&mut stdout, "invalid_utf8", error.to_string(), None, None)?;
                continue;
            }
        };

        let request = match parse_request(&payload_text) {
            Ok(request) => request,
            Err(error) => {
                write_error(&mut stdout, "internal", error, None, None)?;
                continue;
            }
        };

        match request.op.as_str() {
            "parse" => handle_parse(&mut stdout, &request.query)?,
            "analyze" => handle_analyze(
                &mut stdout,
                &request.query,
                request.catalog.unwrap_or_default(),
            )?,
            other => write_error(
                &mut stdout,
                "internal",
                format!("unsupported operation: {other}"),
                None,
                None,
            )?,
        }
    }
}

fn parse_request(payload_text: &str) -> Result<Request, String> {
    // Backward-compatible: raw query string payload => parse op.
    if !payload_text.trim_start().starts_with('{') {
        return Ok(Request {
            op: "parse".to_string(),
            query: payload_text.to_string(),
            catalog: None,
        });
    }

    let value: Value = serde_json::from_str(payload_text).map_err(|e| e.to_string())?;
    if value.get("op").is_none() && value.get("query").is_none() {
        // Not our request object; treat as raw query only if it's a plain string-like case.
        // But JSON object without op/query is invalid.
        return Err("request object must include query".to_string());
    }

    serde_json::from_value(value).map_err(|e| e.to_string())
}

fn handle_parse(stdout: &mut impl Write, query_text: &str) -> io::Result<()> {
    match parse(query_text) {
        Ok(query) => {
            let response = SuccessResponse {
                ok: true,
                ast: Some(&query),
            };
            write_frame(stdout, &response)
        }
        Err(error) => {
            let span = Some(ErrorSpan {
                start: error.span.start,
                end: error.span.end,
            });
            let kind = classify_error_kind(&error);
            write_error(stdout, kind, error.to_string(), span, None)
        }
    }
}

fn handle_analyze(
    stdout: &mut impl Write,
    query_text: &str,
    catalog_spec: CatalogSpec,
) -> io::Result<()> {
    let query = match parse(query_text) {
        Ok(query) => query,
        Err(error) => {
            let span = Some(ErrorSpan {
                start: error.span.start,
                end: error.span.end,
            });
            let kind = classify_error_kind(&error);
            return write_error(stdout, kind, error.to_string(), span, None);
        }
    };

    let catalog = match build_catalog(catalog_spec) {
        Ok(catalog) => catalog,
        Err(message) => return write_error(stdout, "unsupported", message, None, None),
    };

    match sema::analyze_with(&query, &catalog) {
        Ok(()) => write_frame(stdout, &AnalyzeSuccessResponse { ok: true }),
        Err(diagnostics) => {
            let details: Vec<DiagnosticDetail> = diagnostics
                .errors
                .iter()
                .map(|error| DiagnosticDetail {
                    message: error.to_string(),
                    kind: classify_error_kind(error).to_string(),
                    span: Some(ErrorSpan {
                        start: error.span.start,
                        end: error.span.end,
                    }),
                })
                .collect();

            let first = details.first();
            let message = first
                .map(|d| d.message.clone())
                .unwrap_or_else(|| "semantic analysis failed".to_string());
            let span = first.and_then(|d| {
                d.span.as_ref().map(|s| ErrorSpan {
                    start: s.start,
                    end: s.end,
                })
            });

            write_error(stdout, "semantic", message, span, Some(details))
        }
    }
}

fn build_catalog(spec: CatalogSpec) -> Result<Catalog, String> {
    let mut catalog = if spec.strict {
        Catalog::empty()
    } else {
        Catalog::default()
    };
    catalog.set_strict(spec.strict);

    for function in &spec.functions {
        catalog.register_function(&function.name, build_signature(function)?);
    }

    Ok(catalog)
}

// Builds the arity contract for one catalog function. Parameters are typed ANY,
// so only the argument count is enforced.
fn build_signature(function: &FunctionSpec) -> Result<Signature, String> {
    if function.aggregate {
        return Ok(with_optional_arguments(
            Signature::any().aggregate(),
            function,
        ));
    }

    match function.max_args {
        Some(max_args) => {
            let params = vec![decypher::ValueTypes::ANY; max_args];
            Ok(with_optional_arguments(Signature::new(&params), function))
        }
        // No bounds at all: explicitly variadic.
        None if function.min_args == 0 => Ok(Signature::any()),
        // decypher has no "at least N" signature, so reject instead of silently
        // skipping the arity check.
        None => Err(format!(
            "catalog function {} sets min_args without max_args; max_args is required to enforce arity",
            function.name
        )),
    }
}

fn with_optional_arguments(signature: Signature, function: &FunctionSpec) -> Signature {
    match function.max_args {
        Some(max_args) if max_args > function.min_args => {
            signature.optional(max_args - function.min_args)
        }
        _ => signature,
    }
}

fn classify_error_kind(error: &decypher::error::CypherError) -> &'static str {
    match &error.kind {
        decypher::error::ErrorKind::Unsupported { .. } => "unsupported",
        decypher::error::ErrorKind::Internal { .. } => "internal",
        decypher::error::ErrorKind::UnresolvedVariable { .. }
        | decypher::error::ErrorKind::RedeclaredVariable { .. }
        | decypher::error::ErrorKind::AggregationMix { .. }
        | decypher::error::ErrorKind::AggregateNotAllowed { .. }
        | decypher::error::ErrorKind::UnionColumnMismatch
        | decypher::error::ErrorKind::InvalidClauseComposition { .. }
        | decypher::error::ErrorKind::InvalidRelationshipPattern { .. }
        | decypher::error::ErrorKind::InvalidDeleteTarget
        | decypher::error::ErrorKind::InvalidPattern { .. }
        | decypher::error::ErrorKind::MissingAlias
        | decypher::error::ErrorKind::NoVariablesInScope
        | decypher::error::ErrorKind::InvalidSkipLimit { .. }
        | decypher::error::ErrorKind::InvalidParameterUse
        | decypher::error::ErrorKind::NonDeterministicAggregate
        | decypher::error::ErrorKind::InvalidArgumentType { .. }
        | decypher::error::ErrorKind::InvalidNumberOfArguments { .. }
        | decypher::error::ErrorKind::UnknownFunction { .. }
        | decypher::error::ErrorKind::ProcedureNotFound { .. }
        | decypher::error::ErrorKind::VariableTypeConflict { .. } => "semantic",
        _ => "syntax",
    }
}

fn write_error(
    stdout: &mut impl Write,
    kind: &str,
    message: String,
    span: Option<ErrorSpan>,
    diagnostics: Option<Vec<DiagnosticDetail>>,
) -> io::Result<()> {
    let response = ErrorResponse {
        ok: false,
        error: ErrorDetail {
            message,
            kind: kind.to_string(),
            span,
            diagnostics,
        },
    };
    write_frame(stdout, &response)
}

fn write_frame<T: Serialize>(stdout: &mut impl Write, value: &T) -> io::Result<()> {
    let payload = serde_json::to_vec(value).expect("response should serialize");
    let length = u32::try_from(payload.len()).expect("response too large");
    stdout.write_all(&length.to_be_bytes())?;
    stdout.write_all(&payload)?;
    stdout.flush()
}
