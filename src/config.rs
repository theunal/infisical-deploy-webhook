use std::{env, fmt, path::PathBuf, time::Duration};

pub const MIN_SECRET_LEN: usize = 16;
pub const DEFAULT_APP_DIR: &str = "/opt/app";
pub const DEFAULT_INFISICAL_PATH: &str = "/";
pub const DEFAULT_DEPLOY_ENV: &str = "prod";
pub const DEFAULT_WEBHOOK_PATH: &str = "/v1/update";
pub const DEFAULT_DEPLOY_TIMEOUT_SECS: u64 = 600;
pub const DEFAULT_LISTEN_ADDR: &str = "127.0.0.1:8000";
pub const DEFAULT_IDLE_EXIT_SECS: u64 = 60;
pub const DEFAULT_MAX_BODY_BYTES: usize = 16 * 1024;
pub const MAX_MAX_BODY_BYTES: usize = 1024 * 1024;
pub const DEFAULT_BODY_READ_TIMEOUT_SECS: u64 = 10;
pub const MAX_BODY_READ_TIMEOUT_SECS: u64 = 3600;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ConfigError(String);

impl ConfigError {
    fn new(message: impl Into<String>) -> Self {
        Self(message.into())
    }
}

impl fmt::Display for ConfigError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ConfigError {}

#[derive(Clone)]
pub struct Config {
    pub webhook_secret: String,
    pub app_dir: PathBuf,
    pub infisical_project_id: String,
    pub infisical_client_id: String,
    pub infisical_client_secret: String,
    pub infisical_path: String,
    pub default_env: String,
    pub webhook_path: String,
    pub deploy_timeout: Duration,
    pub listen_addr: String,
    pub idle_exit: Duration,
    pub max_body_bytes: usize,
    pub body_read_timeout: Duration,
}

impl Config {
    pub fn from_env() -> Result<Self, ConfigError> {
        Self::from_lookup(|name| match env::var(name) {
            Ok(value) => Ok(Some(value)),
            Err(env::VarError::NotPresent) => Ok(None),
            Err(env::VarError::NotUnicode(_)) => {
                Err(ConfigError::new(format!("{name} is not valid UTF-8")))
            }
        })
    }

    fn from_lookup<F>(mut lookup: F) -> Result<Self, ConfigError>
    where
        F: FnMut(&str) -> Result<Option<String>, ConfigError>,
    {
        let webhook_secret = lookup("DEPLOY_WEBHOOK_SECRET")?
            .filter(|value| !value.is_empty())
            .ok_or_else(|| ConfigError::new("DEPLOY_WEBHOOK_SECRET is missing"))?;
        validate_secret(&webhook_secret)?;

        let app_dir_raw = lookup("DEPLOY_APP_DIR")?.unwrap_or_else(|| DEFAULT_APP_DIR.to_owned());
        validate_app_dir(&app_dir_raw)?;
        let app_dir = PathBuf::from(&app_dir_raw);

        let infisical_project_id = lookup("INFISICAL_PROJECT_ID")?
            .filter(|value| !value.is_empty())
            .ok_or_else(|| ConfigError::new("INFISICAL_PROJECT_ID is missing"))?;
        validate_project_id(&infisical_project_id)?;

        let infisical_client_id = lookup("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID")?
            .filter(|value| !value.is_empty())
            .ok_or_else(|| ConfigError::new("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID is missing"))?;
        validate_credential("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID", &infisical_client_id)?;

        let infisical_client_secret = lookup("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET")?
            .filter(|value| !value.is_empty())
            .ok_or_else(|| ConfigError::new("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET is missing"))?;
        validate_credential(
            "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET",
            &infisical_client_secret,
        )?;

        let infisical_path =
            lookup("INFISICAL_PATH")?.unwrap_or_else(|| DEFAULT_INFISICAL_PATH.to_owned());
        validate_infisical_path(&infisical_path)?;

        let default_env =
            lookup("DEPLOY_DEFAULT_ENV")?.unwrap_or_else(|| DEFAULT_DEPLOY_ENV.to_owned());
        if !valid_env(&default_env) {
            return Err(ConfigError::new(format!(
                "DEPLOY_DEFAULT_ENV is invalid: {default_env:?}"
            )));
        }

        let webhook_path =
            lookup("WEBHOOK_PATH")?.unwrap_or_else(|| DEFAULT_WEBHOOK_PATH.to_owned());
        if !valid_webhook_path(&webhook_path) {
            return Err(ConfigError::new(format!(
                "WEBHOOK_PATH is invalid: {webhook_path:?}"
            )));
        }

        let deploy_timeout_secs = parse_u64(
            lookup("DEPLOY_TIMEOUT_SECS")?,
            "DEPLOY_TIMEOUT_SECS",
            DEFAULT_DEPLOY_TIMEOUT_SECS,
        )?;
        if deploy_timeout_secs == 0 {
            return Err(ConfigError::new(
                "DEPLOY_TIMEOUT_SECS must be greater than zero",
            ));
        }

        let listen_addr = lookup("LISTEN_ADDR")?.unwrap_or_else(|| DEFAULT_LISTEN_ADDR.to_owned());
        if listen_addr.trim().is_empty() {
            return Err(ConfigError::new("LISTEN_ADDR must not be empty"));
        }

        let idle_exit_secs = parse_u64(
            lookup("IDLE_EXIT_SECS")?,
            "IDLE_EXIT_SECS",
            DEFAULT_IDLE_EXIT_SECS,
        )?;

        let max_body_bytes = parse_u64(
            lookup("MAX_BODY_BYTES")?,
            "MAX_BODY_BYTES",
            DEFAULT_MAX_BODY_BYTES as u64,
        )?;
        if max_body_bytes == 0 || max_body_bytes > MAX_MAX_BODY_BYTES as u64 {
            return Err(ConfigError::new(format!(
                "MAX_BODY_BYTES must be between 1 and {MAX_MAX_BODY_BYTES}"
            )));
        }

        let body_read_timeout_secs = parse_u64(
            lookup("BODY_READ_TIMEOUT_SECS")?,
            "BODY_READ_TIMEOUT_SECS",
            DEFAULT_BODY_READ_TIMEOUT_SECS,
        )?;
        if body_read_timeout_secs == 0 || body_read_timeout_secs > MAX_BODY_READ_TIMEOUT_SECS {
            return Err(ConfigError::new(format!(
                "BODY_READ_TIMEOUT_SECS must be between 1 and {MAX_BODY_READ_TIMEOUT_SECS}"
            )));
        }

        Ok(Self {
            webhook_secret,
            app_dir,
            infisical_project_id,
            infisical_client_id,
            infisical_client_secret,
            infisical_path,
            default_env,
            webhook_path,
            deploy_timeout: Duration::from_secs(deploy_timeout_secs),
            listen_addr,
            idle_exit: Duration::from_secs(idle_exit_secs),
            max_body_bytes: max_body_bytes as usize,
            body_read_timeout: Duration::from_secs(body_read_timeout_secs),
        })
    }
}

fn parse_u64(raw: Option<String>, name: &str, default: u64) -> Result<u64, ConfigError> {
    match raw {
        None => Ok(default),
        Some(value) => value
            .trim()
            .parse::<u64>()
            .map_err(|_| ConfigError::new(format!("{name} is not a valid integer"))),
    }
}

fn validate_secret(secret: &str) -> Result<(), ConfigError> {
    if secret.len() < MIN_SECRET_LEN {
        return Err(ConfigError::new(format!(
            "DEPLOY_WEBHOOK_SECRET must be at least {MIN_SECRET_LEN} characters"
        )));
    }
    if secret.bytes().any(|b| b.is_ascii_control()) {
        return Err(ConfigError::new(
            "DEPLOY_WEBHOOK_SECRET must not contain control characters",
        ));
    }
    Ok(())
}

fn validate_app_dir(value: &str) -> Result<(), ConfigError> {
    if value.trim().is_empty() {
        return Err(ConfigError::new("DEPLOY_APP_DIR must not be empty"));
    }
    let path = PathBuf::from(value);
    if !path.is_absolute() {
        return Err(ConfigError::new("DEPLOY_APP_DIR must be an absolute path"));
    }
    if !path.is_dir() {
        return Err(ConfigError::new(format!(
            "DEPLOY_APP_DIR is not an existing directory: {value}"
        )));
    }
    Ok(())
}

/// Istekte `env` yoksa kullanilacak ortam adi ve istekteki `env` icin gecerli karakter kurali.
pub fn valid_env(s: &str) -> bool {
    !s.is_empty()
        && s.len() <= 64
        && !s.starts_with('-')
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn validate_project_id(value: &str) -> Result<(), ConfigError> {
    let valid = !value.is_empty()
        && !value.starts_with("replace-with-")
        && value.len() <= 128
        && !value.starts_with('-')
        && !value.chars().any(|c| c.is_whitespace() || c.is_control());
    if !valid {
        return Err(ConfigError::new(format!(
            "INFISICAL_PROJECT_ID is invalid: {value:?}"
        )));
    }
    Ok(())
}

/// Kimlik bilgisi degerini dogrular; hata mesajinda degeri asla yazmaz.
fn validate_credential(name: &str, value: &str) -> Result<(), ConfigError> {
    let valid = !value.is_empty()
        && !value.starts_with("replace-with-")
        && value.len() <= 512
        && !value.chars().any(|c| c.is_whitespace() || c.is_control());
    if !valid {
        return Err(ConfigError::new(format!("{name} is invalid")));
    }
    Ok(())
}

fn validate_infisical_path(value: &str) -> Result<(), ConfigError> {
    let valid = value == "/"
        || (!value.is_empty()
            && value.len() <= 512
            && value.starts_with('/')
            && !value.ends_with('/')
            && !value.contains("//")
            && !value.chars().any(char::is_control)
            && value[1..]
                .split('/')
                .all(|part| part != "." && part != ".."));
    if !valid {
        return Err(ConfigError::new(format!(
            "INFISICAL_PATH is invalid: {value:?}"
        )));
    }
    Ok(())
}

fn valid_webhook_path(value: &str) -> bool {
    if value.is_empty() || value.len() > 128 || !value.starts_with('/') {
        return false;
    }
    if value == "/" {
        return true;
    }
    value[1..].split('/').all(|part| {
        !part.is_empty()
            && part != "."
            && part != ".."
            && part
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.'))
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn current_dir() -> String {
        env::current_dir()
            .expect("current dir")
            .to_string_lossy()
            .into_owned()
    }

    fn base_env() -> HashMap<String, String> {
        HashMap::from([
            (
                "DEPLOY_WEBHOOK_SECRET".to_owned(),
                "0123456789abcdef".to_owned(),
            ),
            ("DEPLOY_APP_DIR".to_owned(), current_dir()),
            (
                "INFISICAL_PROJECT_ID".to_owned(),
                "project-0123456789".to_owned(),
            ),
            (
                "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID".to_owned(),
                "client-id-0123456789".to_owned(),
            ),
            (
                "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET".to_owned(),
                "client-secret-0123456789".to_owned(),
            ),
        ])
    }

    fn parse(values: &HashMap<String, String>) -> Result<Config, ConfigError> {
        Config::from_lookup(|name| Ok(values.get(name).cloned()))
    }

    #[test]
    fn defaults_are_applied() {
        let config = parse(&base_env()).expect("valid config");

        assert_eq!(config.app_dir, PathBuf::from(current_dir()));
        assert_eq!(config.infisical_project_id, "project-0123456789");
        assert_eq!(config.infisical_client_id, "client-id-0123456789");
        assert_eq!(config.infisical_client_secret, "client-secret-0123456789");
        assert_eq!(config.infisical_path, "/");
        assert_eq!(config.default_env, "prod");
        assert_eq!(config.webhook_path, "/v1/update");
        assert_eq!(config.deploy_timeout, Duration::from_secs(600));
        assert_eq!(config.listen_addr, "127.0.0.1:8000");
        assert_eq!(config.idle_exit, Duration::from_secs(60));
        assert_eq!(config.max_body_bytes, 16 * 1024);
        assert_eq!(config.body_read_timeout, Duration::from_secs(10));
    }

    #[test]
    fn values_can_be_overridden() {
        let mut values = base_env();
        values.insert("DEPLOY_WEBHOOK_SECRET".to_owned(), "x".repeat(32));
        values.insert(
            "INFISICAL_PROJECT_ID".to_owned(),
            "project-override".to_owned(),
        );
        values.insert(
            "INFISICAL_UNIVERSAL_AUTH_CLIENT_ID".to_owned(),
            "client-id-override".to_owned(),
        );
        values.insert(
            "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET".to_owned(),
            "client-secret-override".to_owned(),
        );
        values.insert("INFISICAL_PATH".to_owned(), "/backend/prod".to_owned());
        values.insert("DEPLOY_DEFAULT_ENV".to_owned(), "staging".to_owned());
        values.insert("WEBHOOK_PATH".to_owned(), "/hooks/deploy".to_owned());
        values.insert("DEPLOY_TIMEOUT_SECS".to_owned(), "30".to_owned());
        values.insert("LISTEN_ADDR".to_owned(), "0.0.0.0:9000".to_owned());
        values.insert("IDLE_EXIT_SECS".to_owned(), "0".to_owned());
        values.insert("MAX_BODY_BYTES".to_owned(), "4096".to_owned());
        values.insert("BODY_READ_TIMEOUT_SECS".to_owned(), "5".to_owned());

        let config = parse(&values).expect("valid config");

        assert_eq!(config.infisical_project_id, "project-override");
        assert_eq!(config.infisical_client_id, "client-id-override");
        assert_eq!(config.infisical_client_secret, "client-secret-override");
        assert_eq!(config.infisical_path, "/backend/prod");
        assert_eq!(config.default_env, "staging");
        assert_eq!(config.webhook_path, "/hooks/deploy");
        assert_eq!(config.deploy_timeout, Duration::from_secs(30));
        assert_eq!(config.listen_addr, "0.0.0.0:9000");
        assert_eq!(config.idle_exit, Duration::ZERO);
        assert_eq!(config.max_body_bytes, 4096);
        assert_eq!(config.body_read_timeout, Duration::from_secs(5));
    }

    #[test]
    fn missing_or_short_secret_is_rejected() {
        let mut values = base_env();
        values.remove("DEPLOY_WEBHOOK_SECRET");
        let err = parse(&values)
            .err()
            .expect("eksik secret reddedilmeli")
            .to_string();
        assert!(err.contains("DEPLOY_WEBHOOK_SECRET is missing"), "{err}");

        let mut values = base_env();
        values.insert("DEPLOY_WEBHOOK_SECRET".to_owned(), "cok-kisa".to_owned());
        let err = parse(&values)
            .err()
            .expect("kisa secret reddedilmeli")
            .to_string();
        assert!(err.contains("at least 16 characters"), "{err}");
    }

    #[test]
    fn missing_or_relative_app_dir_is_rejected() {
        let mut values = base_env();
        values.insert("DEPLOY_APP_DIR".to_owned(), "./app".to_owned());
        let err = parse(&values)
            .err()
            .expect("goreli app dir reddedilmeli")
            .to_string();
        assert!(err.contains("absolute path"), "{err}");

        let mut values = base_env();
        let missing = env::temp_dir()
            .join("infisical-deploy-webhook-olmayan-dizin")
            .to_string_lossy()
            .into_owned();
        values.insert("DEPLOY_APP_DIR".to_owned(), missing);
        let err = parse(&values)
            .err()
            .expect("olmayan app dir reddedilmeli")
            .to_string();
        assert!(err.contains("not an existing directory"), "{err}");
    }

    #[test]
    fn missing_or_invalid_project_id_is_rejected() {
        let mut values = base_env();
        values.remove("INFISICAL_PROJECT_ID");
        let err = parse(&values)
            .err()
            .expect("eksik project id reddedilmeli")
            .to_string();
        assert!(err.contains("INFISICAL_PROJECT_ID is missing"), "{err}");

        for invalid in [
            "",
            " ",
            "project id",
            "-project",
            "project\nid",
            "replace-with-your-project-id",
        ] {
            let mut values = base_env();
            values.insert("INFISICAL_PROJECT_ID".to_owned(), invalid.to_owned());
            assert!(parse(&values).is_err(), "{invalid:?} reddedilmeli");
        }
    }

    #[test]
    fn missing_or_invalid_client_credentials_are_rejected() {
        let mut values = base_env();
        values.remove("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID");
        let err = parse(&values)
            .err()
            .expect("eksik client id reddedilmeli")
            .to_string();
        assert!(
            err.contains("INFISICAL_UNIVERSAL_AUTH_CLIENT_ID is missing"),
            "{err}"
        );

        let mut values = base_env();
        values.remove("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET");
        let err = parse(&values)
            .err()
            .expect("eksik client secret reddedilmeli")
            .to_string();
        assert!(
            err.contains("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET is missing"),
            "{err}"
        );

        let mut values = base_env();
        values.insert(
            "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET".to_owned(),
            String::new(),
        );
        let err = parse(&values)
            .err()
            .expect("bos client secret reddedilmeli")
            .to_string();
        assert!(
            err.contains("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET is missing"),
            "{err}"
        );

        for invalid in [
            " ",
            "secret with space",
            "secret\nnewline",
            "replace-with-your-client-secret",
        ] {
            let mut values = base_env();
            values.insert(
                "INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET".to_owned(),
                invalid.to_owned(),
            );
            let err = parse(&values)
                .err()
                .expect("gecersiz client secret reddedilmeli")
                .to_string();
            assert!(
                err.contains("INFISICAL_UNIVERSAL_AUTH_CLIENT_SECRET is invalid"),
                "{err}"
            );
            assert!(
                !err.contains("secret with space"),
                "hata degeri sizdirmamali: {err}"
            );
        }
    }

    #[test]
    fn invalid_values_are_rejected() {
        let mut values = base_env();
        values.insert("DEPLOY_DEFAULT_ENV".to_owned(), "prod ortam".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("DEPLOY_TIMEOUT_SECS".to_owned(), "0".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("DEPLOY_TIMEOUT_SECS".to_owned(), "abc".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("LISTEN_ADDR".to_owned(), "  ".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("MAX_BODY_BYTES".to_owned(), "0".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("MAX_BODY_BYTES".to_owned(), "1048577".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("MAX_BODY_BYTES".to_owned(), "abc".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("BODY_READ_TIMEOUT_SECS".to_owned(), "0".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("BODY_READ_TIMEOUT_SECS".to_owned(), "3601".to_owned());
        assert!(parse(&values).is_err());

        let mut values = base_env();
        values.insert("BODY_READ_TIMEOUT_SECS".to_owned(), "abc".to_owned());
        assert!(parse(&values).is_err());
    }

    #[test]
    fn env_names_are_validated() {
        assert!(valid_env("prod"));
        assert!(valid_env("staging_1"));
        assert!(valid_env("eu-west-2"));
        assert!(!valid_env(""));
        assert!(!valid_env("-prod"));
        assert!(!valid_env("prod ortam"));
        assert!(!valid_env(&"a".repeat(65)));
    }

    #[test]
    fn infisical_paths_are_validated() {
        assert!(validate_infisical_path("/").is_ok());
        assert!(validate_infisical_path("/backend").is_ok());
        assert!(validate_infisical_path("/backend/prod-1").is_ok());
        assert!(validate_infisical_path("/backend/api keys").is_ok());
        assert!(validate_infisical_path("").is_err());
        assert!(validate_infisical_path("backend").is_err());
        assert!(validate_infisical_path("/backend/").is_err());
        assert!(validate_infisical_path("/backend//prod").is_err());
        assert!(validate_infisical_path("/backend/../prod").is_err());
        assert!(validate_infisical_path("/backend\nprod").is_err());
    }

    #[test]
    fn webhook_paths_are_validated() {
        for valid in ["/", "/v1/update", "/hooks/deploy-prod", "/deploy_v2"] {
            assert!(valid_webhook_path(valid), "{valid}");
        }
        for invalid in [
            "",
            "v1/update",
            "/v1/update/",
            "//update",
            "/v1/{env}",
            "/v1/*",
            "/v1/update?x=1",
            "/v1/../update",
            "/v1 update",
        ] {
            assert!(!valid_webhook_path(invalid), "{invalid}");
        }
    }
}
