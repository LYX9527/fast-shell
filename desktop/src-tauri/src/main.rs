#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod api_ws_vdb_ext;
mod app_updater;
mod commands_api_vdb;
mod commands_db;
mod commands_rdp_sys;
mod commands_services;
mod commands_ssh;
mod db_ext;
mod db_host;
mod file_sql_host;
mod file_sql_loaders;
mod grpc_codec;
mod grpc_h2;
mod grpc_host;
mod grpc_hpack;
mod grpc_proto;
mod incident_report;
mod k8s_host;
mod k8s_kubeconfig;
mod k8s_ws;
mod kafka_daemon;
mod mcp_host;
mod migration_preview;
mod mongo_daemon;
mod net_diag_host;
mod parquet_reader;
mod parquet_thrift;
mod plugin_manager;
mod plugin_updater;
mod proc_util;
mod rdp_vnc_host;
mod release_verify;
mod s3_oss_host;
mod s3_sigv4;
mod services_host;
mod sql_wire;
mod ssh_ops_vault;
mod sync_migration;
mod system_and_diagnostics;
mod terminal_ssh;
mod tier2_commands;
mod tier3_commands;
mod vault;
mod vectordb_api_host;
mod x509_inspect;

use commands_api_vdb::*;
pub(crate) use commands_db::FlexibleSessionId;
use commands_db::*;
pub(crate) use commands_rdp_sys::apply_native_window_theme_one;
use commands_rdp_sys::*;
pub(crate) use commands_services::{find_profile, resolve_profile_arg};
use commands_services::*;
use commands_ssh::*;
use db_host::DatabaseHost;
use rdp_vnc_host::RemoteDesktopHost;
use services_host::ServicesHost;
use std::sync::Arc;
use tauri::Manager;
use terminal_ssh::TerminalManager;
use vault::WorkbenchStore;

pub struct AppState {
    pub store: Arc<WorkbenchStore>,
    pub terminal: Arc<TerminalManager>,
    pub db: DatabaseHost,
    pub services: ServicesHost,
    pub mongo: mongo_daemon::MongoDaemonManager,
    pub k8s: Arc<k8s_host::K8sHost>,
    pub desktop: RemoteDesktopHost,
    pub mcp: Arc<mcp_host::McpGatewayHost>,
}

fn main() {
    let store = Arc::new(WorkbenchStore::new());
    let terminal = TerminalManager::new(Arc::clone(&store));
    let mcp = mcp_host::McpGatewayHost::new(store.root_dir().to_path_buf());
    let mcp_for_setup = Arc::clone(&mcp);
    let app_state = AppState {
        store,
        terminal: Arc::clone(&terminal),
        db: DatabaseHost::new(),
        services: ServicesHost::new(),
        mongo: mongo_daemon::MongoDaemonManager::new(),
        k8s: Arc::new(k8s_host::K8sHost::new()),
        desktop: RemoteDesktopHost::new(),
        mcp,
    };

    tauri::Builder::default()
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_clipboard_manager::init())
        .manage(app_state)
        .setup(move |app| {
            if let Some(win) = app.get_webview_window("main") {
                let _ = win.set_decorations(false);
                let _ = win.set_shadow(true);
            }
            let initial_theme = app
                .state::<AppState>()
                .store
                .load_settings()
                .theme;
            apply_native_window_theme(app.handle(), &initial_theme);
            terminal.attach_app(app.handle().clone());
            mcp_for_setup.attach_app(app.handle().clone());
            tauri::async_runtime::spawn(async move {
                mcp_for_setup.start_if_enabled().await;
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            workbench_bootstrap,
            window_minimize,
            window_toggle_maximize,
            window_is_maximized,
            window_start_dragging,
            window_close,
            save_connection_profile,
            delete_connection_profile,
            get_profile_secret,
            delete_profile_secret,
            save_workbench_settings,
            save_connection_groups,
            save_saved_workspaces,
            save_command_snippets,
            save_api_requests,
            save_api_library,
            api_secret_set,
            api_secret_get,
            kv_get,
            kv_set,
            import_connections_file,
            preview_connections_file,
            export_connections_file,
            export_encrypted_backup,
            import_encrypted_backup,
            sync_e2ee_push,
            sync_e2ee_pull,
            read_local_text_file,
            write_local_text_file,
            write_local_binary_base64,
            sys_environment_info,
            sys_open_target,
            sys_reveal_path,
            sys_reload_settings_disk,
            diag_status,
            diag_record,
            diag_preview,
            diag_clear,
            audit_record,
            audit_search,
            audit_export,
            audit_clear,
            copy_concealed_secret,
            software_check_updates,
            app_updater::download_and_install_app_update,
            app_updater::save_app_update_installer,
            plugin_list_statuses,
            check_plugin_updates,
            plugin_import_offline,
            plugin_download_install,
            plugin_remove,
            term_open_local,
            term_open_ssh,
            term_open_telnet,
            term_open_serial,
            term_list_serial_ports,
            term_open_mosh,
            term_reply_challenge,
            term_write,
            term_broadcast_write,
            term_resize,
            term_close,
            term_start_recording,
            term_stop_recording,
            ssh_start_forward,
            ssh_stop_forward,
            ssh_list_forwards,
            ssh_probe_metrics,
            ssh_probe_facts,
            ssh_deploy_public_key,
            ssh_server_processes,
            ssh_server_ports,
            ssh_server_kill,
            ssh_key_vault_list,
            ssh_key_vault_generate,
            ssh_key_vault_import,
            ssh_key_vault_delete,
            local_fs_list_dir,
            local_fs_stat_paths,
            sftp_list_dir,
            sftp_cancel_active,
            sftp_remote_copy,
            sftp_upload_dir,
            sftp_download_dir,
            sftp_read_text,
            sftp_save_text,
            sftp_mkdir,
            sftp_rename,
            sftp_delete,
            sftp_delete_recursive,
            sftp_download,
            sftp_upload,
            sftp_upload_file,
            sftp_chmod,
            ssh_docker_probe,
            ssh_docker_list,
            ssh_docker_inspect,
            ssh_docker_action,
            ssh_docker_stats,
            ssh_docker_open_stream,
            ssh_agent_exec,
            local_agent_exec,
            db_connect,
            db_test_connection,
            db_disconnect,
            db_toggle_sqlite_writable,
            db_switch_database,
            db_list_databases,
            db_list_objects,
            db_get_columns,
            db_get_ddl,
            db_fetch_table_data,
            db_execute_sql,
            db_execute_sql_ex,
            db_cancel_query,
            db_tx_control,
            db_export_data,
            db_run_sql_file,
            db_import_data,
            db_get_table_structure,
            db_manage_index_or_fk,
            db_list_processes,
            db_kill_process,
            db_ai_schema_universal,
            db_ai_sample_universal,
            db_mutate_cell,
            db_mutate_batch_edit,
            db_mutate_insert,
            db_mutate_batch_insert,
            db_mutate_delete,
            db_admin_database,
            db_catalog_admin,
            db_list_users,
            db_admin_user,
            db_create_user,
            db_create_table,
            db_admin_table,
            kafka_health,
            kafka_list_topics,
            kafka_describe_topic,
            kafka_create_topic,
            kafka_delete_topic,
            kafka_list_groups,
            kafka_describe_group,
            kafka_delete_group,
            kafka_receive,
            kafka_fetch_messages,
            kafka_produce_message,
            kafka_produce,
            kafka_reset_group_offsets,
            kafka_alter_topic_configs,
            kafka_create_partitions,
            redis_connect,
            redis_disconnect,
            redis_scan,
            redis_get_key,
            redis_mutate_entry,
            redis_set_key,
            redis_rename_key,
            redis_expire_key,
            redis_delete_key,
            redis_raw_command,
            redis_slowlog,
            redis_pubsub_start,
            redis_pubsub_stop,
            redis_publish,
            mqtt_connect,
            mqtt_subscribe,
            mqtt_unsubscribe,
            mqtt_publish,
            mqtt_disconnect,
            vdb_test_connection,
            vdb_list_collections,
            vdb_create_collection,
            vdb_delete_collection,
            vdb_query_points,
            vdb_describe_collection,
            vdb_insert_entities,
            vdb_delete_entities,
            vdb_collection_memory,
            vectordb_test_connection,
            vectordb_list_collections,
            vectordb_collection_detail,
            vectordb_create_collection,
            vectordb_drop_collection,
            vectordb_query_points,
            vectordb_insert_points,
            vectordb_delete_points,
            api_send_request,
            api_execute_request,
            api_save_binary_response,
            api_cancel_request,
            api_clear_cookie_jar,
            api_sse_connect,
            api_sse_disconnect,
            api_ws_connect,
            api_ws_send,
            api_ws_disconnect,
            api_e2e_assert_sql,
            api_e2e_assert_redis,
            api_parse_curl,
            ai_draft_query,
            ai_fetch_models,
            ai_probe_service,
            ai_query_balance,
            ai_assistant_chat,
            ai_embed_text,
            vnc_connect,
            vnc_pointer,
            vnc_key,
            vnc_clipboard_send,
            vnc_disconnect,
            rdp_open_system_client,
            rdp_connect,
            rdp_confirm_cert,
            rdp_input,
            rdp_resize,
            rdp_clipboard_focus,
            rdp_clipboard_send,
            rdp_clipboard_send_files,
            rdp_disconnect,
            tier2_commands::open_detached_window,
            tier2_commands::record_sync_tombstone,
            tier2_commands::get_sync_status,
            tier2_commands::delete_command_snippet,
            tier2_commands::delete_saved_workspace,
            tier2_commands::detect_and_preview_migration,
            tier2_commands::commit_migration_preview,
            tier2_commands::sftp_read_text_file,
            tier2_commands::ssh_probe_cwd,
            tier2_commands::sftp_stat_and_slice,
            tier2_commands::ssh_systemd_ops,
            tier2_commands::ssh_crontab_ops,
            tier2_commands::ssh_firewall_matrix,
            tier2_commands::probe_tcp_latency,
            tier2_commands::db_has_active_transaction,
            tier2_commands::db_fetch_full_lob,
            tier2_commands::db_list_extended_objects,
            tier2_commands::db_explain_query,
            tier2_commands::db_dump_database,
            tier2_commands::db_diff_schemas,
            tier2_commands::filesql_query,
            tier2_commands::filesql_export_sftp_and_open,
            tier2_commands::filesql_federated_op,
            tier3_commands::kafka_search_records,
            tier3_commands::kafka_replay_record,
            tier3_commands::kafka_decode_payload,
            tier3_commands::mongo_execute,
            tier3_commands::redis_prefix_stats_and_batch,
            tier3_commands::save_embedding_api_key,
            tier3_commands::has_embedding_api_key,
            tier3_commands::k8s_list_contexts,
            tier3_commands::k8s_list_resources,
            tier3_commands::k8s_pod_logs,
            tier3_commands::k8s_get_manifest,
            tier3_commands::k8s_apply_manifest,
            tier3_commands::k8s_restart_deployment,
            tier3_commands::k8s_delete_pod,
            tier3_commands::k8s_exec_command,
            tier3_commands::k8s_start_port_forward,
            tier3_commands::k8s_stop_port_forward,
            tier3_commands::k8s_list_port_forwards,
            tier3_commands::grpc_reflect_services,
            tier3_commands::grpc_invoke,
            tier3_commands::s3_list_buckets,
            tier3_commands::s3_list_objects,
            tier3_commands::s3_get_object_preview,
            tier3_commands::s3_put_object,
            tier3_commands::s3_download_object,
            tier3_commands::s3_delete_objects,
            tier3_commands::s3_presign_url,
            tier3_commands::s3_transfer_from_sftp,
            tier3_commands::run_network_diagnostic,
            tier3_commands::export_incident_report,
            mcp_host::mcp_gateway_status,
            mcp_host::mcp_gateway_set_config,
            mcp_host::mcp_gateway_client_config,
            mcp_host::mcp_gateway_audit_list,
            mcp_host::mcp_gateway_audit_clear,
        ])
        .run(tauri::generate_context!())
        .expect("error while running FastShell desktop workbench");
}
