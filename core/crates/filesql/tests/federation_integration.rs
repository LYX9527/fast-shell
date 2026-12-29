use duckdb::Connection;
use fastshell_filesql::{
    DbColumnInput, FederatedDuckSession, MountFileOptions, DEFAULT_PREVIEW_MAX_ROWS,
};
use rust_xlsxwriter::Workbook;
use serde_json::json;
use std::fs;
use std::io::{BufWriter, Write};
use std::path::PathBuf;

fn unique_test_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "fastshell-filesql-test-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&dir).expect("create test dir");
    dir
}

#[test]
fn over_300k_rows_zero_truncation_exact_count_and_sum() {
    let dir = unique_test_dir("320k");
    let zstd_parquet_path = dir.join("massive_events.parquet");
    let csv_path = dir.join("massive_ledger.csv");

    // 1. Generate a 320,000-row ZSTD-compressed Parquet file with Date, Timestamp, Decimal, and Struct columns
    let total_parquet_rows: i64 = 320_000;
    let expected_parquet_sum: i64 = total_parquet_rows * (total_parquet_rows + 1) / 2; // 51,200,160,000
    {
        let gen = Connection::open_in_memory().expect("open generator duckdb");
        let escaped = zstd_parquet_path.to_string_lossy().replace('\'', "''");
        gen.execute_batch(&format!(
            "COPY (
                SELECT
                    i AS id,
                    i AS amount,
                    CAST(i * 1.25 AS DECIMAL(18, 2)) AS precise_fee,
                    DATE '2026-01-01' + INTERVAL (i % 90) DAY AS event_date,
                    {{'region': CASE WHEN i % 2 = 0 THEN 'APAC' ELSE 'EMEA' END, 'shard': i % 8}} AS meta
                FROM range(1, {}) t(i)
            ) TO '{}' (FORMAT PARQUET, CODEC 'ZSTD', ROW_GROUP_SIZE 65536);",
            total_parquet_rows + 1,
            escaped
        ))
        .expect("write 320k ZSTD parquet");
    }

    // 2. Generate a 305,000-row CSV file (exceeding legacy 50k Swift & 250k Tauri silent truncation caps!)
    let total_csv_rows: i64 = 305_000;
    let expected_csv_sum: i64 = total_csv_rows * (total_csv_rows + 1) / 2; // 46,512,652,500
    {
        let f = fs::File::create(&csv_path).expect("create csv");
        let mut w = BufWriter::new(f);
        writeln!(w, "seq_id,bucket,delta").unwrap();
        for i in 1..=total_csv_rows {
            writeln!(w, "{i},b{},{i}", i % 5).unwrap();
        }
        w.flush().unwrap();
    }

    let mut session = FederatedDuckSession::new().expect("open FederatedDuckSession");
    let m1 = session
        .mount_file(MountFileOptions {
            path: zstd_parquet_path.to_string_lossy().into_owned(),
            preferred_alias: None,
            source_kind: Some("local".into()),
            display_source: None,
            sheet_name: None,
            owned_temp_file: false,
        })
        .expect("mount 320k ZSTD parquet");
    assert_eq!(m1.alias, "massive_events");
    assert_eq!(m1.file_alias, "file_1");
    assert_eq!(m1.short_alias, "t1");
    assert_eq!(m1.row_count_hint, Some(total_parquet_rows as usize));

    let m2 = session
        .mount_file(MountFileOptions {
            path: csv_path.to_string_lossy().into_owned(),
            preferred_alias: None,
            source_kind: Some("local".into()),
            display_source: None,
            sheet_name: None,
            owned_temp_file: false,
        })
        .expect("mount 305k CSV");
    assert_eq!(m2.alias, "massive_ledger");
    assert_eq!(m2.file_alias, "file_2");
    assert_eq!(m2.short_alias, "t2");
    assert_eq!(m2.row_count_hint, Some(total_csv_rows as usize));

    // Verify default `file_1` AND `t1` AND semantic name all work and compute 100% exact full-dataset aggregates!
    let agg_pq = session
        .query(
            "SELECT COUNT(*) AS cnt, SUM(amount) AS total_amt, SUM(precise_fee) AS total_fee FROM file_1;",
            None,
        )
        .expect("aggregate 320k parquet");
    assert!(!agg_pq.truncated);
    assert!(!agg_pq.result_truncated);
    assert_eq!(agg_pq.rows.len(), 1);
    assert_eq!(agg_pq.rows[0][0], json!(total_parquet_rows));
    assert_eq!(agg_pq.rows[0][1], json!(expected_parquet_sum));
    assert_eq!(agg_pq.rows[0][2], json!("64000200000.00"));

    let agg_csv = session
        .query("SELECT COUNT(*), SUM(delta) FROM t2;", None)
        .expect("aggregate 305k csv via t2");
    assert!(!agg_csv.result_truncated);
    assert_eq!(agg_csv.rows[0][0], json!(total_csv_rows));
    assert_eq!(agg_csv.rows[0][1], json!(expected_csv_sum));

    // Verify UI preview pagination protects frontend without truncating underlying engine data
    let preview = session
        .query("SELECT id, meta.region AS region FROM massive_events ORDER BY id ASC;", None)
        .expect("preview full table without LIMIT");
    assert_eq!(preview.rows.len(), DEFAULT_PREVIEW_MAX_ROWS);
    assert!(preview.truncated);
    assert!(preview.result_truncated);
    assert_eq!(preview.column_types.len(), 2);
    assert_eq!(preview.rows[0], vec![json!(1), json!("EMEA")]);

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn four_source_federated_join_zstd_parquet_xlsx_api_json_and_db_result() {
    let dir = unique_test_dir("four-source-join");

    // Source 1 (S3-staged ZSTD Parquet): `s3_orders` (`file_1` / `t1`)
    let s3_parquet_path = dir.join("orders_2026.parquet");
    {
        let gen = Connection::open_in_memory().unwrap();
        let escaped = s3_parquet_path.to_string_lossy().replace('\'', "''");
        gen.execute_batch(&format!(
            "COPY (
                SELECT * FROM (VALUES
                    (1001, 10, 'SKU-PRO', 2, DATE '2026-12-01', CAST(10.00 AS DECIMAL(10,2))),
                    (1002, 20, 'SKU-ENT', 1, DATE '2026-12-02', CAST(25.50 AS DECIMAL(10,2))),
                    (1003, 10, 'SKU-ADD', 4, DATE '2026-12-03', CAST(0.00  AS DECIMAL(10,2)))
                ) AS v(order_id, user_id, sku, qty, order_date, discount)
            ) TO '{}' (FORMAT PARQUET, CODEC 'ZSTD');",
            escaped
        ))
        .unwrap();
    }

    // Source 2 (Excel `.xlsx` workbook + extensionless ZIP-magic `.xlsx` copy test): `sku_catalog` (`file_2` / `t2`)
    let xlsx_path = dir.join("sku_catalog.xlsx");
    {
        let mut workbook = Workbook::new();
        let sheet = workbook.add_worksheet();
        sheet.set_name("Catalog2026").unwrap();
        sheet.write_string(0, 0, "sku").unwrap();
        sheet.write_string(0, 1, "title").unwrap();
        sheet.write_string(0, 2, "unit_price").unwrap();
        sheet.write_string(0, 3, "active").unwrap();

        sheet.write_string(1, 0, "SKU-PRO").unwrap();
        sheet.write_string(1, 1, "FastShell Pro").unwrap();
        sheet.write_number(1, 2, 100.0).unwrap();
        sheet.write_boolean(1, 3, true).unwrap();

        sheet.write_string(2, 0, "SKU-ENT").unwrap();
        sheet.write_string(2, 1, "FastShell Enterprise").unwrap();
        sheet.write_number(2, 2, 500.5).unwrap();
        sheet.write_boolean(2, 3, true).unwrap();

        sheet.write_string(3, 0, "SKU-ADD").unwrap();
        sheet.write_string(3, 1, "Legacy Addon").unwrap();
        sheet.write_number(3, 2, 25.0).unwrap();
        sheet.write_boolean(3, 3, false).unwrap();

        workbook.save(&xlsx_path).expect("save xlsx fixture");
    }

    // Source 3 (API Workbench nested JSON envelope): `api_users` (`file_3` / `t3`)
    let api_json_body = r#"{
        "status": 200,
        "traceId": "tr-9981",
        "data": {
            "total": 2,
            "items": [
                { "id": 10, "handle": "alice", "vip": true, "org": { "tier": "gold" } },
                { "id": 20, "handle": "bob",   "vip": false, "org": { "tier": "enterprise" } }
            ]
        }
    }"#;

    // Source 4 (Database SQL/ClickHouse/Mongo typed query result): `db_settlements` (`file_4` / `t4`)
    let db_cols = vec![
        DbColumnInput {
            name: "order_id".into(),
            data_type: Some("BIGINT".into()),
        },
        DbColumnInput {
            name: "settled_amount".into(),
            data_type: Some("DOUBLE".into()),
        },
        DbColumnInput {
            name: "paid".into(),
            data_type: Some("BOOLEAN".into()),
        },
        DbColumnInput {
            name: "settled_at".into(),
            data_type: Some("TIMESTAMP".into()),
        },
    ];
    let db_rows = vec![
        vec![json!(1001), json!(190.0), json!(true), json!("2026-12-01 10:15:00")],
        vec![json!(1002), json!(475.0), json!(true), json!("2026-12-02 14:30:00")],
        vec![json!(1003), json!(100.0), json!(false), json!("2026-12-03 09:00:00")],
    ];

    let mut session = FederatedDuckSession::new().expect("open session");

    let s3_meta = session
        .mount_file(MountFileOptions {
            path: s3_parquet_path.to_string_lossy().into_owned(),
            preferred_alias: Some("orders".into()),
            source_kind: Some("s3".into()),
            display_source: Some("s3://analytics-lake/2026/orders.parquet".into()),
            sheet_name: None,
            owned_temp_file: false,
        })
        .expect("mount s3 zstd parquet");
    assert_eq!(s3_meta.alias, "s3_orders");

    let excel_meta = session
        .mount_file(MountFileOptions {
            path: xlsx_path.to_string_lossy().into_owned(),
            preferred_alias: None,
            source_kind: Some("local".into()),
            display_source: None,
            sheet_name: None,
            owned_temp_file: false,
        })
        .expect("mount xlsx");
    assert_eq!(excel_meta.alias, "sku_catalog");
    assert_eq!(excel_meta.format, "Excel");
    assert_eq!(excel_meta.active_sheet.as_deref(), Some("Catalog2026"));

    let api_meta = session
        .mount_api_json("users", api_json_body, Some("GET /api/v1/users".into()))
        .expect("mount api json");
    assert_eq!(api_meta.alias, "api_users");
    assert_eq!(api_meta.row_count_hint, Some(2));

    let db_meta = session
        .mount_db_result(
            "settlements",
            &db_cols,
            &db_rows,
            Some("PostgreSQL · prod.settlements".into()),
        )
        .expect("mount db result");
    assert_eq!(db_meta.alias, "db_settlements");
    assert_eq!(db_meta.row_count_hint, Some(3));

    // Single cross-source federated JOIN across S3 ZSTD Parquet + Local Excel .xlsx + API nested JSON + DB query result!
    let join_sql = "
        SELECT
            o.order_id,
            u.handle,
            u.org.tier AS org_tier,
            c.title AS product_title,
            ROUND(o.qty * c.unit_price - CAST(o.discount AS DOUBLE), 2) AS expected_net,
            d.settled_amount,
            ABS((o.qty * c.unit_price - CAST(o.discount AS DOUBLE)) - d.settled_amount) < 0.001 AS reconciled
        FROM s3_orders o
        JOIN sku_catalog c ON o.sku = c.sku
        JOIN api_users u ON o.user_id = u.id
        JOIN db_settlements d ON o.order_id = d.order_id
        WHERE c.active = true AND d.paid = true
        ORDER BY o.order_id ASC;
    ";
    let res = session.query(join_sql, None).expect("execute 4-source federated JOIN");
    assert_eq!(res.rows.len(), 2);
    assert_eq!(
        res.rows[0],
        vec![
            json!(1001),
            json!("alice"),
            json!("gold"),
            json!("FastShell Pro"),
            json!(190.0),
            json!(190.0),
            json!(true),
        ]
    );
    assert_eq!(
        res.rows[1],
        vec![
            json!(1002),
            json!("bob"),
            json!("enterprise"),
            json!("FastShell Enterprise"),
            json!(475.0),
            json!(475.0),
            json!(true),
        ]
    );

    // Also verify positional aliases (`file_1..file_4` and `t1..t4`) resolve identically in the same session!
    let alias_check = session
        .query(
            "SELECT COUNT(*) FROM file_1 a JOIN t2 b ON a.sku = b.sku JOIN file_3 c ON a.user_id = c.id JOIN t4 d ON a.order_id = d.order_id;",
            None,
        )
        .expect("positional alias 4-way join");
    assert_eq!(alias_check.rows[0][0], json!(3));

    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn parquet_v2_all_codecs_nested_types_and_extensionless_multisheet_xlsx() {
    let dir = unique_test_dir("codecs-v2-xlsx");

    let gen = Connection::open_in_memory().unwrap();
    // Test ZSTD, LZ4_RAW, SNAPPY, GZIP + PARQUET_VERSION V2 (DataPageV2 & DELTA_BINARY_PACKED) + nested LIST & STRUCT + TIMESTAMP & DECIMAL
    for (idx, (codec, ver_clause)) in [
        ("ZSTD", ", PARQUET_VERSION 'V2'"),
        ("LZ4_RAW", ", PARQUET_VERSION 'V2'"),
        ("SNAPPY", ""),
        ("GZIP", ""),
    ]
    .iter()
    .enumerate()
    {
        let p = dir.join(format!("codec_{idx}_{}.parquet", codec.to_lowercase()));
        let escaped = p.to_string_lossy().replace('\'', "''");
        gen.execute_batch(&format!(
            "COPY (
                SELECT
                    i AS seq,
                    TIMESTAMP '2026-06-15 08:30:00' + INTERVAL (i) MINUTE AS ts,
                    CAST(i * 9.99 AS DECIMAL(12, 2)) AS price,
                    ['tag_' || CAST(i AS VARCHAR), 'common'] AS tags,
                    {{'nested_id': i * 10, 'flag': (i % 2 = 0)}} AS payload
                FROM range(1, 501) t(i)
            ) TO '{escaped}' (FORMAT PARQUET, CODEC '{codec}'{ver_clause});"
        ))
        .unwrap_or_else(|e| panic!("generate parquet codec {codec}: {e}"));

        let mut sess = FederatedDuckSession::new().unwrap();
        let meta = sess
            .mount_file(MountFileOptions {
                path: p.to_string_lossy().into_owned(),
                preferred_alias: None,
                source_kind: Some("local".into()),
                display_source: None,
                sheet_name: None,
                owned_temp_file: false,
            })
            .unwrap_or_else(|e| panic!("mount parquet codec {codec}: {e}"));
        assert_eq!(meta.row_count_hint, Some(500));

        let res = sess
            .query(
                "SELECT COUNT(*), SUM(seq), MAX(payload.nested_id), SUM( price ) FROM file_1 WHERE list_contains(tags, 'common');",
                None,
            )
            .unwrap();
        assert_eq!(res.rows[0][0], json!(500));
        assert_eq!(res.rows[0][1], json!(125_250));
        assert_eq!(res.rows[0][2], json!(5000));
        assert_eq!(res.rows[0][3], json!("1251247.50"));
    }

    // Create a multi-sheet .xlsx file AND copy it to an extensionless path (`raw_upload_blob`)
    // to verify PK\x03\x04 ZIP magic detection never decodes .xlsx as binary garbage!
    let xlsx_orig = dir.join("multi.xlsx");
    let xlsx_no_ext = dir.join("raw_upload_blob");
    {
        let mut wb = Workbook::new();
        let s1 = wb.add_worksheet();
        s1.set_name("Q1").unwrap();
        s1.write_string(0, 0, "quarter").unwrap();
        s1.write_string(0, 1, "rev").unwrap();
        s1.write_string(1, 0, "2026-Q1").unwrap();
        s1.write_number(1, 1, 1200.0).unwrap();

        let s2 = wb.add_worksheet();
        s2.set_name("Q2").unwrap();
        s2.write_string(0, 0, "quarter").unwrap();
        s2.write_string(0, 1, "rev").unwrap();
        s2.write_string(1, 0, "2026-Q2").unwrap();
        s2.write_number(1, 1, 3400.0).unwrap();
        wb.save(&xlsx_orig).unwrap();
    }
    fs::copy(&xlsx_orig, &xlsx_no_ext).unwrap();

    let mut sess = FederatedDuckSession::new().unwrap();
    let m_no_ext = sess
        .mount_file(MountFileOptions {
            path: xlsx_no_ext.to_string_lossy().into_owned(),
            preferred_alias: None,
            source_kind: Some("local".into()),
            display_source: None,
            sheet_name: Some("Q2".into()),
            owned_temp_file: false,
        })
        .expect("mount extensionless xlsx via ZIP magic");
    assert_eq!(m_no_ext.format, "Excel");
    assert_eq!(m_no_ext.sheets, vec!["Q1".to_string(), "Q2".to_string()]);
    assert_eq!(m_no_ext.active_sheet.as_deref(), Some("Q2"));

    let q_res = sess.query("SELECT quarter, rev FROM t1;", None).unwrap();
    assert_eq!(q_res.rows[0], vec![json!("2026-Q2"), json!(3400)]);

    let _ = fs::remove_dir_all(&dir);
}
