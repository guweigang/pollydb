use std::error::Error;

use bytes::{BufMut, BytesMut};
use chrono::{DateTime, FixedOffset, NaiveDate, NaiveDateTime, NaiveTime, Timelike};
use pgwire::types::format::FormatOptions;
use pgwire::types::{FromSqlText, ToSqlText};
use postgres_protocol::types as wire;
use postgres_types::{FromSql, IsNull, ToSql, Type, to_sql_checked};

type TemporalError = Box<dyn Error + Send + Sync>;
const MICROSECONDS: i64 = 1_000_000;
const DAY: i64 = 86_400 * MICROSECONDS;
const MAX_OFFSET: i32 = 15 * 3600 + 59 * 60 + 59;

#[derive(Debug)]
pub enum PgTemporal {
    Infinity { positive: bool },
    Date(NaiveDate),
    Timestamp(NaiveDateTime),
    TimestampTz(DateTime<FixedOffset>),
    Clock { micros: i64, west: Option<i32> },
}

impl PgTemporal {
    pub fn accepts(ty: &Type) -> bool {
        matches!(
            *ty,
            Type::DATE | Type::TIME | Type::TIMETZ | Type::TIMESTAMP | Type::TIMESTAMPTZ
        )
    }

    pub fn sql_text(&self) -> String {
        match self {
            Self::Clock { micros, west } => clock_text(*micros, *west, true),
            Self::Infinity { positive: true } => "infinity".into(),
            Self::Infinity { positive: false } => "-infinity".into(),
            Self::Date(value) => value.to_string(),
            Self::Timestamp(value) => value.to_string(),
            Self::TimestampTz(value) => {
                value.to_utc().format("%Y-%m-%d %H:%M:%S%.f%:z").to_string()
            }
        }
    }
}

impl FromSql<'_> for PgTemporal {
    fn from_sql(ty: &Type, value: &[u8]) -> Result<Self, TemporalError> {
        match *ty {
            Type::DATE => match wire::date_from_sql(value)? {
                i32::MIN => Ok(Self::Infinity { positive: false }),
                i32::MAX => Ok(Self::Infinity { positive: true }),
                _ => NaiveDate::from_sql(ty, value).map(Self::Date),
            },
            Type::TIMESTAMP | Type::TIMESTAMPTZ => match wire::timestamp_from_sql(value)? {
                i64::MIN => Ok(Self::Infinity { positive: false }),
                i64::MAX => Ok(Self::Infinity { positive: true }),
                _ if *ty == Type::TIMESTAMPTZ => {
                    DateTime::<FixedOffset>::from_sql(ty, value).map(Self::TimestampTz)
                }
                _ => NaiveDateTime::from_sql(ty, value).map(Self::Timestamp),
            },
            Type::TIME => clock(wire::time_from_sql(value)?, None),
            Type::TIMETZ if value.len() == 12 => clock(
                wire::time_from_sql(&value[..8])?,
                Some(i32::from_be_bytes(value[8..].try_into()?)),
            ),
            _ => Err("invalid binary date or time value".into()),
        }
    }

    fn accepts(ty: &Type) -> bool {
        Self::accepts(ty)
    }
}

impl FromSqlText<'_> for PgTemporal {
    fn from_sql_text(
        ty: &Type,
        value: &[u8],
        options: &FormatOptions,
    ) -> Result<Self, TemporalError> {
        let text = std::str::from_utf8(value)?.trim();
        if matches!(*ty, Type::DATE | Type::TIMESTAMP | Type::TIMESTAMPTZ) {
            match text.to_ascii_lowercase().as_str() {
                "infinity" | "+infinity" => return Ok(Self::Infinity { positive: true }),
                "-infinity" => return Ok(Self::Infinity { positive: false }),
                _ => {}
            }
        }
        match *ty {
            Type::DATE => NaiveDate::from_sql_text(ty, text.as_bytes(), options).map(Self::Date),
            Type::TIMESTAMP => {
                NaiveDateTime::from_sql_text(ty, text.as_bytes(), options).map(Self::Timestamp)
            }
            Type::TIMESTAMPTZ => {
                DateTime::<FixedOffset>::from_sql_text(ty, text.as_bytes(), options)
                    .map(Self::TimestampTz)
            }
            Type::TIME => clock(parse_clock(text)?, None),
            Type::TIMETZ => {
                let at = text
                    .find(['+', '-'])
                    .ok_or("TIME WITH TIME ZONE requires a numeric offset")?;
                let (local, offset) = text.split_at(at);
                clock(parse_clock(local.trim_end())?, Some(parse_west(offset)?))
            }
            _ => Err("invalid date or time type".into()),
        }
    }
}

impl ToSql for PgTemporal {
    fn to_sql(&self, ty: &Type, out: &mut BytesMut) -> Result<IsNull, TemporalError> {
        match self {
            Self::Infinity { positive } if *ty == Type::DATE => {
                wire::date_to_sql(if *positive { i32::MAX } else { i32::MIN }, out);
            }
            Self::Infinity { positive } if matches!(*ty, Type::TIMESTAMP | Type::TIMESTAMPTZ) => {
                wire::timestamp_to_sql(if *positive { i64::MAX } else { i64::MIN }, out);
            }
            Self::Infinity { .. } => return Err("infinity is not a time of day".into()),
            Self::Date(value) => return value.to_sql(ty, out),
            Self::Timestamp(value) => return value.to_sql(ty, out),
            Self::TimestampTz(value) => return value.to_sql(ty, out),
            Self::Clock { micros, west } => {
                wire::time_to_sql(*micros, out);
                if let Some(west) = west {
                    out.put_i32(*west);
                }
            }
        }
        Ok(IsNull::No)
    }

    fn accepts(ty: &Type) -> bool {
        Self::accepts(ty)
    }

    to_sql_checked!();
}

impl ToSqlText for PgTemporal {
    fn to_sql_text(
        &self,
        _: &Type,
        out: &mut BytesMut,
        _: &FormatOptions,
    ) -> Result<IsNull, TemporalError> {
        let text = match self {
            Self::Clock { micros, west } => clock_text(*micros, *west, false),
            Self::Timestamp(value) => {
                format!(
                    "{} {}",
                    value.date(),
                    clock_text(clock_micros(value.time()), None, false)
                )
            }
            Self::TimestampTz(value) => format!(
                "{} {}",
                value.date_naive(),
                clock_text(
                    clock_micros(value.time()),
                    Some(value.offset().utc_minus_local()),
                    false
                ),
            ),
            _ => self.sql_text(),
        };
        out.extend_from_slice(text.as_bytes());
        Ok(IsNull::No)
    }
}

fn clock(micros: i64, west: Option<i32>) -> Result<PgTemporal, TemporalError> {
    if !(0..=DAY).contains(&micros)
        || west.is_some_and(|offset| !(-MAX_OFFSET..=MAX_OFFSET).contains(&offset))
    {
        return Err("time or UTC offset out of range".into());
    }
    Ok(PgTemporal::Clock { micros, west })
}

fn parse_clock(text: &str) -> Result<i64, TemporalError> {
    if let Some(rest) = text.strip_prefix("24:") {
        if rest == "00"
            || rest == "00:00"
            || rest
                .strip_prefix("00:00.")
                .is_some_and(|fraction| !fraction.is_empty() && fraction.bytes().all(|b| b == b'0'))
        {
            return Ok(DAY);
        }
        return Err("time of day after 24:00".into());
    }
    let time = NaiveTime::parse_from_str(text, "%H:%M:%S%.f")
        .or_else(|_| NaiveTime::parse_from_str(text, "%H:%M"))?;
    Ok(clock_micros(time))
}

fn clock_micros(time: NaiveTime) -> i64 {
    i64::from(time.num_seconds_from_midnight()) * MICROSECONDS
        + (i64::from(time.nanosecond()) + 500) / 1000
}

fn parse_west(text: &str) -> Result<i32, TemporalError> {
    let (sign, digits) = text.split_at(1);
    let fields: Vec<&str> = if digits.contains(':') {
        digits.split(':').collect()
    } else if digits.bytes().all(|b| b.is_ascii_digit()) && matches!(digits.len(), 2 | 4 | 6) {
        (0..digits.len())
            .step_by(2)
            .map(|i| &digits[i..i + 2])
            .collect()
    } else {
        return Err("invalid UTC offset".into());
    };
    if !(1..=3).contains(&fields.len())
        || fields
            .iter()
            .any(|field| field.len() != 2 || !field.bytes().all(|b| b.is_ascii_digit()))
    {
        return Err("invalid UTC offset".into());
    }
    let hours: i32 = fields[0].parse()?;
    let minutes: i32 = fields.get(1).unwrap_or(&"00").parse()?;
    let seconds: i32 = fields.get(2).unwrap_or(&"00").parse()?;
    if hours > 15 || minutes > 59 || seconds > 59 {
        return Err("UTC offset out of range".into());
    }
    let offset = hours * 3600 + minutes * 60 + seconds;
    Ok(if sign == "-" { offset } else { -offset })
}

fn clock_text(micros: i64, west: Option<i32>, sql_input: bool) -> String {
    use std::fmt::Write;
    let seconds = micros / MICROSECONDS;
    let mut text = format!(
        "{:02}:{:02}:{:02}",
        seconds / 3600,
        seconds / 60 % 60,
        seconds % 60
    );
    let subsecond = micros % MICROSECONDS;
    if subsecond != 0 {
        let digits = format!("{subsecond:06}");
        text.push('.');
        text.push_str(digits.trim_end_matches('0'));
    }
    if let Some(west) = west {
        let offset = west.abs();
        let minutes = offset / 60 % 60;
        let seconds = offset % 60;
        text.push(if west > 0 { '-' } else { '+' });
        let _ = write!(text, "{:02}", offset / 3600);
        if sql_input || minutes != 0 || seconds != 0 {
            let _ = write!(text, ":{minutes:02}");
        }
        if seconds != 0 {
            let _ = write!(text, ":{seconds:02}");
        }
    }
    text
}
