use async_graphql::{Error, ErrorExtensions, Name, Value};

/// A backend locator and its corresponding GraphQL argument location.
pub enum LocationMapping {
    Pointer {
        prefix: &'static str,
        argument: &'static str,
        target: &'static str,
    },
    ArrayPointer {
        argument: &'static str,
        target: &'static str,
    },
    Parameter {
        kind: &'static str,
        name: &'static str,
        argument: &'static str,
        pointer: &'static str,
    },
}

pub(crate) fn map_error_locations(error: Error, mappings: &[LocationMapping]) -> Error {
    let Some(Value::List(mut entries)) = error
        .extensions
        .as_ref()
        .and_then(|extensions| extensions.get("errors").cloned())
    else {
        return error;
    };
    for entry in &mut entries {
        let Value::Object(object) = entry else {
            continue;
        };
        let mapped = mappings.iter().find_map(|mapping| match mapping {
            LocationMapping::ArrayPointer { argument, target } => {
                let Some(Value::String(pointer)) = object.get("pointer") else {
                    return None;
                };
                if !pointer.is_empty() {
                    let index = pointer.strip_prefix('/')?.split('/').next()?;
                    if index.is_empty() || !index.bytes().all(|byte| byte.is_ascii_digit()) {
                        return None;
                    }
                }
                Some(("pointer", *argument, format!("{target}{pointer}")))
            }
            LocationMapping::Pointer {
                prefix,
                argument,
                target,
            } => {
                let Some(Value::String(pointer)) = object.get("pointer") else {
                    return None;
                };
                let suffix = pointer.strip_prefix(prefix)?;
                if !suffix.is_empty() && !suffix.starts_with('/') {
                    return None;
                }
                Some(("pointer", *argument, format!("{target}{suffix}")))
            }
            LocationMapping::Parameter {
                kind,
                name,
                argument,
                pointer,
            } => (object.get(*kind) == Some(&Value::from(*name)))
                .then(|| (*kind, *argument, (*pointer).to_owned())),
        });
        if let Some((kind, argument, pointer)) = mapped {
            object.shift_remove(kind);
            object.insert(Name::new("argumentName"), Value::from(argument));
            if !pointer.is_empty() {
                object.insert(Name::new("pointer"), Value::from(pointer));
            }
        } else {
            object.insert(Name::new("argumentName"), Value::Null);
        }
    }
    error.extend_with(|_, extensions| extensions.set("errors", Value::List(entries)))
}

#[cfg(test)]
#[path = "error_mapping_test.rs"]
mod tests;
