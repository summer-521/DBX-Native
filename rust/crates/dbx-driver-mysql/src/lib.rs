#![recursion_limit = "256"]

pub use dbx_driver_support::db::*;
pub use dbx_driver_support::{db, execution, file_validator, wkb};
pub use dbx_sql_core::{mysql_event_sql, sql};
#[cfg(feature = "sql-dialect")]
pub use dbx_sql_dialect::sql_dialect;
#[cfg(not(feature = "sql-dialect"))]
pub mod sql_dialect {
    pub const DBX_LARGE_VALUE_BYTES_COLUMN_PREFIX: &str = "__DBX_LARGE_VALUE_BYTES_";
}
pub use dbx_types::{models, types};
pub use mysql_async::Conn as MySqlConn;

#[cfg(feature = "extra-dialects")]
pub mod dolt;
#[cfg(feature = "extra-dialects")]
pub mod doris;
#[cfg(feature = "extra-dialects")]
pub mod manticoresearch;
pub mod mysql;
#[cfg(feature = "extra-dialects")]
pub mod mysql_compatible;
mod mysql_data_charset;
#[cfg(feature = "extra-dialects")]
pub mod ob_oracle;
#[cfg(feature = "extra-dialects")]
pub mod oceanbase_mysql;
#[cfg(feature = "extra-dialects")]
pub mod starrocks;
#[cfg(feature = "extra-dialects")]
pub mod tidb;
