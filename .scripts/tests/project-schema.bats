#!/usr/bin/env bats

load test_helper

@test "project schema requires startup groups only for application categories" {
  run python3 - << 'PY'
import json
import subprocess
from pathlib import Path

schema = json.loads(Path(".scripts/project-schema.json").read_text())
rule = next(
    item for item in schema["allOf"]
    if "startupGroup" in item.get("then", {}).get("required", [])
)
focused_schema = {
    "type": "object",
    "required": schema["required"],
    "properties": {
        key: schema["properties"][key] for key in ("category", "startupGroup")
    },
    "allOf": [rule],
}

def matches(value, spec):
    types = {"object": dict, "string": str}
    if "type" in spec and not isinstance(value, types[spec["type"]]):
        return False
    if "enum" in spec and value not in spec["enum"]:
        return False
    if "required" in spec and not all(key in value for key in spec["required"]):
        return False
    if "properties" in spec and not all(
        key not in value or matches(value[key], child)
        for key, child in spec["properties"].items()
    ):
        return False
    if "allOf" in spec and not all(matches(value, child) for child in spec["allOf"]):
        return False
    if "not" in spec and matches(value, spec["not"]):
        return False
    if "if" in spec:
        branch = "then" if matches(value, spec["if"]) else "else"
        if branch in spec and not matches(value, spec[branch]):
            return False
    return True

categories = ["frontend", "api", "backend", "test", "job", "static", "tooling"]
application_categories = {"frontend", "api", "backend"}
groups = ["foundation", "backend", "gateway", "projection"]

for category in categories:
    project = {"category": category}
    assert matches(project, focused_schema) == (category not in application_categories)
    for value in groups:
        assert matches(project | {"startupGroup": value}, focused_schema) == (
            category in application_categories
        )
    for value in ("unknown", "", None, 1, True):
        assert not matches(project | {"startupGroup": value}, focused_schema)

projects = sorted(Path(".").glob("*/.project.yaml"))
assert projects
for path in projects:
    project = json.loads(subprocess.check_output(
        ["yq", "eval-all", "-o=json", "select(documentIndex == 1)", str(path)],
        text=True,
    ))
    assert matches(project, focused_schema), f"{path}: invalid category or startupGroup"
PY
  [ "$status" -eq 0 ]
}

@test "project schema requires authoritative storage versions and rejects invalid versions" {
  run python3 - << 'PY'
import json
from pathlib import Path

schema = json.loads(Path(".scripts/project-schema.json").read_text())
integration_rule = next(
    item for item in schema["allOf"]
    if item.get("if", {}).get("required") == ["integration"]
)
assert integration_rule["then"]["properties"]["category"]["const"] == "test"
graphql_mock_rule = next(
    item for item in schema["allOf"]
    if item.get("if", {}).get("properties", {}).get("graphqlMock", {}).get("const")
)
assert graphql_mock_rule["then"]["properties"]["category"]["const"] == "test"
integration_categories = schema["properties"]["category"]["enum"]

data_roles = ["authoritative-read-only", "cleanup-participant"]
rule = next(
    item for item in schema["allOf"]
    if item.get("if", {}).get("properties", {}).get("backupRole", {}).get("enum")
)
assert rule["if"]["properties"]["backupRole"]["enum"] == data_roles
required = set(rule["then"]["required"])
assert "storageVersion" in required
forbidden = set(rule["else"]["not"]["required"])
assert "storageVersion" in forbidden
version = schema["properties"]["storageVersion"]
assert version["type"] == "integer"
assert version["minimum"] == 1


def valid(project):
    if "integration" in project and (
        project.get("category") != "test" or not isinstance(project["integration"], str)
    ):
        return False
    if "integrationDependencies" in project:
        dependencies = project["integrationDependencies"]
        if not isinstance(dependencies, list) or any(
            not isinstance(name, str) or not name for name in dependencies
        ) or len(set(dependencies)) != len(dependencies):
            return False
    if "graphqlMock" in project and type(project["graphqlMock"]) is not bool:
        return False
    if project.get("graphqlMock") is True and project.get("category") != "test":
        return False
    owns_data = project.get("backupRole") in data_roles
    if owns_data and not required <= project.keys():
        return False
    if not owns_data and forbidden & project.keys():
        return False
    if "storageVersion" in project:
        value = project["storageVersion"]
        if type(value) is not int or value < version["minimum"]:
            return False
    return True


for role in data_roles:
    declaration = {"backupRole": role, "storageVersion": 1}
    assert valid(declaration)
    for invalid_storage in [0, -1, 1.5, "1", True, None]:
        assert not valid(declaration | {"storageVersion": invalid_storage})
    assert not valid({"backupRole": role})

assert valid({"backupRole": "derived-stateless"})
assert valid({"backupRole": "excluded-external-cache"})
assert valid({})
assert not valid({"backupRole": "derived-stateless", "storageVersion": 1})
assert not valid({"backupRole": "excluded-external-cache", "storageVersion": 1})
assert not valid({"storageVersion": 1})

assert schema["properties"]["check"]["type"] == "string"
assert schema["properties"]["test"]["type"] == "string"
assert schema["properties"]["integration"]["type"] == "string"
assert "minLength" not in schema["properties"]["integration"]
dependencies = schema["properties"]["integrationDependencies"]
assert dependencies["type"] == "array"
assert dependencies["uniqueItems"] is True
assert dependencies["items"] == {"type": "string", "minLength": 1}
assert valid({"category": "test"})
assert valid({"category": "test", "integration": ""})
assert valid({"category": "test", "graphqlMock": True})
assert valid({"category": "backend", "graphqlMock": False})
assert not valid({"category": "backend", "graphqlMock": True})
assert not valid({"category": "test", "graphqlMock": "true"})
assert valid({"integrationDependencies": []})
assert valid({"integrationDependencies": ["backend", "nats"]})
assert not valid({"integrationDependencies": None})
assert not valid({"integrationDependencies": "backend"})
assert not valid({"integrationDependencies": [""]})
assert not valid({"integrationDependencies": ["backend", "backend"]})
for category in integration_categories:
    project = {"category": category, "integration": "echo tests"}
    assert valid(project) == (category == "test")
PY
  [ "$status" -eq 0 ]
}
