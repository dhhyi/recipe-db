use super::{map_error_locations, LocationMapping};
use async_graphql::{Error, ErrorExtensions, Value};
use serde_json::json;

fn error(errors: serde_json::Value) -> Error {
    Error::new("Invalid input").extend_with(|_, extensions| {
        extensions.set("code", "invalid-field");
        extensions.set("status", 422);
        extensions.set(
            "errors",
            Value::from_json(errors).expect("valid GraphQL error locations"),
        );
    })
}

fn extension<'a>(error: &'a Error, key: &str) -> Option<&'a Value> {
    error.extensions.as_ref()?.get(key)
}

#[test]
fn location_mapper_preserves_entries_metadata_and_unmapped_locators() {
    let error = map_error_locations(
        error(json!([
            {"detail":"Nested","pointer":"/addTagIds/0/a~1b~0c","extra":true},
            {"detail":"Unknown tag","pointer":"/removeTagIds/1"},
            {"detail":"Root","pointer":"/removeTagIds"},
            {"detail":"Other","pointer":"/addTagIdsOther"},
            {"detail":"Form","formParameter":"rating"},
            {"detail":"Crop","queryParameter":"cropWidth"},
            {"detail":"Private","formParameter":"userId"},
            {"detail":"No location"}
        ])),
        &[
            LocationMapping::Pointer {
                prefix: "/addTagIds",
                argument: "addTagIds",
                target: "",
            },
            LocationMapping::Pointer {
                prefix: "/removeTagIds",
                argument: "removeTagIds",
                target: "",
            },
            LocationMapping::Parameter {
                kind: "formParameter",
                name: "rating",
                argument: "rating",
                pointer: "",
            },
            LocationMapping::Parameter {
                kind: "queryParameter",
                name: "cropWidth",
                argument: "crop",
                pointer: "/width",
            },
        ],
    );
    assert_eq!(
        extension(&error, "code"),
        Some(&Value::from("invalid-field"))
    );
    assert_eq!(extension(&error, "status"), Some(&Value::from(422)));
    assert_eq!(
        extension(&error, "errors"),
        Some(&async_graphql::value!([
            {"detail":"Nested", "argumentName":"addTagIds", "pointer":"/0/a~1b~0c", "extra":true},
            {"detail":"Unknown tag", "argumentName":"removeTagIds", "pointer":"/1"},
            {"detail":"Root", "argumentName":"removeTagIds"},
            {"detail":"Other", "argumentName":null, "pointer":"/addTagIdsOther"},
            {"detail":"Form", "argumentName":"rating"},
            {"detail":"Crop", "argumentName":"crop", "pointer":"/width"},
            {"detail":"Private", "argumentName":null, "formParameter":"userId"},
            {"detail":"No location", "argumentName":null}
        ]))
    );
}

#[test]
fn root_and_array_pointer_mappings_preserve_nested_and_unmapped_entries() {
    let errors = json!([
        {"detail":"root","pointer":""},
        {"detail":"entry","pointer":"/0"},
        {"detail":"nested","pointer":"/2/a~1b"},
        {"detail":"unknown","pointer":"/other"}
    ]);
    let mapped = map_error_locations(
        error(errors.clone()),
        &[LocationMapping::ArrayPointer {
            argument: "value",
            target: "/inspirations",
        }],
    );
    assert_eq!(
        extension(&mapped, "errors"),
        Some(&async_graphql::value!([
            {"detail":"root", "argumentName":"value", "pointer":"/inspirations"},
            {"detail":"entry", "argumentName":"value", "pointer":"/inspirations/0"},
            {"detail":"nested", "argumentName":"value", "pointer":"/inspirations/2/a~1b"},
            {"detail":"unknown", "argumentName":null, "pointer":"/other"}
        ]))
    );
    let mapped = map_error_locations(
        error(errors),
        &[LocationMapping::Pointer {
            prefix: "",
            argument: "imageIds",
            target: "",
        }],
    );
    assert_eq!(
        extension(&mapped, "errors"),
        Some(&async_graphql::value!([
            {"detail":"root", "argumentName":"imageIds"},
            {"detail":"entry", "argumentName":"imageIds", "pointer":"/0"},
            {"detail":"nested", "argumentName":"imageIds", "pointer":"/2/a~1b"},
            {"detail":"unknown", "argumentName":"imageIds", "pointer":"/other"}
        ]))
    );
}

#[test]
fn empty_mappings_mark_backend_locations_unmapped() {
    let mapped = map_error_locations(
        error(json!([{"detail":"Unknown tag","pointer":"/tagId"}])),
        &[],
    );
    assert_eq!(
        extension(&mapped, "errors"),
        Some(&async_graphql::value!([
            {"detail":"Unknown tag", "argumentName":null, "pointer":"/tagId"}
        ]))
    );
}
