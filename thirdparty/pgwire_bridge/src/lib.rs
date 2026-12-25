use std::collections::{HashMap, VecDeque};
use std::ffi::c_void;
use std::fmt::Debug;
use std::io;
#[cfg(unix)]
use std::os::fd::BorrowedFd;
#[cfg(windows)]
use std::os::windows::io::{BorrowedSocket, RawSocket};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use futures::{Sink, SinkExt, stream};
use pgwire::api::auth::{
    DefaultServerParameterProvider, StartupHandler, finish_authentication, protocol_negotiation,
    save_startup_parameters_to_metadata,
};
use pgwire::api::portal::{Format, Portal};
use pgwire::api::query::{ExtendedQueryHandler, SimpleQueryHandler, send_ready_for_query};
use pgwire::api::results::{DataRowEncoder, FieldFormat, FieldInfo, QueryResponse, Response, Tag};
use pgwire::api::stmt::QueryParser;
use pgwire::api::store::PortalStore;
use pgwire::api::{
    ClientInfo, ClientPortalStore, ErrorHandler, NoopHandler, PgWireConnectionState,
    PgWireServerHandlers, Type,
};
use pgwire::error::{ErrorInfo, PgWireError, PgWireResult};
use pgwire::messages::extendedquery::{Execute, Sync as PgSync};
use pgwire::messages::response::TransactionStatus;
use pgwire::messages::simplequery::Query;
use pgwire::messages::{PgWireBackendMessage, PgWireFrontendMessage};
use serde::{Deserialize, Serialize};
use tokio::net::TcpListener;

mod copy;
mod instance_backup;
mod numeric;
mod password;
mod temporal;
use numeric::ExactNumeric;
use pgwire::messages::startup::Authentication;
use temporal::PgTemporal;
use tokio::sync::Mutex;

type Emit = extern "C" fn(*mut c_void, *const u8, u64);
type Dispatch = extern "C" fn(*mut c_void, *const u8, u64, *mut c_void, Emit);

mod worker;
use tokio::sync::{mpsc, oneshot};
use worker::{Work, Workers};

#[derive(Default, Serialize)]
struct Request<'a> {
    operation: &'a str,
    session: i64,
    database: &'a str,
    user: &'a str,
    sql: &'a str,
    statement: i32,
    parameter_oids: Vec<u32>,
    values: Vec<Cell>,
    lock_wait_ms: i64,
}

#[derive(Deserialize, Serialize)]
struct Cell {
    is_null: bool,
    value: String,
}

impl Cell {
    fn new(value: Option<String>) -> Self {
        Self {
            is_null: value.is_none(),
            value: value.unwrap_or_default(),
        }
    }
}

#[derive(Debug, Deserialize)]
struct Field {
    name: String,
    oid: u32,
    size: i16,
    modifier: i32,
}

#[derive(Default, Deserialize)]
#[serde(default)]
struct Reply {
    results: Vec<Reply>,
    sqlstate: String,
    message: String,
    statement: i32,
    parameter_oids: Vec<u32>,
    fields: Vec<Field>,
    rows: Vec<Vec<Cell>>,
    tag: String,
    transaction: String,
    verifier: String,
    copy_mode: String,
    lock_wait_ms: u64,
    lock_wait_key: String,
    released_locks: Vec<String>,
}

#[derive(Default)]
struct LockQueueState {
    last_release_seq: u64,
    waiters: VecDeque<oneshot::Sender<()>>,
}

#[derive(Default)]
struct LockNotifier {
    release_seq: AtomicU64,
    queues: std::sync::Mutex<HashMap<String, LockQueueState>>,
}

impl LockNotifier {
    fn current_seq(&self) -> u64 {
        self.release_seq.load(Ordering::Acquire)
    }

    // Returns None if a release happened since `seq_before` (so the caller should
    // retry immediately without sleeping), otherwise registers in FIFO order.
    fn register(&self, key: &str, seq_before: u64) -> Option<oneshot::Receiver<()>> {
        let mut map = self.queues.lock().unwrap();
        let state = map.entry(key.to_owned()).or_default();
        if state.last_release_seq > seq_before {
            return None;
        }
        let (tx, rx) = oneshot::channel();
        state.waiters.push_back(tx);
        Some(rx)
    }

    fn notify_released(&self, keys: &[String]) {
        if keys.is_empty() {
            return;
        }
        let seq = self.release_seq.fetch_add(1, Ordering::AcqRel) + 1;
        let mut map = self.queues.lock().unwrap();
        for key in keys {
            if let Some(state) = map.get_mut(key) {
                state.last_release_seq = seq;
                while let Some(tx) = state.waiters.pop_front() {
                    if tx.send(()).is_ok() {
                        break;
                    }
                }
            } else {
                map.insert(
                    key.clone(),
                    LockQueueState {
                        last_release_seq: seq,
                        waiters: VecDeque::new(),
                    },
                );
            }
        }
        // Keep bounded memory for idle lock keys with no waiters.
        if map.len() > 4096 {
            map.retain(|_, state| !state.waiters.is_empty());
        }
    }
}

fn error(severity: &str, state: &str, message: impl Into<String>) -> PgWireError {
    PgWireError::UserError(Box::new(ErrorInfo::new(
        severity.into(),
        state.into(),
        message.into(),
    )))
}

fn api_error(err: impl std::error::Error + Send + Sync + 'static) -> PgWireError {
    PgWireError::ApiError(Box::new(err))
}

extern "C" fn receive(output: *mut c_void, bytes: *const u8, len: u64) {
    // Dispatch calls receive synchronously. PollyDB owns the reply only for this call.
    unsafe { &mut *output.cast::<Vec<u8>>() }
        .extend_from_slice(unsafe { std::slice::from_raw_parts(bytes, len as usize) });
}

#[derive(Clone)]
struct Session {
    id: i64,
    worker: mpsc::Sender<Work>,
    pending: Arc<std::sync::Mutex<Vec<Request<'static>>>>,
    exchange: Arc<Mutex<Option<password::Exchange>>>,
    copy_input: Arc<Mutex<Option<copy::CopyInput>>>,
    tx_idle: Arc<AtomicBool>,
    locks: Arc<LockNotifier>,
}

impl Session {
    // pgwire's synchronous callbacks defer actions until before the next
    // request, including Sync or connection close.
    fn defer(&self, request: Request<'static>) {
        if request.operation == "abort" {
            self.tx_idle.store(false, Ordering::Release);
        }
        self.pending.lock().unwrap().push(request);
    }

    async fn request(&self, mut request: Request<'_>) -> PgWireResult<Reply> {
        let pending = std::mem::take(&mut *self.pending.lock().unwrap());
        let mut before = Vec::with_capacity(pending.len());
        for mut command in pending {
            command.session = self.id;
            before.push(serde_json::to_vec(&command).map_err(api_error)?);
        }
        request.session = self.id;
        let wait_started = Instant::now();
        let mut waited_once = false;
        loop {
            request.lock_wait_ms = if !waited_once {
                0
            } else {
                wait_started.elapsed().as_millis() as i64
            };
            let seq_before = self.locks.current_seq();
            let input = serde_json::to_vec(&request).map_err(api_error)?;
            let (reply, result) = oneshot::channel();
            self.worker
                .send(Work {
                    before: std::mem::take(&mut before),
                    request: input,
                    reply,
                })
                .await
                .map_err(|_| error("FATAL", "08006", "PollyDB SQL workers stopped"))?;
            let reply = result
                .await
                .map_err(|_| error("FATAL", "08006", "PollyDB SQL worker did not respond"))?;
            let reply: Reply = serde_json::from_slice(&reply).map_err(|err| {
                error(
                    "ERROR",
                    "XX000",
                    format!("invalid PollyDB bridge reply: {err}"),
                )
            })?;
            if !reply.released_locks.is_empty() {
                self.locks.notify_released(&reply.released_locks);
            }
            if reply.lock_wait_ms > 0 && reply.sqlstate.is_empty() {
                // Park outside the V worker pool in a FIFO per-lock queue so the
                // lock holder's UPDATE/COMMIT gets immediate worker access and
                // waiters wake one-by-one in arrival order without thundering herd.
                waited_once = true;
                if !reply.lock_wait_key.is_empty() {
                    if let Some(rx) = self.locks.register(&reply.lock_wait_key, seq_before) {
                        let _ = tokio::time::timeout(Duration::from_millis(100), rx).await;
                    }
                } else {
                    tokio::time::sleep(Duration::from_millis(reply.lock_wait_ms.min(20))).await;
                }
                continue;
            }
            if !reply.sqlstate.is_empty() {
                self.tx_idle.store(false, Ordering::Release);
                let severity = if request.operation == "open" {
                    "FATAL"
                } else {
                    "ERROR"
                };
                return Err(error(severity, &reply.sqlstate, reply.message));
            }
            if !reply.transaction.is_empty() {
                self.tx_idle
                    .store(reply.transaction == "I", Ordering::Release);
            }
            return Ok(reply);
        }
    }
}

struct Prepared {
    session: Session,
    id: i32,
    parameters: Vec<Type>,
    fields: Vec<Field>,
}

impl Drop for Prepared {
    fn drop(&mut self) {
        self.session.defer(Request {
            operation: "forget",
            statement: self.id,
            ..Default::default()
        });
    }
}

fn pg_type(oid: u32) -> PgWireResult<Type> {
    Type::from_oid(oid).ok_or_else(|| {
        error(
            "ERROR",
            "0A000",
            format!("unsupported PostgreSQL type OID {oid}"),
        )
    })
}

impl Field {
    fn describe(&self, format: FieldFormat) -> PgWireResult<FieldInfo> {
        Ok(
            FieldInfo::new(self.name.clone(), None, None, pg_type(self.oid)?, format)
                .with_type_size(self.size)
                .with_type_modifier(self.modifier),
        )
    }
}

fn fields(columns: &[Field], format: &Format) -> PgWireResult<Vec<FieldInfo>> {
    columns
        .iter()
        .enumerate()
        .map(|(i, column)| column.describe(format.format_for(i)))
        .collect()
}

#[async_trait]
impl StartupHandler for Session {
    async fn on_startup<C>(
        &self,
        client: &mut C,
        message: PgWireFrontendMessage,
    ) -> PgWireResult<()>
    where
        C: ClientInfo + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        match message {
            PgWireFrontendMessage::Startup(ref startup) => {
                let user = startup
                    .parameters
                    .get("user")
                    .map(String::as_str)
                    .unwrap_or("");
                let database = startup
                    .parameters
                    .get("database")
                    .map(String::as_str)
                    .unwrap_or(user);
                if self
                    .request(Request {
                        operation: "auth_mode",
                        ..Default::default()
                    })
                    .await?
                    .tag
                    == "trust"
                {
                    self.request(Request {
                        operation: "open",
                        user,
                        database,
                        ..Default::default()
                    })
                    .await?;
                    return NoopHandler.on_startup(client, message).await;
                }
                protocol_negotiation(client, startup).await?;
                save_startup_parameters_to_metadata(client, startup);
                client.set_state(PgWireConnectionState::AuthenticationInProgress);
                client
                    .send(PgWireBackendMessage::Authentication(Authentication::SASL(
                        vec!["SCRAM-SHA-256".into()],
                    )))
                    .await?;
            }
            PgWireFrontendMessage::PasswordMessageFamily(message) => {
                let mut exchange = self.exchange.lock().await;
                let user = client.metadata().get("user").cloned().unwrap_or_default();
                let database = client
                    .metadata()
                    .get("database")
                    .cloned()
                    .unwrap_or_else(|| user.clone());
                if let Some(active) = exchange.take() {
                    let final_message = message.into_sasl_response()?;
                    let result = active.finish(&final_message.data);
                    if result.is_err() {
                        let _ = self
                            .request(Request {
                                operation: "auth_failure",
                                user: &user,
                                ..Default::default()
                            })
                            .await;
                    }
                    let proof = result?;
                    self.request(Request {
                        operation: "open",
                        database: &database,
                        user: &user,
                        ..Default::default()
                    })
                    .await?;
                    client
                        .send(PgWireBackendMessage::Authentication(
                            Authentication::SASLFinal(proof.into()),
                        ))
                        .await?;
                    finish_authentication(client, &DefaultServerParameterProvider::default())
                        .await?;
                } else {
                    let first = message.into_sasl_initial_response()?;
                    if first.auth_method != "SCRAM-SHA-256" {
                        return Err(error("FATAL", "28P01", "password authentication failed"));
                    }
                    let verifier = self
                        .request(Request {
                            operation: "auth_verifier",
                            user: &user,
                            ..Default::default()
                        })
                        .await?
                        .verifier;
                    let (challenge, state) = password::Exchange::start(
                        first.data.as_deref().unwrap_or_default(),
                        &verifier,
                    )?;
                    *exchange = Some(state);
                    client
                        .send(PgWireBackendMessage::Authentication(
                            Authentication::SASLContinue(challenge.into()),
                        ))
                        .await?;
                }
            }
            _ => {}
        }
        Ok(())
    }
}

// Errors can arrive before Execute (for example, while parsing or binding).
// pgwire handles discarding through Sync; mark the SQL transaction failed here.
impl ErrorHandler for Session {
    fn on_error<C: ClientInfo>(&self, _client: &C, _error: &mut PgWireError) {
        if let Ok(mut copy) = self.copy_input.try_lock() {
            *copy = None;
        }
        self.defer(Request {
            operation: "abort",
            ..Default::default()
        });
    }
}

struct Handlers(Arc<Session>);

impl PgWireServerHandlers for Handlers {
    fn error_handler(&self) -> Arc<impl ErrorHandler> {
        self.0.clone()
    }

    fn startup_handler(&self) -> Arc<impl StartupHandler> {
        self.0.clone()
    }

    fn copy_handler(&self) -> Arc<impl pgwire::api::copy::CopyHandler> {
        self.0.clone()
    }

    fn simple_query_handler(&self) -> Arc<impl SimpleQueryHandler> {
        self.0.clone()
    }

    fn extended_query_handler(&self) -> Arc<impl ExtendedQueryHandler> {
        self.0.clone()
    }
}

#[async_trait]
impl QueryParser for Session {
    type Statement = Arc<Prepared>;

    async fn parse_sql<C>(
        &self,
        _client: &C,
        sql: &str,
        types: &[Option<Type>],
    ) -> PgWireResult<Option<Arc<Prepared>>>
    where
        C: ClientInfo + Unpin + Send + Sync,
    {
        let reply = self
            .request(Request {
                operation: "prepare",
                sql,
                parameter_oids: types
                    .iter()
                    .map(|ty| ty.as_ref().map_or(0, Type::oid))
                    .collect(),
                ..Default::default()
            })
            .await?;
        let parameters = reply
            .parameter_oids
            .into_iter()
            .map(pg_type)
            .collect::<PgWireResult<_>>()?;
        Ok(Some(Arc::new(Prepared {
            session: self.clone(),
            id: reply.statement,
            parameters,
            fields: reply.fields,
        })))
    }

    fn get_parameter_types(&self, stmt: &Arc<Prepared>) -> PgWireResult<Vec<Type>> {
        Ok(stmt.parameters.clone())
    }

    fn get_result_schema(
        &self,
        stmt: &Arc<Prepared>,
        format: Option<&Format>,
    ) -> PgWireResult<Vec<FieldInfo>> {
        fields(&stmt.fields, format.unwrap_or(&Format::UnifiedText))
    }
}

fn decode_parameter(portal: &Portal<Arc<Prepared>>, index: usize, ty: &Type) -> PgWireResult<Cell> {
    macro_rules! parse {
        ($typ:ty) => {
            portal.parameter::<$typ>(index, ty)?.map(|v| v.to_string())
        };
    }
    let value = match *ty {
        Type::DATE | Type::TIME | Type::TIMETZ | Type::TIMESTAMP | Type::TIMESTAMPTZ => portal
            .parameter::<PgTemporal>(index, ty)?
            .map(|value| value.sql_text()),
        Type::BOOL => parse!(bool),
        Type::BYTEA => portal
            .parameter::<Vec<u8>>(index, ty)?
            .map(|bytes| format!(r"\x{}", hex::encode(bytes))),
        Type::INT2 => parse!(i16),
        Type::INT4 => parse!(i32),
        Type::OID => parse!(u32),
        Type::INT8 => parse!(i64),
        Type::FLOAT4 => parse!(f32),
        Type::FLOAT8 => parse!(f64),
        Type::NAME | Type::TEXT | Type::VARCHAR | Type::BPCHAR => {
            portal.parameter::<String>(index, ty)?
        }
        Type::JSONB => portal
            .parameter::<PgJsonbWire>(index, ty)?
            .map(|value| value.0),
        Type::TEXT_ARRAY => portal
            .parameter::<PgTextArrayWire>(index, ty)?
            .map(|value| value.0),
        Type::NUMERIC => portal
            .parameter::<ExactNumeric>(index, ty)?
            .map(ExactNumeric::into_plain)
            .transpose()
            .map_err(|err| error("ERROR", "0A000", err.to_string()))?,
        _ => {
            return Err(error(
                "ERROR",
                "0A000",
                format!("unsupported parameter type {ty}"),
            ));
        }
    };
    Ok(Cell::new(value))
}

fn encode_cell(encoder: &mut DataRowEncoder, field: &FieldInfo, cell: Cell) -> PgWireResult<()> {
    if cell.is_null {
        return encoder.encode_field(&None::<String>);
    }
    let value = cell.value;
    macro_rules! encode {
        ($typ:ty) => {
            encoder.encode_field(&value.parse::<$typ>().map_err(api_error)?)
        };
    }
    match field.datatype() {
        &Type::BYTEA => {
            let digits = value.strip_prefix(r"\x").ok_or_else(|| {
                error("ERROR", "22P02", "invalid BLOB result")
            })?;
            encoder.encode_field(&hex::decode(digits).map_err(api_error)?)
        }
        &Type::BOOL => encoder.encode_field(&value.eq_ignore_ascii_case("true")),
        &Type::CHAR if field.format() == FieldFormat::Binary => match value.as_bytes() {
            [byte] => encoder.encode_field(&(*byte as i8)),
            _ => Err(error("ERROR", "22021", "invalid PostgreSQL char result")),
        },
        &Type::INT2 => encode!(i16),
        &Type::INT4 => encode!(i32),
        &Type::OID => encode!(u32),
        &Type::INT8 => encode!(i64),
        &Type::FLOAT4 => encode!(f32),
        &Type::FLOAT8 => encode!(f64),
        ty if PgTemporal::accepts(ty) => {
            use pgwire::types::{FromSqlText, format::FormatOptions};
            encoder.encode_field(
                &PgTemporal::from_sql_text(ty, value.as_bytes(), &FormatOptions::default())
                    .map_err(|err| error("ERROR", "22007", err.to_string()))?,
            )
        }
        &Type::NUMERIC => encoder.encode_field(
            &ExactNumeric::parse(&value).map_err(|err| error("ERROR", "22003", err.to_string()))?,
        ),
        &Type::NAME | &Type::TEXT | &Type::VARCHAR | &Type::BPCHAR => encoder.encode_field(&value),
        &Type::JSONB => encoder.encode_field(&PgJsonbWire(value)),
        &Type::TEXT_ARRAY if field.format() == FieldFormat::Text => encoder.encode_field(&value),
        _ if field.format() == FieldFormat::Text => encoder.encode_field(&value),
        ty => Err(error(
            "ERROR",
            "0A000",
            format!("unsupported binary result type {ty}"),
        )),
    }
}

fn response(reply: Reply, format: &Format) -> PgWireResult<Response> {
    if reply.fields.is_empty() {
        return Ok(match reply.tag.as_str() {
            "" => Response::EmptyQuery,
            "BEGIN" | "START TRANSACTION" => Response::TransactionStart(Tag::new(&reply.tag)),
            "ROLLBACK TO" => Response::Execution(Tag::new("ROLLBACK")),
            "COMMIT" | "ROLLBACK" => Response::TransactionEnd(Tag::new(&reply.tag)),
            _ => Response::Execution(Tag::new(&reply.tag)),
        });
    }
    let schema = Arc::new(fields(&reply.fields, format)?);
    // Keep row encodings lazy so pgwire can resume a suspended portal.
    let mut encoder = DataRowEncoder::new(schema.clone());
    let row_schema = schema.clone();
    let rows = stream::iter(reply.rows.into_iter().map(move |row| {
        if row.len() != row_schema.len() {
            return Err(error("ERROR", "XX000", "invalid PollyDB row width"));
        }
        for (field, cell) in row_schema.iter().zip(row) {
            encode_cell(&mut encoder, field, cell)?;
        }
        Ok(encoder.take_row())
    }));
    let mut result = QueryResponse::new(schema, rows);
    // pgwire appends the number of rows. INSERT includes the legacy OID field.
    if let Some((command, _)) = reply.tag.rsplit_once(' ') {
        result.set_command_tag(command);
    }
    Ok(Response::Query(result))
}

#[async_trait]
impl SimpleQueryHandler for Session {
    async fn on_query<C>(&self, client: &mut C, query: Query) -> PgWireResult<()>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        if client.transaction_status() == TransactionStatus::Error
            && !query
                .query
                .trim_matches(|c: char| c.is_whitespace() || c == ';')
                .is_empty()
        {
            // V checks the actual transaction state. On success ROLLBACK TO
            // keeps the transaction open. On error pgwire restores Error.
            client.set_transaction_status(TransactionStatus::Transaction);
        }
        self._on_query(client, query).await
    }

    async fn do_query<C>(&self, _client: &mut C, query: &str) -> PgWireResult<Vec<Response>>
    where
        C: ClientInfo + Unpin + Send + Sync,
    {
        if query
            .trim_matches(|c: char| c.is_whitespace() || c == ';')
            .is_empty()
        {
            return Ok(vec![Response::EmptyQuery]);
        }
        let reply = self
            .request(Request {
                operation: "query",
                sql: query,
                ..Default::default()
            })
            .await?;
        if !reply.results.is_empty() {
            return reply
                .results
                .into_iter()
                .map(|result| {
                    if result.sqlstate.is_empty() {
                        response(result, &Format::UnifiedText)
                    } else {
                        Ok(Response::Error(Box::new(ErrorInfo::new(
                            "ERROR".into(),
                            result.sqlstate,
                            result.message,
                        ))))
                    }
                })
                .collect();
        }
        if !reply.copy_mode.is_empty() {
            return Ok(vec![self.copy_response(reply).await?]);
        }
        Ok(vec![response(reply, &Format::UnifiedText)?])
    }
}

#[async_trait]
impl ExtendedQueryHandler for Session {
    type Statement = Arc<Prepared>;
    type QueryParser = Session;

    fn query_parser(&self) -> Arc<Session> {
        Arc::new(self.clone())
    }

    async fn on_execute<C>(&self, client: &mut C, message: Execute) -> PgWireResult<()>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore<Statement = Self::Statement>,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        let previous = client.transaction_status();
        self._on_execute(client, message).await?;
        if previous != TransactionStatus::Idle
            && client.transaction_status() == TransactionStatus::Idle
        {
            client.portal_store().clear_portals();
        }
        Ok(())
    }

    async fn on_sync<C>(&self, client: &mut C, _message: PgSync) -> PgWireResult<()>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore<Statement = Self::Statement>,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        if self.tx_idle.load(Ordering::Acquire) && self.pending.lock().unwrap().is_empty() {
            if client.transaction_status() != TransactionStatus::Idle {
                client.portal_store().clear_portals();
            }
            client.set_transaction_status(TransactionStatus::Idle);
            return send_ready_for_query(client, TransactionStatus::Idle).await;
        }
        let status = match self
            .request(Request {
                operation: "sync",
                ..Default::default()
            })
            .await
        {
            Ok(reply) => match reply.transaction.as_str() {
                "T" => TransactionStatus::Transaction,
                "E" => TransactionStatus::Error,
                _ => TransactionStatus::Idle,
            },
            Err(err) => {
                // A commit error belongs to this Sync. Send it before ReadyForQuery;
                // returning it would make pgwire wait for another Sync.
                let info: ErrorInfo = err.into();
                client
                    .feed(PgWireBackendMessage::ErrorResponse(info.into()))
                    .await?;
                TransactionStatus::Idle
            }
        };
        if status == TransactionStatus::Idle {
            client.portal_store().clear_portals();
        }
        client.set_transaction_status(status);
        send_ready_for_query(client, status).await
    }

    async fn do_query<C>(
        &self,
        _client: &mut C,
        portal: &Portal<Arc<Prepared>>,
        _max_rows: usize,
    ) -> PgWireResult<Response>
    where
        C: ClientInfo + Unpin + Send + Sync,
    {
        let prepared = &portal.statement.statement;
        if portal.parameter_len() != prepared.parameters.len() {
            return Err(error(
                "ERROR",
                "08P01",
                "incorrect number of PostgreSQL parameters",
            ));
        }
        let values = prepared
            .parameters
            .iter()
            .enumerate()
            .map(|(i, ty)| decode_parameter(portal, i, ty))
            .collect::<PgWireResult<_>>()?;
        let reply = self
            .request(Request {
                operation: "execute",
                statement: prepared.id,
                values,
                ..Default::default()
            })
            .await?;
        response(reply, &portal.result_column_format)
    }
}

#[cfg(unix)]
fn duplicate_listener(handle: i32) -> io::Result<std::net::TcpListener> {
    unsafe { BorrowedFd::borrow_raw(handle) }
        .try_clone_to_owned()
        .map(std::net::TcpListener::from)
}

#[cfg(windows)]
fn duplicate_listener(handle: i32) -> io::Result<std::net::TcpListener> {
    // V stores its Winsock handle in an int.
    unsafe { BorrowedSocket::borrow_raw(handle as u32 as RawSocket) }
        .try_clone_to_owned()
        .map(std::net::TcpListener::from)
}

fn serve(fd: i32, worker: mpsc::Sender<Work>, verbose: bool) -> io::Result<()> {
    // The runtime serves sockets while V-owned workers execute SQL.
    let listener = duplicate_listener(fd)?;
    listener.set_nonblocking(true)?;
    tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async move {
            let listener = TcpListener::from_std(listener)?;
            let locks = Arc::new(LockNotifier::default());
            let mut id = 0;
            loop {
                let (socket, _) = listener.accept().await?;
                id += 1;
                let session = Arc::new(Session {
                    id,
                    worker: worker.clone(),
                    pending: Arc::new(std::sync::Mutex::new(Vec::new())),
                    exchange: Arc::new(Mutex::new(None)),
                    copy_input: Arc::new(Mutex::new(None)),
                    tx_idle: Arc::new(AtomicBool::new(true)),
                    locks: locks.clone(),
                });
                tokio::spawn(async move {
                    if let Err(err) = pgwire::tokio::process_socket(
                        socket,
                        None,
                        Arc::new(Handlers(session.clone())),
                    )
                    .await
                    {
                        if verbose {
                            eprintln!("pgwire: {err}");
                        }
                    }
                    let _ = session
                        .request(Request {
                            operation: "close",
                            ..Default::default()
                        })
                        .await;
                });
            }
        })
}

/// # Safety
/// The listener and worker pool must remain live until serving stops.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn polly_pgwire_serve(fd: i32, pool: *const Workers, verbose: bool) -> i32 {
    let worker = unsafe { &*pool }.sender();
    match serve(fd, worker, verbose) {
        Ok(()) => 0,
        Err(err) => {
            eprintln!("pgwire: {err}");
            1
        }
    }
}

#[derive(Debug)]
struct PgJsonbWire(String);

impl<'a> postgres_types::FromSql<'a> for PgJsonbWire {
    fn from_sql(_ty: &Type, value: &'a [u8]) -> Result<Self, Box<dyn std::error::Error + Sync + Send>> {
        if value.first() != Some(&1) {
            return Err("unsupported JSONB binary version".into());
        }
        Ok(Self(std::str::from_utf8(&value[1..])?.to_owned()))
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::JSONB
    }
}

impl pgwire::types::FromSqlText<'_> for PgJsonbWire {
    fn from_sql_text(
        _ty: &Type,
        value: &[u8],
        _: &pgwire::types::format::FormatOptions,
    ) -> Result<Self, Box<dyn std::error::Error + Sync + Send>> {
        Ok(Self(std::str::from_utf8(value)?.to_owned()))
    }
}

impl postgres_types::ToSql for PgJsonbWire {
    fn to_sql(
        &self,
        _ty: &Type,
        out: &mut bytes::BytesMut,
    ) -> Result<postgres_types::IsNull, Box<dyn std::error::Error + Sync + Send>> {
        out.extend_from_slice(&[1]);
        out.extend_from_slice(self.0.as_bytes());
        Ok(postgres_types::IsNull::No)
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::JSONB
    }

    postgres_types::to_sql_checked!();
}

impl pgwire::types::ToSqlText for PgJsonbWire {
    fn to_sql_text(
        &self,
        _ty: &Type,
        out: &mut bytes::BytesMut,
        _: &pgwire::types::format::FormatOptions,
    ) -> Result<postgres_types::IsNull, Box<dyn std::error::Error + Sync + Send>> {
        out.extend_from_slice(self.0.as_bytes());
        Ok(postgres_types::IsNull::No)
    }
}

#[derive(Debug)]
struct PgTextArrayWire(String);

impl<'a> postgres_types::FromSql<'a> for PgTextArrayWire {
    fn from_sql(ty: &Type, value: &'a [u8]) -> Result<Self, Box<dyn std::error::Error + Sync + Send>> {
        let items = Vec::<Option<String>>::from_sql(ty, value)?;
        let mut out = String::from("{");
        for (idx, item) in items.into_iter().enumerate() {
            if idx > 0 {
                out.push(',');
            }
            match item {
                None => out.push_str("NULL"),
                Some(s) => {
                    out.push('"');
                    for ch in s.chars() {
                        if ch == '"' || ch == '\\' {
                            out.push('\\');
                        }
                        out.push(ch);
                    }
                    out.push('"');
                }
            }
        }
        out.push('}');
        Ok(Self(out))
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::TEXT_ARRAY
    }
}

impl pgwire::types::FromSqlText<'_> for PgTextArrayWire {
    fn from_sql_text(
        _ty: &Type,
        value: &[u8],
        _: &pgwire::types::format::FormatOptions,
    ) -> Result<Self, Box<dyn std::error::Error + Sync + Send>> {
        Ok(Self(std::str::from_utf8(value)?.to_owned()))
    }
}
