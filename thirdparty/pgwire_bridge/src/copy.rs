use async_trait::async_trait;
use bytes::Bytes;
use futures::{Sink, stream};
use pgwire::api::ClientInfo;
use pgwire::api::copy::CopyHandler;
use pgwire::api::query::send_execution_response;
use pgwire::api::results::{CopyResponse, Response, Tag};
use pgwire::error::{PgWireError, PgWireResult};
use pgwire::messages::PgWireBackendMessage;
use pgwire::messages::copy::{CopyData, CopyDone, CopyFail};
use pgwire::messages::response::TransactionStatus;
use pgwire::types::{FromSqlText, format::FormatOptions};
use std::fmt::Debug;

use crate::{
    Cell, PgTemporal, Reply, Request, Session, Type, error, numeric::ExactNumeric, pg_type,
};

pub(crate) struct CopyInput {
    types: Vec<Type>,
    line: Vec<u8>,
    escaped: bool,
    skip_lf: bool,
    ended: bool,
    rows: usize,
    failure: Option<PgWireError>,
}

impl Session {
    pub(crate) async fn copy_response(&self, reply: Reply) -> PgWireResult<Response> {
        let columns = reply.fields.len();
        let types = reply
            .fields
            .iter()
            .map(|field| pg_type(field.oid))
            .collect::<PgWireResult<Vec<_>>>()?;
        if reply.copy_mode == "in" {
            *self.copy_input.lock().await = Some(CopyInput {
                types,
                line: Vec::new(),
                escaped: false,
                skip_lf: false,
                ended: false,
                rows: 0,
                failure: None,
            });
            return Ok(Response::CopyIn(CopyResponse::new(
                0,
                columns,
                stream::empty(),
            )));
        }
        let rows = stream::try_unfold((self.clone(), types), |(session, types)| async move {
            let mut reply = session
                .request(Request {
                    operation: "copy_next",
                    ..Default::default()
                })
                .await?;
            Ok(reply.rows.pop().map(|cells| {
                let data = encode_row(cells, &types);
                (CopyData::new(data), (session, types))
            }))
        });
        Ok(Response::CopyOut(CopyResponse::new(0, columns, rows)))
    }
}

impl CopyInput {
    async fn accept(&mut self, session: &Session, bytes: &[u8]) -> PgWireResult<()> {
        for &byte in bytes {
            if self.ended {
                break;
            }
            if std::mem::take(&mut self.skip_lf) && byte == b'\n' {
                continue;
            }
            if !self.escaped && matches!(byte, b'\n' | b'\r') {
                self.send_row(session).await?;
                self.skip_lf = byte == b'\r';
            } else {
                self.line.push(byte);
                self.escaped = byte == b'\\' && !self.escaped;
            }
        }
        Ok(())
    }

    async fn send_row(&mut self, session: &Session) -> PgWireResult<()> {
        if self.line == b"\\." {
            self.ended = true;
            self.line.clear();
            return Ok(());
        }
        let mut fields = Vec::new();
        let mut start = 0;
        let mut escaped = false;
        for (index, &byte) in self.line.iter().enumerate() {
            if byte == b'\t' && !escaped {
                fields.push(&self.line[start..index]);
                start = index + 1;
            }
            escaped = byte == b'\\' && !escaped;
        }
        fields.push(&self.line[start..]);
        if fields.len() != self.types.len() {
            return Err(error(
                "ERROR",
                "22P04",
                "wrong number of columns in COPY data",
            ));
        }
        let values = fields
            .into_iter()
            .zip(&self.types)
            .map(|(field, ty)| decode_field(field, ty))
            .collect::<PgWireResult<_>>()?;
        session
            .request(Request {
                operation: "copy_data",
                values,
                ..Default::default()
            })
            .await?;
        self.rows += 1;
        self.line.clear();
        Ok(())
    }
}

#[async_trait]
impl CopyHandler for Session {
    async fn on_copy_data<C>(&self, _client: &mut C, data: CopyData) -> PgWireResult<()>
    where
        C: ClientInfo + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        let mut copy = self.copy_input.lock().await;
        let input = copy
            .as_mut()
            .ok_or_else(|| error("ERROR", "08P01", "no COPY FROM in progress"))?;
        // The client may have already sent more CopyData frames. Consume them
        // until CopyDone before returning the first error to pgwire.
        if input.failure.is_none() {
            input.failure = input.accept(self, &data.data).await.err();
        }
        Ok(())
    }

    async fn on_copy_done<C>(&self, client: &mut C, _done: CopyDone) -> PgWireResult<()>
    where
        C: ClientInfo + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        let mut input = self
            .copy_input
            .lock()
            .await
            .take()
            .ok_or_else(|| error("ERROR", "08P01", "no COPY FROM in progress"))?;
        if let Some(err) = input.failure {
            return Err(err);
        }
        if !input.line.is_empty() {
            input.send_row(self).await?;
        }
        let reply = self
            .request(Request {
                operation: "copy_finish",
                ..Default::default()
            })
            .await?;
        let status = if reply.transaction == "T" {
            TransactionStatus::Transaction
        } else {
            TransactionStatus::Idle
        };
        client.set_transaction_status(status);
        send_execution_response(client, Tag::new("COPY").with_rows(input.rows)).await
    }

    async fn on_copy_fail<C>(&self, _client: &mut C, fail: CopyFail) -> PgWireError
    where
        C: ClientInfo + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        self.copy_input.lock().await.take();
        error(
            "ERROR",
            "57014",
            format!("COPY FROM cancelled: {}", fail.message),
        )
    }
}

const ESCAPES: [(u8, u8); 7] = [
    (b'b', 8),
    (b'f', 12),
    (b'n', b'\n'),
    (b'r', b'\r'),
    (b't', b'\t'),
    (b'v', 11),
    (b'\\', b'\\'),
];

fn encode_row(cells: Vec<Cell>, types: &[Type]) -> Bytes {
    let mut out = Vec::new();
    for (index, (cell, ty)) in cells.into_iter().zip(types).enumerate() {
        if index != 0 {
            out.push(b'\t');
        }
        if cell.is_null {
            out.extend_from_slice(b"\\N");
        } else if *ty == Type::BOOL {
            out.push(if cell.value.eq_ignore_ascii_case("true") {
                b't'
            } else {
                b'f'
            });
        } else {
            for byte in cell.value.bytes() {
                if let Some(&(symbol, _)) = ESCAPES.iter().find(|&&(_, value)| value == byte) {
                    out.extend_from_slice(&[b'\\', symbol]);
                } else {
                    out.push(byte);
                }
            }
        }
    }
    out.push(b'\n');
    out.into()
}

fn decode_field(raw: &[u8], ty: &Type) -> PgWireResult<Cell> {
    if raw == b"\\N" {
        return Ok(Cell::new(None));
    }
    let value = unescape(raw)?;
    let value = match *ty {
        Type::BOOL => match value.trim().to_ascii_lowercase().as_str() {
            "t" | "tr" | "tru" | "true" | "y" | "ye" | "yes" | "on" | "1" => "true".into(),
            "f" | "fa" | "fal" | "fals" | "false" | "n" | "no" | "of" | "off" | "0" => {
                "false".into()
            }
            _ => {
                return Err(error(
                    "ERROR",
                    "22P02",
                    format!("invalid boolean value: {value}"),
                ));
            }
        },
        Type::INT2 | Type::INT4 | Type::INT8 | Type::FLOAT4 | Type::FLOAT8 => value.trim().into(),
        Type::NUMERIC => ExactNumeric::parse(&value)
            .and_then(ExactNumeric::into_plain)
            .map_err(|err| error("ERROR", "22P02", err.to_string()))?,
        _ if PgTemporal::accepts(ty) => {
            PgTemporal::from_sql_text(ty, value.as_bytes(), &FormatOptions::default())
                .map_err(|err| error("ERROR", "22007", err.to_string()))?
                .sql_text()
        }
        _ => value,
    };
    Ok(Cell::new(Some(value)))
}

fn unescape(raw: &[u8]) -> PgWireResult<String> {
    let mut value = Vec::with_capacity(raw.len());
    let mut input = raw.iter().copied().peekable();
    while let Some(byte) = input.next() {
        if byte != b'\\' {
            value.push(byte);
            continue;
        }
        let Some(symbol) = input.next() else {
            value.push(b'\\');
            break;
        };
        if let Some(&(_, escaped)) = ESCAPES.iter().find(|&&(code, _)| code == symbol) {
            value.push(escaped);
            continue;
        }
        let (radix, limit, mut result) = match symbol {
            b'0'..=b'7' => (8, 2, symbol - b'0'),
            b'x' if input.peek().is_some_and(u8::is_ascii_hexdigit) => (16, 2, 0),
            _ => {
                value.push(symbol);
                continue;
            }
        };
        for _ in 0..limit {
            let Some(digit) = input.peek().and_then(|&c| char::from(c).to_digit(radix)) else {
                break;
            };
            input.next();
            result = result.wrapping_mul(radix as u8).wrapping_add(digit as u8);
        }
        value.push(result);
    }
    if value.contains(&0) {
        return Err(error("ERROR", "22021", "NUL byte in COPY data"));
    }
    String::from_utf8(value).map_err(|err| error("ERROR", "22021", err.to_string()))
}
