use decypher::parse;
use serde::Serialize;
use std::io::{self, Read, Write};

#[derive(Serialize)]
struct SuccessResponse<'a> {
    ok: bool,
    ast: &'a decypher::ast::Query,
}

#[derive(Serialize)]
struct ErrorSpan {
    start: usize,
    end: usize,
}

#[derive(Serialize)]
struct ErrorDetail<'a> {
    message: String,
    kind: &'a str,
    span: Option<ErrorSpan>,
}

#[derive(Serialize)]
struct ErrorResponse<'a> {
    ok: bool,
    error: ErrorDetail<'a>,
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
        let mut query_buffer = vec![0u8; length];
        stdin.read_exact(&mut query_buffer)?;

        let query_text = match String::from_utf8(query_buffer) {
            Ok(text) => text,
            Err(error) => {
                write_error(&mut stdout, "invalid_utf8", error.to_string(), None)?;
                continue;
            }
        };

        match parse(&query_text) {
            Ok(query) => {
                let response = SuccessResponse {
                    ok: true,
                    ast: &query,
                };
                write_frame(&mut stdout, &response)?;
            }
            Err(error) => {
                let span = Some(ErrorSpan {
                    start: error.span.start,
                    end: error.span.end,
                });
                let kind = match &error.kind {
                    decypher::error::ErrorKind::Unsupported { .. } => "unsupported",
                    decypher::error::ErrorKind::Internal { .. } => "internal",
                    _ => "syntax",
                };
                write_error(&mut stdout, kind, error.to_string(), span)?;
            }
        }
    }
}

fn write_error(
    stdout: &mut impl Write,
    kind: &str,
    message: String,
    span: Option<ErrorSpan>,
) -> io::Result<()> {
    let response = ErrorResponse {
        ok: false,
        error: ErrorDetail {
            message,
            kind,
            span,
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
