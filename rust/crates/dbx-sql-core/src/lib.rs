#![recursion_limit = "256"]

pub use dbx_types::{database_manifest, models, types};

mod cypher_read_only;

#[cfg(feature = "extra-dialects")]
pub mod dml_preview_sql;
#[cfg(feature = "extra-dialects")]
pub mod mysql_ddl_normalize;
pub mod mysql_event_sql;
#[cfg(feature = "extra-dialects")]
pub mod object_source_sql;
#[cfg(feature = "extra-dialects")]
pub mod oracle_type_migration_sql;
#[cfg(feature = "extra-dialects")]
pub mod oracle_view_rename;
pub mod query_execution_sql;
pub mod sql;
#[cfg(feature = "extra-dialects")]
pub mod sql_analysis;
#[cfg(feature = "extra-dialects")]
pub mod sql_diagnostics;
#[cfg(feature = "extra-dialects")]
pub mod sql_editability;
pub mod sql_error_position;
pub mod sql_risk;
#[cfg(feature = "extra-dialects")]
pub mod sql_syntax;
#[cfg(feature = "extra-dialects")]
pub mod sqlserver_temporal;
pub mod tdsql_mysql;
#[cfg(feature = "extra-dialects")]
pub mod value_literals;
