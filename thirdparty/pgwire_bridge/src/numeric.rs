use std::error::Error;
use std::str::FromStr;

use bytes::BytesMut;
use pg_bigdecimal::{BigDecimal, PgNumeric};
use pgwire::types::format::FormatOptions;
use pgwire::types::{FromSqlText, ToSqlText};
use postgres_types::{FromSql, IsNull, ToSql, Type, to_sql_checked};

type NumericError = Box<dyn Error + Sync + Send>;

#[derive(Debug)]
pub struct ExactNumeric(PgNumeric);

impl ExactNumeric {
    pub fn parse(value: &str) -> Result<Self, NumericError> {
        let value = BigDecimal::from_str(value.trim())?;
        let (coefficient, scale) = value.as_bigint_and_exponent();
        // These are PostgreSQL's finite NUMERIC limits. Check before expanding an exponent.
        let integral_digits = coefficient.to_str_radix(10).trim_start_matches('-').len() as i64;
        if scale > 16_383 || integral_digits.saturating_sub(scale) > 131_072 {
            return Err("NUMERIC is out of range".into());
        }
        Ok(Self(PgNumeric::new(Some(if scale < 0 {
            value.with_scale(0)
        } else {
            value
        }))))
    }

    pub fn into_plain(self) -> Result<String, NumericError> {
        let value = self
            .0
            .n
            .ok_or("PollyDB does not support non-finite NUMERIC")?;
        Ok(value.to_string())
    }
}

impl<'a> FromSql<'a> for ExactNumeric {
    fn from_sql(ty: &Type, value: &'a [u8]) -> Result<Self, NumericError> {
        PgNumeric::from_sql(ty, value).map(Self)
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::NUMERIC
    }
}

impl FromSqlText<'_> for ExactNumeric {
    fn from_sql_text(_: &Type, value: &[u8], _: &FormatOptions) -> Result<Self, NumericError> {
        Self::parse(std::str::from_utf8(value)?)
    }
}

impl ToSql for ExactNumeric {
    fn to_sql(&self, ty: &Type, out: &mut BytesMut) -> Result<IsNull, NumericError> {
        let start = out.len();
        let result = self.0.to_sql(ty, out)?;
        if self.0.n.as_ref().is_some_and(|value| value == &0.into()) {
            // pg_bigdecimal derives a negative weight for zero. PostgreSQL's
            // numeric_send uses weight 0 when the digit count is zero.
            out[start + 2..start + 4].fill(0);
        }
        Ok(result)
    }

    fn accepts(ty: &Type) -> bool {
        *ty == Type::NUMERIC
    }

    to_sql_checked!();
}

impl ToSqlText for ExactNumeric {
    fn to_sql_text(
        &self,
        _: &Type,
        out: &mut BytesMut,
        _: &FormatOptions,
    ) -> Result<IsNull, NumericError> {
        out.extend_from_slice(
            self.0
                .n
                .as_ref()
                .ok_or("invalid NUMERIC result")?
                .to_string()
                .as_bytes(),
        );
        Ok(IsNull::No)
    }
}
