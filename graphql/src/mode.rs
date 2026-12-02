#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RuntimeMode {
    Production,
    Testing,
    Backup,
    Maintenance,
}

impl RuntimeMode {
    pub fn from_env() -> Result<Self, std::io::Error> {
        match std::env::var_os("MODE") {
            None => Ok(Self::Production),
            Some(value) => {
                let value = value.into_string().map_err(|_| {
                    std::io::Error::new(std::io::ErrorKind::InvalidData, "MODE must be valid UTF-8")
                })?;
                Self::parse(Some(&value))
                    .map_err(|error| std::io::Error::new(std::io::ErrorKind::InvalidInput, error))
            }
        }
    }

    fn parse(value: Option<&str>) -> Result<Self, String> {
        match value {
            None | Some("production") => Ok(Self::Production),
            Some("testing") => Ok(Self::Testing),
            Some("backup") => Ok(Self::Backup),
            Some("maintenance") => Ok(Self::Maintenance),
            Some(value) => Err(format!(
                "Invalid MODE={value:?}; expected 'production', 'testing', 'backup' or 'maintenance'"
            )),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::RuntimeMode;
    use std::ffi::OsString;
    use std::sync::Mutex;

    static ENVIRONMENT_LOCK: Mutex<()> = Mutex::new(());

    struct RestoreEnvironment {
        mode: Option<OsString>,
    }

    impl Drop for RestoreEnvironment {
        fn drop(&mut self) {
            match self.mode.take() {
                Some(value) => std::env::set_var("MODE", value),
                None => std::env::remove_var("MODE"),
            }
        }
    }

    #[test]
    fn defaults_to_production_and_accepts_explicit_modes() {
        assert_eq!(RuntimeMode::parse(None), Ok(RuntimeMode::Production));
        assert_eq!(
            RuntimeMode::parse(Some("production")),
            Ok(RuntimeMode::Production)
        );
        assert_eq!(
            RuntimeMode::parse(Some("testing")),
            Ok(RuntimeMode::Testing)
        );
        assert_eq!(RuntimeMode::parse(Some("backup")), Ok(RuntimeMode::Backup));
        assert_eq!(
            RuntimeMode::parse(Some("maintenance")),
            Ok(RuntimeMode::Maintenance)
        );
    }

    #[test]
    fn unset_mode_does_not_authenticate_testing_cookies() {
        let policy = crate::auth::AuthPolicy::from_json(
            r#"{"anonymous":{"role":"anonymous"},"tokens":[{"id":"owner","secret":"test-owner","role":"owner"}],"googleAccounts":{}}"#,
            "https://accounts.example.test",
        )
        .unwrap();
        let mut headers = axum::http::HeaderMap::new();
        headers.insert(
            "cookie",
            axum::http::HeaderValue::from_static("recipe_db_test_auth=test-owner"),
        );
        let context = policy
            .request_context_for_mode(&headers, RuntimeMode::parse(None).unwrap())
            .unwrap();
        assert_eq!(
            context.principal().source(),
            crate::auth::PrincipalSource::CredentialFree
        );
        assert_eq!(context.principal().role(), crate::auth::Role::Anonymous);
    }

    #[test]
    fn rejects_empty_unknown_and_non_normalized_modes() {
        for value in ["", "Production", " production", "testing "] {
            assert!(RuntimeMode::parse(Some(value)).is_err(), "{value:?}");
        }
    }

    #[test]
    fn reads_only_the_selected_mode() {
        let _lock = ENVIRONMENT_LOCK.lock().unwrap();
        let _restore = RestoreEnvironment {
            mode: std::env::var_os("MODE"),
        };
        std::env::remove_var("MODE");
        assert_eq!(RuntimeMode::from_env().unwrap(), RuntimeMode::Production);
        std::env::set_var("MODE", "testing");
        assert_eq!(RuntimeMode::from_env().unwrap(), RuntimeMode::Testing);
        std::env::set_var("MODE", "maintenance");
        assert_eq!(RuntimeMode::from_env().unwrap(), RuntimeMode::Maintenance);
    }
}
