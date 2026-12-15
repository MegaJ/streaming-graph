use open_cypher::parse;
use serde::Serialize;
use std::io::{self, Read, Write};

#[derive(Serialize)]
struct SuccessResponse<'a> {
    ok: bool,
    ast: &'a open_cypher::ast::Program,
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
            Ok(parsed) => {
                let response = SuccessResponse {
                    ok: true,
                    ast: &parsed.program,
                };
                write_frame(&mut stdout, &response)?;
            }
            Err(errors) => {
                let primary = errors.diagnostics().first();
                let span = primary.map(|diagnostic| ErrorSpan {
                    start: diagnostic.primary_span.start,
                    end: diagnostic.primary_span.end,
                });
                let message = errors.to_string();
                write_error(&mut stdout, "syntax", message, span)?;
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
        error: ErrorDetail { message, kind, span },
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
