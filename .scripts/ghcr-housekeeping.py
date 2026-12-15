#!/usr/bin/env python3
import hashlib
import http.client
import json
import os
import re
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.parse import parse_qs, quote, urlencode, urljoin, urlparse
from urllib.request import Request, urlopen


OWNER = "dhhyi"
REPOSITORY = "recipe-db"
ROOT = Path(__file__).resolve().parents[1]
API_VERSION = "2022-11-28"
GHCR = "https://ghcr.io"
DIGEST_PATTERN = re.compile(r"^sha256:[0-9a-f]{64}$")
RELEASE_REFERENCE_PATTERN = re.compile(
    r"ghcr\.io/dhhyi/recipe-db-releases@(sha256:[0-9a-f]{64})"
)
RELEASE_CANDIDATE_PATTERN = re.compile(
    r"(?:^|[-_.])(?:rc|alpha|beta|pre|preview|release-candidate)"
    r"(?:$|[-_.0-9])",
    re.IGNORECASE,
)
MANIFEST_ACCEPT = ", ".join(
    (
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    )
)


class HousekeepingError(RuntimeError):
    pass


class GitHubRateLimitError(RuntimeError):
    """Abort the run instead of being handled as a recoverable package failure."""

    def __init__(self, message, headers=None):
        super().__init__(message)
        self.headers = headers or {}


@dataclass(frozen=True)
class Version:
    identifier: int
    digest: str
    created_at: datetime
    tags: tuple


@dataclass
class Package:
    name: str
    kind: str
    stream: str
    versions: list
    versions_by_digest: dict
    versions_error: str = ""


def parse_time(value):
    if not isinstance(value, str):
        raise HousekeepingError("timestamp is missing")
    try:
        parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise HousekeepingError(f"invalid timestamp {value!r}") from error
    if parsed.tzinfo is None:
        raise HousekeepingError(f"timestamp has no timezone: {value!r}")
    return parsed.astimezone(timezone.utc)


def is_recent_cache_version(created_at, now):
    return created_at >= now - timedelta(days=7)


def is_recent_production_version(created_at, cutoff):
    return created_at >= cutoff


def classify_package(name):
    if name == "recipe-db-releases":
        return ("release", "release")
    if not name.startswith("recipe-db-"):
        return None

    cache_match = re.fullmatch(
        r"recipe-db-(.+)-cache(-arm64)?", name
    )
    if cache_match:
        identity = cache_match.group(1)
        if not re.fullmatch(r"[a-z][a-z0-9-]*", identity):
            return None
        if identity.startswith("migrator-"):
            return ("cache", "migrator")
        if identity.startswith("devcontainer-"):
            return ("cache", "devcontainer")
        return ("cache", "application")

    if name.startswith("recipe-db-devcontainer-"):
        return None
    if name.startswith("recipe-db-migrator-"):
        identity = name.removeprefix("recipe-db-migrator-")
        if re.fullmatch(r"[a-z][a-z0-9-]*", identity):
            return ("migrator", "migrator")
        return None

    identity = name.removeprefix("recipe-db-")
    if re.fullmatch(r"[a-z][a-z0-9-]*", identity):
        return ("application", "application")
    return None


def source_declaration_exists(name, kind, stream):
    if kind == "release":
        return True
    identity = name.removeprefix("recipe-db-")
    if stream == "devcontainer":
        identity = identity.removeprefix("devcontainer-")
        identity = re.sub(r"-cache(?:-arm64)?$", "", identity)
        path = ROOT / identity / ".project.yaml"
    elif stream == "migrator":
        identity = identity.removeprefix("migrator-")
        identity = re.sub(r"-cache(?:-arm64)?$", "", identity)
        path = ROOT / "migrators" / identity / "migration.json"
    elif kind == "cache":
        identity = re.sub(r"-cache(?:-arm64)?$", "", identity)
        path = ROOT / identity / ".project.yaml"
    else:
        path = ROOT / identity / ".project.yaml"
    return path.is_file()


def package_is_linked(package, owner, repository):
    full_name = f"{owner}/{repository}".lower()
    linked = package.get("repository")
    if isinstance(linked, dict) and linked.get("full_name", "").lower() == full_name:
        return True
    return package.get("repository_url", "").rstrip("/").lower() == (
        f"https://api.github.com/repos/{full_name}"
    )


def parse_next_link(header):
    if not header:
        return None
    for section in header.split(","):
        match = re.match(r'\s*<([^>]+)>\s*;\s*rel="?([^";]+)', section)
        if match and match.group(2) == "next":
            return match.group(1)
    return None


class GitHubAPI:
    def __init__(self, token, api_url="https://api.github.com", inventory_token=None,
                 deadline=None):
        self.token = token
        self.api_url = api_url.rstrip("/") + "/"
        self.inventory_token = inventory_token
        self.deadline = deadline if deadline is not None else time.monotonic() + 235 * 60

    def request(self, url, method="GET"):
        for attempt in range(2):
            if time.monotonic() + 30 >= self.deadline:
                raise GitHubRateLimitError(
                    "aborting housekeeping: GitHub API time budget exhausted"
                )
            try:
                return self._request_once(url, method)
            except GitHubRateLimitError as error:
                if attempt:
                    raise GitHubRateLimitError(
                        f"{error}; aborting housekeeping: rate-limit retry budget exhausted"
                    ) from error
                headers = error.headers
                if headers.get("Retry-After") is not None:
                    header = "Retry-After"
                elif headers.get("X-RateLimit-Remaining") == "0":
                    header = "X-RateLimit-Reset"
                else:
                    raise GitHubRateLimitError(
                        f"{error}; aborting housekeeping: no wait/reset guidance supplied"
                    ) from error
                value = headers.get(header)
                try:
                    wait = int(value)
                    if wait < 0:
                        raise ValueError("negative wait/reset")
                except (TypeError, ValueError) as invalid:
                    raise GitHubRateLimitError(
                        f"{error}; aborting housekeeping: invalid {header}={value!r}"
                    ) from invalid
                if header == "X-RateLimit-Reset":
                    wait = max(0, wait - time.time()) + 1
                if time.monotonic() + wait + 30 >= self.deadline:
                    raise GitHubRateLimitError(
                        f"{error}; aborting housekeeping: {header}={value} requires "
                        f"wait-seconds={wait:g}, exceeding remaining job time budget"
                    ) from error
                print(
                    f"RATE-LIMIT {error}; {header}={value} wait-seconds={wait:g} "
                    "retry=1/1", flush=True,
                )
                time.sleep(wait)

    def _request_once(self, url, method):
        request = Request(
            url,
            method=method,
            headers={
                "Accept": "application/vnd.github+json",
                "Authorization": "Bearer " + self.token,
                "X-GitHub-Api-Version": API_VERSION,
                "User-Agent": "recipe-db-ghcr-housekeeping",
            },
        )
        try:
            with urlopen(request, timeout=30) as response:
                body = response.read()
                if method == "DELETE":
                    return response.status, None, response.headers
                return response.status, json.loads(body), response.headers
        except HTTPError as error:
            detail = error.read().decode("utf-8", errors="replace")[:500]
            message = (
                f"GitHub API {method} {urlparse(url).path} returned "
                f"HTTP {error.code}: {detail}"
            )
            if error.code == 429 or (
                error.code == 403
                and (
                    error.headers.get("X-RateLimit-Remaining") == "0"
                    or error.headers.get("Retry-After") is not None
                    or "rate limit" in detail.lower()
                )
            ):
                guidance = " ".join(
                    f"{header.lower()}={error.headers[header]}"
                    for header in ("Retry-After", "X-RateLimit-Remaining", "X-RateLimit-Reset")
                    if error.headers.get(header) is not None
                )
                limit = (
                    "primary" if error.headers.get("X-RateLimit-Remaining") == "0"
                    else "secondary"
                )
                raise GitHubRateLimitError(
                    f"{message}; detected {limit} rate limit. {guidance}".rstrip(),
                    error.headers,
                ) from error
            raise HousekeepingError(message) from error
        except (URLError, TimeoutError, json.JSONDecodeError) as error:
            raise HousekeepingError(
                f"GitHub API {method} {urlparse(url).path} failed: {error}"
            ) from error

    def pages(self, path):
        current = urljoin(self.api_url, path.lstrip("/"))
        results = []
        origin = urlparse(self.api_url)
        while current:
            status, data, headers = self.request(current)
            if status != 200 or not isinstance(data, list):
                raise HousekeepingError(
                    f"GitHub API returned an invalid paginated response for "
                    f"{urlparse(current).path}"
                )
            results.extend(data)
            following = parse_next_link(headers.get("Link"))
            if following:
                parsed = urlparse(following)
                if parsed.scheme != origin.scheme or parsed.netloc != origin.netloc:
                    raise HousekeepingError("GitHub API pagination left the API origin")
            current = following
        return results

    def list_packages(self, owner):
        if not self.inventory_token:
            raise HousekeepingError("GHCR_INVENTORY_TOKEN is required for package inventory")
        path = (
            f"users/{quote(owner, safe='')}/packages?"
            + urlencode({"package_type": "container", "per_page": 100})
        )
        return GitHubAPI(
            self.inventory_token, self.api_url, deadline=self.deadline
        ).pages(path)

    def list_versions(self, owner, package):
        path = (
            f"users/{quote(owner, safe='')}/packages/container/"
            f"{quote(package, safe='')}/versions?per_page=100"
        )
        return self.pages(path)

    def list_releases(self, owner, repository):
        path = (
            f"repos/{quote(owner, safe='')}/{quote(repository, safe='')}"
            "/releases?per_page=100"
        )
        return self.pages(path)

    def delete_version(self, owner, package, identifier):
        path = (
            f"users/{quote(owner, safe='')}/packages/container/"
            f"{quote(package, safe='')}/versions/{identifier}"
        )
        status, _, _ = self.request(urljoin(self.api_url, path), method="DELETE")
        if status != 204:
            raise HousekeepingError(
                f"GitHub API returned HTTP {status} deleting version {identifier}"
            )


class Registry:
    def __init__(self):
        self.tokens = {}
        self.repository_tokens = {}
        self.manifests = {}
        self.blobs = {}

    @staticmethod
    def _read(request):
        for attempt in range(3):
            try:
                with urlopen(request, timeout=30) as response:
                    return response.read(), response.headers
            except HTTPError as error:
                if error.code not in (429, 500, 502, 503, 504) or attempt == 2:
                    raise
                error.close()
                reason = f"HTTP {error.code}"
            except (URLError, TimeoutError, http.client.HTTPException, ConnectionError) as error:
                if attempt == 2:
                    raise
                reason = str(error)
            print(
                f"RETRY GHCR GET {urlparse(request.full_url).path}: {reason}",
                file=sys.stderr,
                flush=True,
            )
            time.sleep(0.2 * (2 ** attempt))

    @staticmethod
    def _challenge_parameters(header):
        return dict(re.findall(r'(\w+)="([^"]*)"', header or ""))

    def _anonymous_token(self, challenge, repository, refresh=False):
        parameters = self._challenge_parameters(challenge)
        realm = parameters.get("realm", "")
        parsed = urlparse(realm)
        if parsed.scheme != "https" or parsed.hostname != "ghcr.io":
            raise HousekeepingError("GHCR returned an invalid bearer-token realm")
        scope = parameters.get("scope", f"repository:{repository}:pull")
        if not scope.endswith(":pull"):
            raise HousekeepingError("GHCR requested a non-pull registry token")
        key = (realm, scope)
        if key in self.tokens and not refresh:
            return self.tokens[key]
        query = urlencode(
            {
                **parse_qs(parsed.query, keep_blank_values=True),
                "service": parameters.get("service", "ghcr.io"),
                "scope": scope,
            },
            doseq=True,
        )
        token_url = parsed._replace(query=query).geturl()
        try:
            body, _ = self._read(
                Request(token_url, headers={"User-Agent": "recipe-db-ghcr-housekeeping"})
            )
            payload = json.loads(body)
        except (HTTPError, URLError, TimeoutError, http.client.HTTPException,
                ConnectionError, json.JSONDecodeError) as error:
            raise HousekeepingError(f"could not obtain anonymous GHCR pull token: {error}") from error
        token = payload.get("token") or payload.get("access_token")
        if not isinstance(token, str) or not token:
            raise HousekeepingError("GHCR token response did not contain a token")
        self.tokens[key] = token
        return token

    def _request(self, url, repository, accept=None):
        headers = {"User-Agent": "recipe-db-ghcr-housekeeping"}
        if accept:
            headers["Accept"] = accept
        token = self.repository_tokens.get(repository)
        if token:
            headers["Authorization"] = "Bearer " + token
        request = Request(url, headers=headers)
        try:
            return self._read(request)
        except HTTPError as error:
            if error.code != 401:
                detail = error.read().decode("utf-8", errors="replace")[:300]
                raise HousekeepingError(
                    f"GHCR GET {urlparse(url).path} returned HTTP {error.code}: {detail}"
                ) from error
            token = self._anonymous_token(
                error.headers.get("WWW-Authenticate"), repository, refresh=bool(token)
            )
            error.close()
            self.repository_tokens[repository] = token
            request.add_header("Authorization", "Bearer " + token)
            try:
                return self._read(request)
            except HTTPError as retry_error:
                detail = retry_error.read().decode("utf-8", errors="replace")[:300]
                raise HousekeepingError(
                    f"GHCR GET {urlparse(url).path} returned HTTP "
                    f"{retry_error.code}: {detail}"
                ) from retry_error
            except (URLError, TimeoutError, http.client.HTTPException, ConnectionError) as retry_error:
                raise HousekeepingError(
                    f"GHCR GET {urlparse(url).path} failed after authentication: "
                    f"{retry_error}"
                ) from retry_error
        except (URLError, TimeoutError, http.client.HTTPException, ConnectionError) as error:
            raise HousekeepingError(f"GHCR GET {urlparse(url).path} failed: {error}") from error

    @staticmethod
    def _registry_path(repository, category, reference):
        repo_path = quote(repository.lower(), safe="/")
        ref = quote(reference, safe=":")
        return f"{GHCR}/v2/{repo_path}/{category}/{ref}"

    def get_manifest(self, repository, reference):
        cache_key = (repository.lower(), reference)
        if cache_key in self.manifests:
            return self.manifests[cache_key]
        url = self._registry_path(repository, "manifests", reference)
        body, headers = self._request(url, repository, MANIFEST_ACCEPT)
        try:
            manifest = json.loads(body)
        except json.JSONDecodeError as error:
            raise HousekeepingError(f"GHCR returned invalid JSON for {repository}@{reference}") from error
        digest = headers.get("Docker-Content-Digest") or (
            "sha256:" + hashlib.sha256(body).hexdigest()
        )
        if not DIGEST_PATTERN.fullmatch(digest):
            raise HousekeepingError(f"GHCR returned invalid manifest digest {digest!r}")
        if reference.startswith("sha256:") and digest != reference:
            raise HousekeepingError(
                f"GHCR manifest digest mismatch for {repository}@{reference}"
            )
        result = (digest, manifest)
        self.manifests[cache_key] = result
        self.manifests[(repository.lower(), digest)] = result
        return result

    def get_blob(self, repository, digest):
        if not DIGEST_PATTERN.fullmatch(digest):
            raise HousekeepingError(f"invalid blob digest {digest!r}")
        cache_key = (repository.lower(), digest)
        if cache_key in self.blobs:
            return self.blobs[cache_key]
        body, _ = self._request(
            self._registry_path(repository, "blobs", digest), repository
        )
        self.blobs[cache_key] = body
        return body


def parse_versions(rows):
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise HousekeepingError("package versions response is not a list of objects")
    versions = []
    seen = set()
    for row in rows:
        identifier = row.get("id")
        digest = row.get("name")
        metadata = row.get("metadata")
        container = metadata.get("container") if isinstance(metadata, dict) else None
        tags = container.get("tags") if isinstance(container, dict) else None
        if not isinstance(identifier, int):
            raise HousekeepingError("package version has no integer ID")
        if not isinstance(digest, str) or not DIGEST_PATTERN.fullmatch(digest):
            raise HousekeepingError(
                f"package version {identifier} has no registry digest in its name"
            )
        if digest in seen:
            raise HousekeepingError(f"package version inventory repeats digest {digest}")
        if not isinstance(tags, list) or not all(isinstance(tag, str) for tag in tags):
            raise HousekeepingError(f"package version {identifier} has invalid tag metadata")
        versions.append(
            Version(
                identifier=identifier,
                digest=digest,
                created_at=parse_time(row.get("created_at")),
                tags=tuple(tags),
            )
        )
        seen.add(digest)
    return versions


def collect_manifest_graph(registry, repository, root_digest, require_multiarch=False):
    if not DIGEST_PATTERN.fullmatch(root_digest):
        raise HousekeepingError(f"invalid image digest {root_digest!r}")
    graph = set()
    visited = set()
    pending = [root_digest]
    root_platforms = set()
    while pending:
        digest = pending.pop()
        if digest in visited:
            continue
        visited.add(digest)
        actual, manifest = registry.get_manifest(repository, digest)
        if actual != digest or not isinstance(manifest, dict):
            raise HousekeepingError(f"invalid manifest for {repository}@{digest}")
        graph.add(digest)
        descriptors = manifest.get("manifests", [])
        if not isinstance(descriptors, list):
            raise HousekeepingError(
                f"manifest descriptors are invalid for {repository}@{digest}"
            )
        if digest == root_digest and require_multiarch:
            for descriptor in descriptors:
                if not isinstance(descriptor, dict):
                    raise HousekeepingError(
                        f"invalid child manifest descriptor in {repository}@{digest}"
                    )
                platform = descriptor.get("platform", {})
                if isinstance(platform, dict):
                    pair = (platform.get("os"), platform.get("architecture"))
                    if pair in {("linux", "amd64"), ("linux", "arm64")}:
                        root_platforms.add(pair)
        for descriptor in descriptors:
            if not isinstance(descriptor, dict):
                raise HousekeepingError(
                    f"invalid child manifest descriptor in {repository}@{digest}"
                )
            child = descriptor.get("digest")
            if not isinstance(child, str) or not DIGEST_PATTERN.fullmatch(child):
                raise HousekeepingError(
                    f"invalid child manifest reference in {repository}@{digest}"
                )
            graph.add(child)
            pending.append(child)
    if require_multiarch and root_platforms != {("linux", "amd64"), ("linux", "arm64")}:
        raise HousekeepingError(
            f"protected production index {repository}@{root_digest} does not expose "
            "both linux/amd64 and linux/arm64 manifests"
        )
    return graph


def inventory_references(inventory):
    schema_version = inventory.get("schemaVersion") if isinstance(inventory, dict) else None
    if (
        not isinstance(inventory, dict)
        or type(schema_version) is not int
        or schema_version not in (1, 2, 3)
    ):
        raise HousekeepingError("release inventory has an unsupported schema")
    images = inventory.get("images")
    migrations = inventory.get("migrations", [])
    if schema_version in (2, 3) and "migrations" not in inventory:
        raise HousekeepingError(f"schema-{schema_version} release inventory is missing migration metadata")
    if not isinstance(images, dict) or not isinstance(migrations, list):
        raise HousekeepingError("release inventory has invalid image references")
    references = list(images.values())
    if schema_version == 3:
        smoke_test = inventory.get("smokeTest")
        if not isinstance(smoke_test, str) or not re.fullmatch(
            r"ghcr\.io/dhhyi/recipe-db-smoke-test@sha256:[0-9a-f]{64}",
            smoke_test,
        ):
            raise HousekeepingError("schema-3 release inventory has an invalid smoke-test image")
        references.append(smoke_test)
    for migration in migrations:
        if not isinstance(migration, dict):
            raise HousekeepingError("release inventory has invalid migration metadata")
        references.append(migration.get("image"))
    if not references or any(not isinstance(reference, str) for reference in references):
        raise HousekeepingError("release inventory contains a missing image reference")
    parsed = []
    for reference in references:
        match = re.fullmatch(
            r"ghcr\.io/dhhyi/(recipe-db-[a-z0-9-]+)@(sha256:[0-9a-f]{64})",
            reference,
        )
        if not match:
            raise HousekeepingError(f"invalid release image reference {reference!r}")
        package, digest = match.groups()
        parsed.append((package, digest))
    return parsed


def release_inventory(registry, digest):
    repository = "dhhyi/recipe-db-releases"
    actual, manifest = registry.get_manifest(repository, digest)
    if actual != digest or not isinstance(manifest, dict):
        raise HousekeepingError(f"release inventory digest mismatch for {digest}")
    layers = manifest.get("layers", [])
    if not isinstance(layers, list):
        raise HousekeepingError(f"release inventory {digest} has invalid layers")
    descriptors = []
    for layer in layers:
        if not isinstance(layer, dict):
            raise HousekeepingError(f"release inventory {digest} has an invalid layer")
        annotations = layer.get("annotations", {})
        title = annotations.get("org.opencontainers.image.title") if isinstance(
            annotations, dict
        ) else None
        media_type = layer.get("mediaType", "")
        if title == "release.json" or media_type in (
            "application/json",
            "application/vnd.dhhyi.recipe-db.release.v1+json",
        ):
            descriptors.append(layer)
    if len(descriptors) != 1:
        raise HousekeepingError(
            f"release inventory {digest} does not have one accessible release.json layer"
        )
    blob = registry.get_blob(repository, descriptors[0].get("digest", ""))
    try:
        return json.loads(blob)
    except (json.JSONDecodeError, TypeError) as error:
        raise HousekeepingError(f"release inventory {digest} contains invalid JSON") from error


def final_releases(releases):
    selected = []
    for release in releases:
        if release.get("draft") or release.get("prerelease"):
            continue
        tag = release.get("tag_name")
        if not isinstance(tag, str) or RELEASE_CANDIDATE_PATTERN.search(tag):
            continue
        selected.append((parse_time(release.get("published_at")), release))
    return sorted(selected, key=lambda item: item[0], reverse=True)


class Housekeeper:
    def __init__(self, api, registry, owner, repository, now=None, output=print):
        self.api = api
        self.registry = registry
        self.owner = owner
        self.repository = repository
        self.now = (now or datetime.now(timezone.utc)).astimezone(timezone.utc)
        self.output = output
        self.failures = []
        self.packages = {}
        self.production_blocked = False
        self.protected = {}

    def fail(self, message, production=False):
        self.failures.append(message)
        self.output(f"FAILURE {message}")
        if production:
            self.production_blocked = True

    def _inventory_unmanaged_package(self, name, reason):
        try:
            versions = parse_versions(self.api.list_versions(self.owner, name))
        except HousekeepingError as error:
            self.fail(f"could not inventory untouched package {name}: {error}")
            return
        self.output(
            f"INVENTORY package={name} kind=unrecognized versions={len(versions)} "
            f"action=untouched reason={reason}"
        )
        for version in versions:
            self.output(
                f"UNRECOGNIZED-VERSION package={name} version={version.identifier} "
                f"digest={version.digest} created={version.created_at.isoformat()}"
            )

    def _record_package_inventory(self, package_rows):
        expected = f"{self.owner}/{self.repository}"
        records = {}
        for row in package_rows:
            if not isinstance(row, dict):
                raise HousekeepingError(
                    "GitHub package inventory contains a malformed package entry"
                )
            name = row.get("name")
            if not isinstance(name, str) or not name:
                raise HousekeepingError(
                    "GitHub package inventory contains an entry without a package name"
                )
            if not name.startswith("recipe-db-"):
                if package_is_linked(row, self.owner, self.repository):
                    self.output(
                        f"UNKNOWN package={name} action=untouched manual-review=required"
                    )
                    self._inventory_unmanaged_package(
                        name, "package-name-not-recognized"
                    )
                continue
            classification = classify_package(name)
            if classification is None:
                self.output(f"UNKNOWN package={name} action=untouched manual-review=required")
                self._inventory_unmanaged_package(name, "package-name-not-recognized")
                continue
            kind, stream = classification
            if not package_is_linked(row, self.owner, self.repository):
                message = (
                    f"package {name} has ambiguous ownership; expected linked repository "
                    f"{expected}; package left untouched"
                )
                self.fail(message, production=kind in ("release", "application", "migrator"))
                self._inventory_unmanaged_package(name, "ownership-ambiguous")
                continue
            if not source_declaration_exists(name, kind, stream):
                self.output(
                    f"REVIEW package={name} reason=source-declaration-not-present "
                    "action=retention-policy-applies manual-review=required"
                )
            normalized = name.lower()
            if normalized in records:
                self.fail(
                    f"duplicate package inventory entry for {name}",
                    production=kind in ("release", "application", "migrator"),
                )
                continue
            records[normalized] = Package(
                name=name,
                kind=kind,
                stream=stream,
                versions=[],
                versions_by_digest={},
            )
        for record in records.values():
            try:
                record.versions = parse_versions(
                    self.api.list_versions(self.owner, record.name)
                )
                record.versions_by_digest = {
                    version.digest: version for version in record.versions
                }
                if not record.versions:
                    raise HousekeepingError("package has no versions to retain")
            except HousekeepingError as error:
                record.versions_error = str(error)
                self.fail(
                    f"could not inventory {record.name}: {error}",
                    production=record.kind == "release",
                )
            self.output(
                f"INVENTORY package={record.name} kind={record.kind} "
                f"stream={record.stream} versions={len(record.versions)}"
            )
        self.packages = records

    def _protect_image_reference(self, package_name, digest):
        record = self.packages.get(package_name.lower())
        if record is None or record.kind not in ("application", "migrator"):
            raise HousekeepingError(
                f"release inventory references unrecognized package {package_name}"
            )
        if record.versions_error:
            raise HousekeepingError(
                f"cannot inspect referenced package {package_name}: {record.versions_error}"
            )
        if digest not in record.versions_by_digest:
            raise HousekeepingError(
                f"release reference {package_name}@{digest} is absent from the complete "
                "package-version inventory"
            )
        return collect_manifest_graph(
            self.registry, f"{self.owner}/{package_name}", digest, require_multiarch=True
        )

    def _protect_release_inventories(self, records):
        release_package = records.get("recipe-db-releases")
        if release_package is None:
            self.fail(
                "release inventory package is missing; production deletion is disabled",
                production=True,
            )
            return
        if release_package.versions_error:
            self.fail(
                "release inventory package versions are incomplete; production deletion "
                "is disabled",
                production=True,
            )
            return

        try:
            releases = self.api.list_releases(self.owner, self.repository)
            final = final_releases(releases)
        except HousekeepingError as error:
            self.fail(
                f"could not identify protected GitHub releases: {error}; "
                "production deletion is disabled",
                production=True,
            )
            return

        cutoff = self.now - timedelta(days=7)
        latest_release_ids = {
            release.get("id", id(release)) for _, release in final[:20]
        }
        retained_release_digests = {
            version.digest
            for version in release_package.versions
            if is_recent_production_version(version.created_at, cutoff)
        }
        retained_release_digests.add(
            max(release_package.versions, key=lambda version: version.created_at).digest
        )
        for published_at, release in final:
            if published_at >= cutoff or release.get("id", id(release)) in latest_release_ids:
                references = RELEASE_REFERENCE_PATTERN.findall(release.get("body") or "")
                unique_references = set(references)
                if len(unique_references) != 1:
                    self.fail(
                        f"protected GitHub release {release.get('tag_name')} does not identify "
                        "exactly one immutable release inventory",
                        production=True,
                    )
                    continue
                retained_release_digests.update(unique_references)

        verified_references = set()
        with ThreadPoolExecutor(max_workers=6) as executor:
            for index, digest in enumerate(sorted(retained_release_digests), start=1):
                self.output(
                    f"PROTECTING release={digest} progress={index}/{len(retained_release_digests)}"
                )
                if digest not in release_package.versions_by_digest:
                    self.fail(
                        f"protected release inventory {digest} is absent from the complete "
                        "release package inventory",
                        production=True,
                    )
                    continue
                try:
                    references = inventory_references(release_inventory(self.registry, digest))
                    self.protected.setdefault("recipe-db-releases", set()).add(digest)
                    pending = {
                        reference: executor.submit(self._protect_image_reference, *reference)
                        for reference in dict.fromkeys(references)
                        if reference not in verified_references
                    }
                    for reference, future in pending.items():
                        package_name, _ = reference
                        graph = future.result()
                        self.protected.setdefault(package_name.lower(), set()).update(graph)
                        verified_references.add(reference)
                except HousekeepingError as error:
                    self.fail(
                        f"could not identify references in protected release inventory "
                        f"{digest}: {error}; production deletion is disabled",
                        production=True,
                    )

    def _delete_versions(self, record, retained, reasons):
        deleted = 0
        for version in sorted(record.versions, key=lambda item: item.created_at):
            if version.digest in retained:
                reason = ",".join(sorted(reasons.get(version.digest, {"dependency"})))
                self.output(
                    f"RETAINED package={record.name} version={version.identifier} "
                    f"digest={version.digest} reason={reason}"
                )
                continue
            try:
                self.api.delete_version(self.owner, record.name, version.identifier)
                deleted += 1
                self.output(
                    f"DELETED package={record.name} version={version.identifier} "
                    f"digest={version.digest}"
                )
            except HousekeepingError as error:
                self.fail(
                    f"could not delete {record.name} version {version.identifier}: {error}"
                )
        self.output(
            f"PACKAGE-SUMMARY package={record.name} retained={len(retained)} "
            f"deleted={deleted}"
        )

    def _report_retained(self, record, reason):
        for version in record.versions:
            self.output(
                f"RETAINED package={record.name} version={version.identifier} "
                f"digest={version.digest} reason={reason}"
            )

    def _clean_cache(self, record):
        if record.versions_error:
            self.fail(f"skipping cache package {record.name}: {record.versions_error}")
            return
        try:
            digest, _ = self.registry.get_manifest(
                f"{self.owner}/{record.name}", "latest"
            )
            active_version = record.versions_by_digest.get(digest)
            if active_version is None or "latest" not in active_version.tags:
                self.output(f"REFRESH package={record.name} reason=active-cache-reference-moved")
                record.versions = parse_versions(
                    self.api.list_versions(self.owner, record.name)
                )
                record.versions_by_digest = {
                    version.digest: version for version in record.versions
                }
                active_version = record.versions_by_digest.get(digest)
            if active_version is None or "latest" not in active_version.tags:
                raise HousekeepingError(
                    "active latest cache reference is absent from the complete version inventory"
                )
            graph = set()
            reasons = {}
            cutoff = self.now - timedelta(days=7)
            retained_roots = {
                version.digest
                for version in record.versions
                if is_recent_cache_version(version.created_at, self.now)
            }
            retained_roots.add(digest)
            latest_version = max(record.versions, key=lambda version: version.created_at)
            retained_roots.add(latest_version.digest)
            for root in retained_roots:
                graph.update(
                    collect_manifest_graph(
                        self.registry, f"{self.owner}/{record.name}", root
                    )
                )
                version = record.versions_by_digest[root]
                if is_recent_cache_version(version.created_at, self.now):
                    reasons.setdefault(root, set()).add("last-7-days")
                if root == digest:
                    reasons.setdefault(root, set()).add("active-cache-reference")
                if root == latest_version.digest:
                    reasons.setdefault(root, set()).add("last-usable-version")
            for retained_digest in graph:
                if retained_digest in record.versions_by_digest:
                    reasons.setdefault(retained_digest, set()).add(
                        "retained-cache-manifest-reference"
                    )
            self._delete_versions(record, graph, reasons)
        except HousekeepingError as error:
            self.fail(f"skipping cache package {record.name}: {error}")
            self._report_retained(record, "cache-safety-check-failed")

    def _clean_production(self, record, cutoff):
        if record.versions_error:
            self.fail(f"skipping production package {record.name}: {record.versions_error}")
            return
        retained_roots = {
            version.digest
            for version in record.versions
            if is_recent_production_version(version.created_at, cutoff)
        }
        reasons = {}
        for digest in retained_roots:
            reasons.setdefault(digest, set()).add("last-7-days")
        latest_version = max(record.versions, key=lambda version: version.created_at)
        retained_roots.add(latest_version.digest)
        reasons.setdefault(latest_version.digest, set()).add("last-usable-version")
        protected = self.protected.get(record.name.lower(), set())
        retained_roots.update(protected)
        for digest in protected:
            reasons.setdefault(digest, set()).add("protected-release-reference")

        graph = set()
        try:
            for root in retained_roots:
                if root in protected:
                    graph.add(root)
                    continue
                graph.update(
                    collect_manifest_graph(
                        self.registry, f"{self.owner}/{record.name}", root
                    )
                )
                if root in record.versions_by_digest and root not in reasons:
                    reasons[root] = {"retained-manifest"}
            for digest in graph:
                if digest in record.versions_by_digest and digest not in reasons:
                    reasons[digest] = {"retained-manifest-reference"}
        except HousekeepingError as error:
            self.fail(
                f"skipping production package {record.name}; retained manifest graph "
                f"could not be verified: {error}"
            )
            self._report_retained(record, "production-safety-check-failed")
            return
        self._delete_versions(record, graph, reasons)

    def run(self):
        try:
            package_rows = self.api.list_packages(self.owner)
        except HousekeepingError as error:
            self.fail(f"could not complete GHCR package inventory: {error}")
            return 1

        self.output(f"INVENTORY packages-returned={len(package_rows)}")
        try:
            self._record_package_inventory(package_rows)
        except HousekeepingError as error:
            self.fail(f"could not classify complete GHCR package inventory: {error}")
            return 1
        self._protect_release_inventories(self.packages)

        cache_records = [
            record for record in self.packages.values() if record.kind == "cache"
        ]
        for record in cache_records:
            self._clean_cache(record)

        production_records = [
            record
            for record in self.packages.values()
            if record.kind in ("release", "application", "migrator")
        ]
        if self.production_blocked:
            self.output(
                "SKIPPED production-version deletion because protected release "
                "inventories or references could not be established"
            )
            for record in production_records:
                self._report_retained(record, "production-protection-incomplete")
        else:
            cutoff = self.now - timedelta(days=7)
            for record in production_records:
                self._clean_production(record, cutoff)

        self.output(
            f"SUMMARY packages={len(self.packages)} failures={len(self.failures)} "
            "storage-reclaimed=not-measured"
        )
        return 1 if self.failures else 0


def main():
    token = os.environ.get("GITHUB_TOKEN")
    if not token:
        print("FAILURE GITHUB_TOKEN is required", file=sys.stdout)
        return 1
    inventory_token = os.environ.get("GHCR_INVENTORY_TOKEN")
    if not inventory_token:
        print("FAILURE GHCR_INVENTORY_TOKEN is required", file=sys.stdout)
        return 1
    repository = os.environ.get("GITHUB_REPOSITORY", f"{OWNER}/{REPOSITORY}")
    if repository.lower() != f"{OWNER}/{REPOSITORY}":
        print(
            f"FAILURE refusing to inspect unexpected repository {repository!r}",
            file=sys.stdout,
        )
        return 1
    try:
        housekeeper = Housekeeper(
            GitHubAPI(token, inventory_token=inventory_token),
            Registry(),
            owner=OWNER,
            repository=REPOSITORY,
        )
        return housekeeper.run()
    except (HousekeepingError, GitHubRateLimitError) as error:
        print(f"FAILURE {error}", file=sys.stdout)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
