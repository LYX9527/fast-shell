use crate::types::FileSqlColMeta;
use duckdb::arrow::array::{
    Array, BinaryArray, BooleanArray, FixedSizeBinaryArray, Float32Array, Float64Array, Int16Array,
    Int32Array, Int64Array, Int8Array, LargeBinaryArray, LargeStringArray, RecordBatch,
    StringArray, StringViewArray, UInt16Array, UInt32Array, UInt64Array, UInt8Array,
};
use duckdb::arrow::datatypes::DataType;
use duckdb::arrow::util::display::{ArrayFormatter, FormatOptions};
use serde_json::{Number as JsonNumber, Value as JsonValue};

pub fn format_arrow_type_label(dt: &DataType) -> String {
    match dt {
        DataType::Null => "NULL".into(),
        DataType::Boolean => "BOOLEAN".into(),
        DataType::Int8 => "TINYINT".into(),
        DataType::Int16 => "SMALLINT".into(),
        DataType::Int32 => "INTEGER".into(),
        DataType::Int64 => "BIGINT".into(),
        DataType::UInt8 => "UTINYINT".into(),
        DataType::UInt16 => "USMALLINT".into(),
        DataType::UInt32 => "UINTEGER".into(),
        DataType::UInt64 => "UBIGINT".into(),
        DataType::Float16 | DataType::Float32 => "FLOAT".into(),
        DataType::Float64 => "DOUBLE".into(),
        DataType::Decimal128(p, s) | DataType::Decimal256(p, s) => {
            if *p == 38 && *s == 0 {
                "HUGEINT".into()
            } else {
                format!("DECIMAL({p}, {s})")
            }
        }
        DataType::Utf8 | DataType::LargeUtf8 | DataType::Utf8View => "VARCHAR".into(),
        DataType::Binary
        | DataType::LargeBinary
        | DataType::BinaryView
        | DataType::FixedSizeBinary(_) => "BLOB".into(),
        DataType::Date32 | DataType::Date64 => "DATE".into(),
        DataType::Time32(_) | DataType::Time64(_) => "TIME".into(),
        DataType::Timestamp(_, Some(_)) => "TIMESTAMPTZ".into(),
        DataType::Timestamp(_, None) => "TIMESTAMP".into(),
        DataType::Interval(_) | DataType::Duration(_) => "INTERVAL".into(),
        DataType::List(f) | DataType::LargeList(f) | DataType::FixedSizeList(f, _) => {
            format!("{}[]", format_arrow_type_label(f.data_type()))
        }
        DataType::Struct(fields) => {
            let inner: Vec<String> = fields
                .iter()
                .map(|f| format!("{}: {}", f.name(), format_arrow_type_label(f.data_type())))
                .collect();
            format!("STRUCT({})", inner.join(", "))
        }
        DataType::Map(f, _) => format!("MAP({})", format_arrow_type_label(f.data_type())),
        other => format!("{other}"),
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(2 + bytes.len() * 2);
    out.push_str("0x");
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

fn float_to_json(v: f64) -> JsonValue {
    if v.is_finite() {
        JsonNumber::from_f64(v)
            .map(JsonValue::Number)
            .unwrap_or(JsonValue::Null)
    } else {
        JsonValue::String(v.to_string())
    }
}

pub fn extract_batch_schema(batch: &RecordBatch) -> (Vec<String>, Vec<FileSqlColMeta>) {
    let schema = batch.schema();
    let mut cols = Vec::with_capacity(schema.fields().len());
    let mut metas = Vec::with_capacity(schema.fields().len());
    for field in schema.fields() {
        cols.push(field.name().clone());
        metas.push(FileSqlColMeta {
            name: field.name().clone(),
            data_type: format_arrow_type_label(field.data_type()),
        });
    }
    (cols, metas)
}

/// Converts up to `take_rows` from an Arrow `RecordBatch` into lossless JSON values.
pub fn append_record_batch_rows(
    batch: &RecordBatch,
    take_rows: usize,
    out_rows: &mut Vec<Vec<JsonValue>>,
) -> Result<(), String> {
    let num_rows = batch.num_rows().min(take_rows);
    if num_rows == 0 {
        return Ok(());
    }
    let num_cols = batch.num_columns();
    let opts = FormatOptions::default().with_null("");

    let formatters: Vec<Option<ArrayFormatter<'_>>> = (0..num_cols)
        .map(|ci| {
            let col = batch.column(ci);
            match col.data_type() {
                DataType::Null
                | DataType::Boolean
                | DataType::Int8
                | DataType::Int16
                | DataType::Int32
                | DataType::Int64
                | DataType::UInt8
                | DataType::UInt16
                | DataType::UInt32
                | DataType::UInt64
                | DataType::Float32
                | DataType::Float64
                | DataType::Utf8
                | DataType::LargeUtf8
                | DataType::Utf8View
                | DataType::Binary
                | DataType::LargeBinary
                | DataType::FixedSizeBinary(_) => None,
                _ => ArrayFormatter::try_new(col.as_ref(), &opts).ok(),
            }
        })
        .collect();

    out_rows.reserve(num_rows);
    for ri in 0..num_rows {
        let mut row = Vec::with_capacity(num_cols);
        for ci in 0..num_cols {
            let col = batch.column(ci);
            if col.is_null(ri) {
                row.push(JsonValue::Null);
                continue;
            }
            let val = match col.data_type() {
                DataType::Null => JsonValue::Null,
                DataType::Boolean => col
                    .as_any()
                    .downcast_ref::<BooleanArray>()
                    .map(|a| JsonValue::Bool(a.value(ri)))
                    .unwrap_or(JsonValue::Null),
                DataType::Int8 => col
                    .as_any()
                    .downcast_ref::<Int8Array>()
                    .map(|a| JsonValue::from(i64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::Int16 => col
                    .as_any()
                    .downcast_ref::<Int16Array>()
                    .map(|a| JsonValue::from(i64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::Int32 => col
                    .as_any()
                    .downcast_ref::<Int32Array>()
                    .map(|a| JsonValue::from(i64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::Int64 => col
                    .as_any()
                    .downcast_ref::<Int64Array>()
                    .map(|a| JsonValue::from(a.value(ri)))
                    .unwrap_or(JsonValue::Null),
                DataType::UInt8 => col
                    .as_any()
                    .downcast_ref::<UInt8Array>()
                    .map(|a| JsonValue::from(u64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::UInt16 => col
                    .as_any()
                    .downcast_ref::<UInt16Array>()
                    .map(|a| JsonValue::from(u64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::UInt32 => col
                    .as_any()
                    .downcast_ref::<UInt32Array>()
                    .map(|a| JsonValue::from(u64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::UInt64 => col
                    .as_any()
                    .downcast_ref::<UInt64Array>()
                    .map(|a| JsonValue::from(a.value(ri)))
                    .unwrap_or(JsonValue::Null),
                DataType::Float32 => col
                    .as_any()
                    .downcast_ref::<Float32Array>()
                    .map(|a| float_to_json(f64::from(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::Float64 => col
                    .as_any()
                    .downcast_ref::<Float64Array>()
                    .map(|a| float_to_json(a.value(ri)))
                    .unwrap_or(JsonValue::Null),
                DataType::Utf8 => col
                    .as_any()
                    .downcast_ref::<StringArray>()
                    .map(|a| JsonValue::String(a.value(ri).to_string()))
                    .unwrap_or(JsonValue::Null),
                DataType::LargeUtf8 => col
                    .as_any()
                    .downcast_ref::<LargeStringArray>()
                    .map(|a| JsonValue::String(a.value(ri).to_string()))
                    .unwrap_or(JsonValue::Null),
                DataType::Utf8View => col
                    .as_any()
                    .downcast_ref::<StringViewArray>()
                    .map(|a| JsonValue::String(a.value(ri).to_string()))
                    .unwrap_or(JsonValue::Null),
                DataType::Binary => col
                    .as_any()
                    .downcast_ref::<BinaryArray>()
                    .map(|a| JsonValue::String(hex_encode(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::LargeBinary => col
                    .as_any()
                    .downcast_ref::<LargeBinaryArray>()
                    .map(|a| JsonValue::String(hex_encode(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::FixedSizeBinary(_) => col
                    .as_any()
                    .downcast_ref::<FixedSizeBinaryArray>()
                    .map(|a| JsonValue::String(hex_encode(a.value(ri))))
                    .unwrap_or(JsonValue::Null),
                DataType::Decimal128(_, scale) | DataType::Decimal256(_, scale) => {
                    let s = formatters[ci]
                        .as_ref()
                        .map(|fmt| fmt.value(ri).to_string())
                        .unwrap_or_default();
                    if *scale == 0 {
                        // DuckDB HUGEINT (e.g. SUM(BIGINT)) maps to Decimal128(38, 0).
                        // Return exact JSON integer when within i64 range, or lossless decimal string above i64::MAX.
                        if let Ok(iv) = s.parse::<i64>() {
                            JsonValue::from(iv)
                        } else {
                            JsonValue::String(s)
                        }
                    } else {
                        JsonValue::String(s)
                    }
                }
                _ => {
                    let s = formatters[ci]
                        .as_ref()
                        .map(|fmt| fmt.value(ri).to_string())
                        .unwrap_or_else(|| format!("{:?}", col));
                    JsonValue::String(s)
                }
            };
            row.push(val);
        }
        out_rows.push(row);
    }
    Ok(())
}
