//! Cross-process end-to-end tests: the real `fastshell-plugin-duckdb --daemon` binary driven by the
//! zero-C++ `fastshell-filesql-client` (`DuckdbPluginClient`) exactly as the macOS FFI, `fs` CLI/MCP
//! and Tauri hosts use it.

use duckdb::Connection;
use fastshell_filesql_client::{DuckdbPluginClient, PluginErrorCode, DUCKDB_PLUGIN_BIN_ENV};
use rust_xlsxwriter::Workbook;
use serde_json::{json, Value};
use std::fs;
use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::sync::Once;

const PLUGIN_BIN: &str = env!("CARGO_BIN_EXE_fastshell-plugin-duckdb");

fn init_plugin_env() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| {
        // SAFETY: set once before any client in this test process spawns a daemon.
        unsafe { std::env::set_var(DUCKDB_PLUGIN_BIN_ENV, PLUGIN_BIN) };
    });
}

fn unique_test_dir(tag: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!(
        "fastshell-duckdb-daemon-{tag}-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos()
    ));
    fs::create_dir_all(&dir).expect("create test dir");
    dir
}

fn call(client: &DuckdbPluginClient, sid: &str, req: Value) -> Value {
    client
        .session_call_value(sid, &req)
        .unwrap_or_else(|e| panic!("session call {req} failed: {e}"))
}

#[test]
fn daemon_over_310k_rows_zero_truncation_across_process_boundary() {
    init_plugin_env();
    let dir = unique_test_dir("320k");
    let parquet = dir.join("massive_events.parquet");
    let csv = dir.join("massive_ledger.csv");

    let total_parquet_rows: i64 = 320_000;
    let expected_parquet_sum: i64 = total_parquet_rows * (total_parquet_rows + 1) / 2;
    {
        let gen = Connection::open_in_memory().unwrap();
        gen.execute_batch(&format!(
            "COPY (SELECT i AS id, i AS amount, CAST(i * 1.25 AS DECIMAL(18, 2)) AS precise_fee,
                     {{'region': CASE WHEN i % 2 = 0 THEN 'APAC' ELSE 'EMEA' END}} AS meta
                   FROM range(1, {}) t(i))
             TO '{}' (FORMAT PARQUET, CODEC 'ZSTD', ROW_GROUP_SIZE 65536);",
            total_parquet_rows + 1,
            parquet.to_string_lossy().replace('\'', "''")
        ))
        .unwrap();
    }
    let total_csv_rows: i64 = 315_000;
    let expected_csv_sum: i64 = total_csv_rows * (total_csv_rows + 1) / 2;
    {
        let mut w = BufWriter::new(fs::File::create(&csv).unwrap());
        writeln!(w, "seq_id,bucket,delta").unwrap();
        for i in 1..=total_csv_rows {
            writeln!(w, "{i},b{},{i}", i % 5).unwrap();
        }
        w.flush().unwrap();
    }

    let client = DuckdbPluginClient::new();
    let sid = DuckdbPluginClient::new_session_id("test-320k");
    let m1 = call(&client, &sid, json!({"op": "mountFile", "path": parquet, "sourceKind": "local"}));
    assert_eq!(m1["alias"], json!("massive_events"));
    assert_eq!(m1["rowCountHint"], json!(total_parquet_rows));
    let m2 = call(&client, &sid, json!({"op": "mountFile", "path": csv}));
    assert_eq!(m2["fileAlias"], json!("file_2"));
    assert_eq!(m2["rowCountHint"], json!(total_csv_rows));

    let agg = call(
        &client,
        &sid,
        json!({"op": "query", "sql": "SELECT COUNT(*), SUM(amount), SUM(precise_fee) FROM file_1"}),
    );
    assert_eq!(agg["truncated"], json!(false));
    assert_eq!(agg["rows"][0][0], json!(total_parquet_rows));
    assert_eq!(agg["rows"][0][1], json!(expected_parquet_sum));
    assert_eq!(agg["rows"][0][2], json!("64000200000.00"));

    let agg_csv = call(&client, &sid, json!({"op": "query", "sql": "SELECT COUNT(*), SUM(delta) FROM t2"}));
    assert_eq!(agg_csv["rows"][0][0], json!(total_csv_rows));
    assert_eq!(agg_csv["rows"][0][1], json!(expected_csv_sum));

    // Preview pagination crosses the pipe intact (5,000 rows) while the engine keeps 100% of rows.
    let preview = call(
        &client,
        &sid,
        json!({"op": "query", "sql": "SELECT id, meta.region AS region FROM massive_events ORDER BY id"}),
    );
    assert_eq!(preview["rows"].as_array().unwrap().len(), 5_000);
    assert_eq!(preview["truncated"], json!(true));
    assert_eq!(preview["rows"][0], json!([1, "EMEA"]));

    // Large explicit preview (50,000 rows) through the NDJSON channel.
    let big = call(
        &client,
        &sid,
        json!({"op": "query", "sql": "SELECT seq_id, bucket FROM massive_ledger ORDER BY seq_id", "maxRows": 50_000}),
    );
    assert_eq!(big["rows"].as_array().unwrap().len(), 50_000);
    assert_eq!(big["rows"][49_999], json!([50_000, "b0"]));

    assert!(client.close_session(&sid));
    assert_eq!(client.live_worker_count(), 0, "daemon must exit after its last session closes");
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn daemon_four_source_federated_join_s3_excel_api_db() {
    init_plugin_env();
    let dir = unique_test_dir("four-source");

    // S3-staged ZSTD parquet (owned temp file: deleted by the daemon on unmount/close)
    let s3_parquet = dir.join("s3_orders_staged.parquet");
    {
        let gen = Connection::open_in_memory().unwrap();
        gen.execute_batch(&format!(
            "COPY (SELECT * FROM (VALUES
                (1001, 10, 'SKU-PRO', 2, CAST(10.00 AS DECIMAL(10,2))),
                (1002, 20, 'SKU-ENT', 1, CAST(25.50 AS DECIMAL(10,2))),
                (1003, 10, 'SKU-ADD', 4, CAST(0.00 AS DECIMAL(10,2)))
             ) AS v(order_id, user_id, sku, qty, discount)) TO '{}' (FORMAT PARQUET, CODEC 'ZSTD');",
            s3_parquet.to_string_lossy().replace('\'', "''")
        ))
        .unwrap();
    }
    let xlsx = dir.join("sku_catalog.xlsx");
    {
        let mut wb = Workbook::new();
        let sh = wb.add_worksheet();
        sh.set_name("Catalog2026").unwrap();
        for (c, h) in ["sku", "title", "unit_price", "active"].iter().enumerate() {
            sh.write_string(0, c as u16, *h).unwrap();
        }
        let rows = [
            ("SKU-PRO", "FastShell Pro", 100.0, true),
            ("SKU-ENT", "FastShell Enterprise", 500.5, true),
            ("SKU-ADD", "Legacy Addon", 25.0, false),
        ];
        for (r, (sku, title, price, active)) in rows.iter().enumerate() {
            let r = (r + 1) as u32;
            sh.write_string(r, 0, *sku).unwrap();
            sh.write_string(r, 1, *title).unwrap();
            sh.write_number(r, 2, *price).unwrap();
            sh.write_boolean(r, 3, *active).unwrap();
        }
        wb.save(&xlsx).unwrap();
    }
    // Multi-line JSON body exercises NDJSON framing (raw newlines must never break the channel).
    let api_body = "{\n  \"status\": 200,\n  \"data\": {\n    \"items\": [\n      { \"id\": 10, \"handle\": \"alice\", \"org\": { \"tier\": \"gold\" } },\n      { \"id\": 20, \"handle\": \"bob\\nline2\", \"org\": { \"tier\": \"enterprise\" } }\n    ]\n  }\n}";

    let client = DuckdbPluginClient::new();
    let sid = DuckdbPluginClient::new_session_id("test-join");
    let s3 = call(
        &client,
        &sid,
        json!({"op": "mountFile", "path": s3_parquet, "preferredAlias": "orders", "sourceKind": "s3",
               "displaySource": "s3://lake/2026/orders.parquet", "ownedTempFile": true}),
    );
    assert_eq!(s3["alias"], json!("s3_orders"));
    let xl = call(&client, &sid, json!({"op": "mountFile", "path": xlsx}));
    assert_eq!(xl["alias"], json!("sku_catalog"));
    assert_eq!(xl["format"], json!("Excel"));
    let sheets = call(&client, &sid, json!({"op": "listExcelSheets", "path": xlsx}));
    assert_eq!(sheets, json!(["Catalog2026"]));
    let api = call(
        &client,
        &sid,
        json!({"op": "mountApiJson", "name": "users", "jsonBody": api_body, "displaySource": "GET /api/v1/users"}),
    );
    assert_eq!(api["alias"], json!("api_users"));
    assert_eq!(api["rowCountHint"], json!(2));
    let db = call(
        &client,
        &sid,
        json!({"op": "mountDbResult", "name": "settlements",
               "columns": [{"name": "order_id", "dataType": "BIGINT"}, {"name": "settled_amount", "dataType": "DOUBLE"},
                           {"name": "paid", "dataType": "BOOLEAN"}],
               "rows": [[1001, 190.0, true], [1002, 475.0, true], [1003, 100.0, false]],
               "displaySource": "PostgreSQL · prod.settlements"}),
    );
    assert_eq!(db["alias"], json!("db_settlements"));

    let res = call(
        &client,
        &sid,
        json!({"op": "query", "sql": "SELECT o.order_id, u.handle, u.org.tier, c.title,
                    ROUND(o.qty * c.unit_price - CAST(o.discount AS DOUBLE), 2) AS net, d.settled_amount
               FROM s3_orders o JOIN sku_catalog c ON o.sku = c.sku
               JOIN api_users u ON o.user_id = u.id JOIN db_settlements d ON o.order_id = d.order_id
               WHERE c.active AND d.paid ORDER BY o.order_id"}),
    );
    assert_eq!(res["rows"].as_array().unwrap().len(), 2);
    assert_eq!(res["rows"][0], json!([1001, "alice", "gold", "FastShell Pro", 190.0, 190.0]));
    assert_eq!(res["rows"][1], json!([1002, "bob\nline2", "enterprise", "FastShell Enterprise", 475.0, 475.0]));
    assert_eq!(res["tables"].as_array().unwrap().len(), 4);

    // Engine-level SQL errors come back as plain errors (no plugin code) and keep the session alive.
    let bad = client.session_call_value(&sid, &json!({"op": "query", "sql": "SELECT * FROM no_such_table"}));
    let msg = bad.unwrap_err();
    assert!(!msg.starts_with("DUCKDB_PLUGIN_"), "{msg}");
    let tables = call(&client, &sid, json!({"op": "listTables"}));
    assert_eq!(tables.as_array().unwrap().len(), 4);

    // Unmount the S3 table: the daemon deletes the owned staged temp file.
    call(&client, &sid, json!({"op": "unmount", "alias": "s3_orders"}));
    assert!(!s3_parquet.exists(), "owned S3 staging file must be deleted on unmount");

    assert!(client.close_session(&sid));
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn daemon_crash_is_reported_and_auto_restarted() {
    init_plugin_env();
    let dir = unique_test_dir("crash");
    let csv = dir.join("t.csv");
    fs::write(&csv, "a,b\n1,2\n3,4\n").unwrap();

    let client = DuckdbPluginClient::new();
    let sid = DuckdbPluginClient::new_session_id("test-crash");
    call(&client, &sid, json!({"op": "mountFile", "path": csv}));
    assert_eq!(client.live_worker_count(), 1);

    client.debug_kill_all_workers();
    let err = client
        .session_call_raw(&sid, &json!({"op": "query", "sql": "SELECT SUM(a) FROM t"}).to_string())
        .unwrap_err();
    assert_eq!(err.code, PluginErrorCode::Crashed);
    assert!(err.to_string().starts_with("DUCKDB_PLUGIN_CRASHED: "));

    // Next call transparently respawns a fresh daemon (session state reset -> re-mount works).
    call(&client, &sid, json!({"op": "mountFile", "path": csv}));
    let res = call(&client, &sid, json!({"op": "query", "sql": "SELECT SUM(a), SUM(b) FROM t"}));
    assert_eq!(res["rows"][0], json!([4, 6]));
    assert!(client.close_session(&sid));
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn one_shot_query_and_ping_and_concurrent_sessions() {
    init_plugin_env();
    let dir = unique_test_dir("oneshot");
    let a = dir.join("customers.csv");
    let b = dir.join("tiers.json");
    fs::write(&a, "customer_id,amount\n1,100\n2,50\n1,450\n3,100\n").unwrap();
    fs::write(&b, r#"[{"customer_id":1,"tier":"VIP"},{"customer_id":2,"tier":"STANDARD"},{"customer_id":3,"tier":"STANDARD"}]"#).unwrap();

    let client = DuckdbPluginClient::new();
    let ping = client.ping().expect("ping");
    assert_eq!(ping["protocol"], json!(1));
    assert_eq!(ping["id"], json!("duckdb"));

    let res = client
        .one_shot_query(
            &[a.to_string_lossy().into_owned(), b.to_string_lossy().into_owned()],
            "SELECT t2.tier, SUM(file_1.amount) AS total FROM file_1 JOIN t2 ON file_1.customer_id = t2.customer_id GROUP BY t2.tier ORDER BY total DESC",
            Some(100),
        )
        .expect("one shot");
    assert_eq!(res["rows"], json!([["VIP", 550], ["STANDARD", 150]]));

    // Concurrent sessions on parallel threads are pinned to pooled daemons and stay isolated.
    let client = std::sync::Arc::new(client);
    let handles: Vec<_> = (0..4)
        .map(|i| {
            let client = std::sync::Arc::clone(&client);
            let a = a.clone();
            std::thread::spawn(move || {
                let sid = DuckdbPluginClient::new_session_id(&format!("par{i}"));
                call(&client, &sid, json!({"op": "mountFile", "path": a, "preferredAlias": format!("c{i}")}));
                let r = call(&client, &sid, json!({"op": "query", "sql": format!("SELECT SUM(amount) * {i} FROM c{i}")}));
                let tables = call(&client, &sid, json!({"op": "listTables"}));
                assert_eq!(tables.as_array().unwrap().len(), 1, "sessions must be isolated");
                assert!(client.close_session(&sid));
                r["rows"][0][0].clone()
            })
        })
        .collect();
    let sums: Vec<Value> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    assert_eq!(sums, vec![json!(0), json!(700), json!(1400), json!(2100)]);
    assert_eq!(client.live_worker_count(), 0);
    let _ = fs::remove_dir_all(&dir);
}

#[test]
fn raw_ndjson_protocol_and_eof_exit() {
    let mut child = Command::new(PLUGIN_BIN)
        .arg("--daemon")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .expect("spawn daemon");
    let mut stdin = child.stdin.take().unwrap();
    let mut out = BufReader::new(child.stdout.take().unwrap());
    let mut roundtrip = |line: &str| -> Value {
        stdin.write_all(line.as_bytes()).unwrap();
        stdin.write_all(b"\n").unwrap();
        stdin.flush().unwrap();
        let mut resp = String::new();
        out.read_line(&mut resp).unwrap();
        serde_json::from_str(&resp).unwrap()
    };
    let ping = roundtrip(r#"{"requestId":1,"op":"ping"}"#);
    assert_eq!(ping["requestId"], json!(1));
    assert_eq!(ping["ok"], json!(true));
    assert_eq!(ping["data"]["protocol"], json!(1));
    let open = roundtrip(r#"{"requestId":2,"op":"session_open","sessionId":"s1"}"#);
    assert_eq!(open["data"]["sessionId"], json!("s1"));
    let q = roundtrip(r#"{"requestId":3,"op":"session_call","sessionId":"s1","payload":{"op":"query","sql":"SELECT 40 + 2 AS answer"}}"#);
    assert_eq!(q["data"]["ok"], json!(true));
    assert_eq!(q["data"]["data"]["rows"][0][0], json!(42));
    let unknown = roundtrip(r#"{"requestId":4,"op":"session_call","sessionId":"nope","payload":{"op":"listTables"}}"#);
    assert_eq!(unknown["ok"], json!(false));
    assert_eq!(unknown["code"], json!("UNKNOWN_SESSION"));
    let bad = roundtrip("not json");
    assert_eq!(bad["code"], json!("BAD_REQUEST"));
    drop(roundtrip);
    drop(stdin); // EOF -> graceful exit
    let status = child.wait().unwrap();
    assert!(status.success());

    let info = Command::new(PLUGIN_BIN).arg("--plugin-info").output().unwrap();
    assert!(info.status.success());
    let v: Value = serde_json::from_slice(&info.stdout).unwrap();
    assert_eq!(v["id"], json!("duckdb"));
    assert_eq!(v["protocol"], json!(1));
}
