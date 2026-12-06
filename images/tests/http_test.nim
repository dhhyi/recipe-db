import std/[httpclient, json, options, os, osproc, sequtils, strtabs, strutils, unittest, uri]
import pixie
import ../storage

const
  root = "tests/http-test-data"
  base = "http://127.0.0.1:18432"

proc filename(metadata: JsonNode, key: string): string =
  decodeUrl(metadata[key].getStr[8 .. ^1], decodePlus = false)

proc serverEnvironment(mode: Option[string], maxPixels, maxUploadBytes: int): StringTableRef =
  result = newStringTable(modeCaseSensitive)
  for key, value in envPairs():
    result[key] = value
  result["PORT"] = "18432"
  result["DATA_LOCATION"] = root
  result.del("MODE")
  if mode.isSome:
    result["MODE"] = mode.get
  result["MAX_PIXELS"] = $maxPixels
  result["MAX_UPLOAD_BYTES"] = $maxUploadBytes

proc startServer(mode = some("testing"), maxPixels = 40_000_000,
    maxUploadBytes = 10 * 1024 * 1024): Process =
  let environment = serverEnvironment(mode, maxPixels, maxUploadBytes)
  result = startProcess("./server", env = environment,
      options = {poParentStreams})
  let client = newHttpClient(timeout = 100)
  defer: client.close()
  for attempt in 0 ..< 100:
    try:
      if client.get(base & "/health").code == Http204:
        return
    except CatchableError:
      discard
    sleep(20)
  result.terminate()
  discard result.waitForExit()
  result.close()
  raise newException(IOError, "Test server did not become ready")

proc checkInvalidMode(mode: string) =
  let environment = serverEnvironment(some(mode),
      40_000_000, 10 * 1024 * 1024)
  let server = startProcess("./server", env = environment,
      options = {poParentStreams})
  check server.waitForExit() != 0
  server.close()

proc stopServer(server: Process) =
  server.terminate()
  discard server.waitForExit()
  server.close()

suite "backend HTTP publication contract":
  test "validates mode values and rejects unsupported configuration":
    for mode in ["", "Production", " production", "testing "]:
      checkInvalidMode(mode)

  test "startup initializes missing image folders and fails on invalid roots":
    let startupRoot = root & "-startup"
    createDir(startupRoot)
    defer: removeDir(startupRoot)

    let legacy = startupRoot / "public"
    createDir(legacy)
    let permissions = getFilePermissions(startupRoot)
    let environment = serverEnvironment(some("production"),
        40_000_000, 10 * 1024 * 1024)
    environment["DATA_LOCATION"] = startupRoot
    let initialized = startProcess("./server", env = environment,
        options = {poParentStreams})
    sleep(100)
    stopServer(initialized)
    check dirExists(legacy)
    check dirExists(startupRoot / "manifests")
    check getFilePermissions(startupRoot) == permissions

    let blocker = startupRoot / "not-a-directory"
    writeFile(blocker, "untouched")
    let inaccessibleRoot = blocker / "data"
    environment["DATA_LOCATION"] = inaccessibleRoot
    let failed = startProcess("./server", env = environment,
        options = {poParentStreams})
    check failed.waitForExit(5000) == 1
    failed.close()
    check readFile(blocker) == "untouched"
    check not fileExists(inaccessibleRoot / "storage-version")

  test "backup startup rejects missing image folders without changing data":
    let startupRoot = root & "-backup-startup"
    createDir(startupRoot)
    defer: removeDir(startupRoot)

    let sentinel = startupRoot / "existing"
    writeFile(sentinel, "untouched")
    let environment = serverEnvironment(some("backup"),
        40_000_000, 10 * 1024 * 1024)
    for missing in ["root", "public", "manifests"]:
      let dataRoot = startupRoot / missing
      environment["DATA_LOCATION"] = dataRoot
      if missing != "root":
        let existingFolder = dataRoot /
            (if missing == "public": "manifests" else: "public")
        createDir(existingFolder)
        writeFile(existingFolder / "existing", "untouched")

      let server = startProcess("./server", env = environment,
          options = {poParentStreams})
      let exitCode = server.waitForExit(5000)
      if exitCode == -1:
        server.terminate()
        discard server.waitForExit()
      server.close()
      check exitCode == 1
      check readFile(sentinel) == "untouched"
      if missing == "root":
        check not dirExists(dataRoot)
      else:
        check not dirExists(dataRoot / missing)
        let existingFolder = dataRoot /
            (if missing == "public": "manifests" else: "public")
        check readFile(existingFolder / "existing") == "untouched"

  test "off-center crop pixels, strict errors and failed saves preserve the complete pair":
    if dirExists(root):
      removeDir(root)
    var server = startServer()
    let client = newHttpClient(timeout = 5000)
    defer:
      client.close()
      server.stopServer()
      if dirExists(root):
        removeDir(root)
    let source = newImage(1200, 900)
    source.fill(parseHtmlColor("#ff0000"))
    for y in 200 ..< 650:
      for x in 600 ..< 1200:
        source[x, y] = parseHtmlColor(
            if x < 900: "#00ff00" else: "#0000ff").rgbx
    let body = source.encodeImage(PngFormat)
    let query = "?cropX=600&cropY=200&cropWidth=600&cropHeight=450"
    proc upload(query: string, bytes = body, mime = "image/png"): Response =
      client.request(base & "/images/crop" & query, httpMethod = HttpPost,
          body = bytes, headers = newHttpHeaders({"Content-Type": mime}))
    let response = upload(query)
    check response.code == Http201
    let saved = parseJson(response.body)
    var savedBytes: array[2, string]
    for i, key in ["url", "thumbUrl"]:
      let bytes = client.getContent(base & saved[key].getStr)
      savedBytes[i] = bytes
      let image = decodeImage(bytes)
      check image.width == (if i == 0: 648 else: 300)
      check image.height == (if i == 0: 486 else: 225)
      check image[image.width div 4, image.height div 2] ==
          parseHtmlColor("#00ff00").rgbx
      check image[image.width * 3 div 4, image.height div 2] ==
          parseHtmlColor("#0000ff").rgbx
    let store = ImageStorage(root: root)
    check toSeq(walkDir(store.publicFolder)).len == 2
    for (query, code, field) in [
        ("?cropX=-1&cropY=0&cropWidth=300&cropHeight=225", "invalid-crop",
            "cropX"),
        ("?cropX=1.5&cropY=0&cropWidth=300&cropHeight=225", "invalid-crop",
            "cropX"),
        ("?cropX=&cropY=0&cropWidth=300&cropHeight=225", "invalid-crop",
            "cropX"),
        ("?cropX=0&cropY=0&cropWidth=0&cropHeight=225", "invalid-crop",
            "cropWidth"),
        ("?cropX=0&cropX=1&cropY=0&cropWidth=300&cropHeight=225",
            "invalid-crop", "cropX"),
        ("?cropX=999999999999999999999999&cropY=0&cropWidth=300&cropHeight=225",
          "invalid-crop", "cropX"),
        ("?cropX=0&cropY=676&cropWidth=300&cropHeight=225",
            "crop-out-of-bounds", ""),
        ("?cropX=9223372036854775807&cropY=0&cropWidth=300&cropHeight=225",
          "crop-out-of-bounds", "")]:
      let rejected = upload(query)
      check rejected.code == Http400
      check rejected.headers["Content-Type"] == "application/problem+json"
      check rejected.headers["Cache-Control"] == "no-store"
      let problem = parseJson(rejected.body)
      check problem["type"].getStr == "about:blank"
      check problem["status"].getInt == 400
      check problem["code"].getStr == code
      check not problem.hasKey("field")
      if field.len > 0:
        check problem["errors"][0]["queryParameter"].getStr == field
        check problem["errors"][0]["detail"] == problem["detail"]
      else:
        check not problem.hasKey("errors")
      check parseJson(client.getContent(base & "/images/crop/meta")) == %*[saved]
    for (bytes, mime, code) in [
        ("not an image", "image/png", "unsupported-content-type"),
        ("\x89PNG\r\n\x1A\nbroken", "image/png", "invalid-image"),
        (body, "image/jpeg", "unsupported-content-type")]:
      let rejected = upload(query, bytes, mime)
      check rejected.code == Http400
      check parseJson(rejected.body)["code"].getStr == code
    let replacement = newImage(600, 450)
    replacement.fill(parseHtmlColor("#ffffff"))
    let blockedThumb = replacement.resize(300, 225).encodeImage(PngFormat)
    let blockedPath = store.publicFolder /
        ("crop-" & outputHash(blockedThumb) & "-thumb.png")
    createDir(blockedPath)
    let failed = upload("?cropX=0&cropY=0&cropWidth=600&cropHeight=450",
        replacement.encodeImage(PngFormat))
    check failed.code == Http500
    check parseJson(failed.body)["code"].getStr == "storage-error"
    check parseJson(client.getContent(base & "/images/crop/meta")) == %*[saved]
    for i, key in ["url", "thumbUrl"]:
      check client.getContent(base & saved[key].getStr) == savedBytes[i]
    for kind, path in walkDir(store.publicFolder):
      check ".pending-" notin path
    for kind, path in walkDir(store.manifestFolder):
      check ".pending-" notin path
    client.close()
    server.stopServer()
    server = startServer(maxPixels = 100)
    let tooManyPixels = upload(query)
    check tooManyPixels.code == Http400
    check parseJson(tooManyPixels.body)["code"].getStr == "image-too-large"
    check parseJson(client.getContent(base & "/images/crop/meta")) == %*[saved]
    client.close()
    server.stopServer()
    server = startServer(maxUploadBytes = 64)
    let tooManyBytes = upload(query)
    check tooManyBytes.code == Http413
    discard tooManyBytes.body
    check parseJson(client.getContent(base & "/images/crop/meta")) == %*[saved]

  test "metadata, immutable headers, private files, errors, restart and production wipe guard":
    if dirExists(root):
      removeDir(root)
    var server = startServer()
    let client = newHttpClient(timeout = 2000)
    defer:
      client.close()
      server.stopServer()
      if dirExists(root):
        removeDir(root)

    let availability = client.request(base & "/images", httpMethod = HttpHead)
    check availability.code == Http204
    check availability.body.len == 0

    let image = newImage(70, 40)
    image.fill(parseHtmlColor("#ff0000"))
    let input = image.encodeImage(PngFormat)
    let id = repeat('a', 128)
    let uploaded = client.request(base & "/images/" & id, httpMethod = HttpPost,
        body = input, headers = newHttpHeaders({"Content-Type": "image/png"}))
    check uploaded.code == Http201
    check uploaded.headers["Content-Type"] == "application/json"
    let published = parseJson(uploaded.body)
    check published["width"].getInt == 648
    check published["height"].getInt == 486
    let metadata = client.get(base & "/images/" & id & "/meta")
    check metadata.code == Http200
    check metadata.headers["Cache-Control"] == "no-store"
    check parseJson(metadata.body).kind == JArray
    check parseJson(metadata.body).len == 1
    check parseJson(metadata.body)[0] == published
    var originalBytes: array[2, string]
    for index, key in ["url", "thumbUrl"]:
      let response = client.get(base & published[key].getStr)
      check response.code == Http200
      check response.headers["Content-Type"] == "image/png"
      check response.headers["Cache-Control"] ==
          "public, max-age=31536000, immutable"
      let bytes = response.body
      originalBytes[index] = bytes
      check parseImageName(published[key].getStr[8 .. ^1]).hash == outputHash(bytes)
      if key == "url":
        check bytes.len == published["size"].getInt
      let cached = client.request(base & published[key].getStr,
          headers = newHttpHeaders({"If-None-Match": $response.headers["ETag"]}))
      check cached.code == Http304
      check cached.headers["Cache-Control"] ==
          "public, max-age=31536000, immutable"
      discard cached.body
    for path in ["/public/" & id & ".png", "/public/" & id & ".json",
        "/manifests/" & id & ".json",
        published["url"].getStr & ".pending-1", "/public/../manifests/" & id & ".json"]:
      let response = client.get(base & path)
      check response.code == Http404
      check "immutable" notin response.headers.getOrDefault("Cache-Control")
      discard response.body
    let specialId = "recipe #?+%:ümlaut"
    let specialUpload = client.request(base & "/images/" &
        encodeUrl(specialId, usePlus = false), httpMethod = HttpPost,
        body = input, headers = newHttpHeaders({"Content-Type": "image/png"}))
    check specialUpload.code == Http201
    let special = parseJson(specialUpload.body)
    check special["recipeId"].getStr == specialId
    let specialImage = client.get(base & special["url"].getStr)
    check specialImage.code == Http200
    discard specialImage.body
    image.fill(parseHtmlColor("#0000ff"))
    let replacement = client.request(base & "/images/" & id,
        httpMethod = HttpPost, body = image.encodeImage(PngFormat),
        headers = newHttpHeaders({"Content-Type": "image/png"}))
    check replacement.code == Http201
    let replaced = parseJson(replacement.body)
    check replaced["url"] != published["url"]
    check replaced["thumbUrl"] != published["thumbUrl"]
    image.fill(parseHtmlColor("#00ff00"))
    let added = client.request(base & "/images/" & id,
        httpMethod = HttpPost, body = image.encodeImage(PngFormat),
        headers = newHttpHeaders({"Content-Type": "image/png"}))
    check added.code == Http201
    let latest = parseJson(added.body)
    let defaultMetadata = client.get(base & "/images/" & id & "/meta")
    check defaultMetadata.code == Http200
    check parseJson(defaultMetadata.body).kind == JArray
    check parseJson(defaultMetadata.body).len == 3
    check parseJson(defaultMetadata.body)[0] == latest
    let defaultOnly = client.get(base & "/images/" & id & "/meta/0")
    check defaultOnly.code == Http200
    check parseJson(defaultOnly.body) == latest
    client.close()
    server.stopServer()
    server = startServer()
    let afterRestart = client.get(base & "/images/" & id & "/meta")
    check afterRestart.code == Http200
    check parseJson(afterRestart.body)[0] == latest
    for index, key in ["url", "thumbUrl"]:
      let retained = client.get(base & published[key].getStr)
      check retained.code == Http200
      let bytes = retained.body
      check bytes == originalBytes[index]
      check outputHash(bytes) == parseImageName(published[key].getStr[8 .. ^1]).hash

    let store = ImageStorage(root: root)
    writeFile(store.manifestPath(id), "{")
    let deleteFailure = client.request(
        base & "/images/" & id & "/" & latest["id"].getStr,
        httpMethod = HttpDelete)
    check deleteFailure.code == Http500
    check deleteFailure.headers["Content-Type"] == "application/problem+json"
    check deleteFailure.headers["Cache-Control"] == "no-store"
    check parseJson(deleteFailure.body)["code"].getStr == "storage-error"
    check readFile(store.manifestPath(id)) == "{"
    let corrupt = client.get(base & "/images/" & id & "/meta")
    check corrupt.code == Http500
    check corrupt.headers["Content-Type"] == "application/problem+json"
    check corrupt.headers["Cache-Control"] == "no-store"
    check parseJson(corrupt.body)["code"].getStr == "metadata-error"
    writeFile(store.manifestPath(id), "[" & $replaced & "]")
    removeFile(store.publicFolder / replaced["thumbUrl"].getStr[8 .. ^1])
    let missing = client.get(base & "/images/" & id & "/meta")
    check missing.code == Http500
    check parseJson(missing.body)["code"].getStr == "metadata-error"
    let absent = client.get(base & "/images/absent/meta")
    check absent.code == Http200
    check parseJson(absent.body) == newJArray()
    let absentDefault = client.get(base & "/images/absent/meta/0")
    check absentDefault.code == Http404
    check absentDefault.headers["Cache-Control"] == "no-store"
    check parseJson(absentDefault.body)["code"].getStr == "image-not-found"
    let deleted = client.request(base & "/images/" & id,
        httpMethod = HttpDelete)
    check deleted.code == Http204
    discard deleted.body
    let deletedImage = client.get(base & published["url"].getStr)
    check deletedImage.code == Http404
    check "immutable" notin deletedImage.headers.getOrDefault("Cache-Control")
    discard deletedImage.body
    client.close()
    server.stopServer()
    server = startServer(mode = some("production"))
    let productionAvailability = client.request(base & "/images", httpMethod = HttpHead)
    check productionAvailability.code == Http404
    discard productionAvailability.body
    client.close()
    for path in ["/images", "/images/"]:
      let explicitProduction = client.request(base & path, httpMethod = HttpDelete)
      check explicitProduction.code == Http404
      discard explicitProduction.body
      check fileExists(store.manifestPath(specialId))
    client.close()
    server.stopServer()
    server = startServer(mode = none(string))
    let defaultAvailability = client.request(base & "/images", httpMethod = HttpHead)
    check defaultAvailability.code == Http404
    discard defaultAvailability.body
    client.close()
    for path in ["/images", "/images/"]:
      let guarded = client.request(base & path, httpMethod = HttpDelete)
      check guarded.code == Http404
      discard guarded.body
      check fileExists(store.manifestPath(specialId))
    client.close()
    server.stopServer()
    server = startServer(mode = some("backup"))
    let backupAvailability = client.request(base & "/images", httpMethod = HttpHead)
    check backupAvailability.code == Http404
    discard backupAvailability.body
    client.close()
    server.stopServer()
    server = startServer(mode = some("testing"))
    let testingAvailability = client.request(base & "/images", httpMethod = HttpHead)
    check testingAvailability.code == Http204
    check testingAvailability.body.len == 0
    let wiped = client.request(base & "/images/", httpMethod = HttpDelete)
    check wiped.code == Http204
    discard wiped.body
    check not fileExists(store.manifestPath(specialId))
    let repeated = client.request(base & "/images", httpMethod = HttpDelete)
    check repeated.code == Http204
    discard repeated.body

  test "backup maintenance APIs enumerate, compact, purge, and block writes":
    if dirExists(root):
      removeDir(root)
    var bootstrap = startServer(mode = some("testing"))
    bootstrap.stopServer()
    let seedStore = ImageStorage(root: root)
    let seedNormal = newImage(648, 486)
    let seedThumb = newImage(300, 225)
    seedNormal.fill(parseHtmlColor("#ff0000"))
    seedThumb.fill(parseHtmlColor("#ff0000"))
    discard seedStore.publish("recipe-a", seedNormal.encodeImage(PngFormat),
        seedThumb.encodeImage(PngFormat))
    var server = startServer(mode = some("backup"))
    let client = newHttpClient(timeout = 5000)
    defer:
      client.close()
      server.stopServer()
      if dirExists(root):
        removeDir(root)

    let store = ImageStorage(root: root)
    let a = newImage(648, 486)
    let aThumb = newImage(300, 225)
    a.fill(parseHtmlColor("#ff0000"))
    aThumb.fill(parseHtmlColor("#ff0000"))
    let b = newImage(648, 486)
    let bThumb = newImage(300, 225)
    b.fill(parseHtmlColor("#0000ff"))
    bThumb.fill(parseHtmlColor("#0000ff"))
    let first = store.publish("recipe-a", a.encodeImage(PngFormat),
        aThumb.encodeImage(PngFormat))
    let superseded = store.publish("recipe-a", b.encodeImage(PngFormat),
        bThumb.encodeImage(PngFormat))
    let current = store.publish("recipe-a", a.encodeImage(PngFormat),
        aThumb.encodeImage(PngFormat))
    let c = newImage(648, 486)
    let cThumb = newImage(300, 225)
    c.fill(parseHtmlColor("#00ff00"))
    cThumb.fill(parseHtmlColor("#00ff00"))
    let stale = store.publish("recipe-a", c.encodeImage(PngFormat),
        cThumb.encodeImage(PngFormat))
    check store.deleteImage("recipe-a", stale["id"].getStr)
    check fileExists(store.publicFolder / stale.filename("url"))
    check fileExists(store.publicFolder / stale.filename("thumbUrl"))
    discard store.publish("recipe-c", b.encodeImage(PngFormat),
        bThumb.encodeImage(PngFormat))
    writeFile(store.manifestPath("recipe-c"), "{")
    let specialId = " recipe #?+%:ümlaut "
    discard store.publish(specialId, a.encodeImage(PngFormat),
        aThumb.encodeImage(PngFormat))

    let status = client.get(base & "/maintenance/status")
    check status.code == Http200
    check parseJson(status.body)["service"].getStr == "images"
    check parseJson(status.body)["mode"].getStr == "backup"
    let listed = client.get(base & "/maintenance/recipe-ids/")
    check listed.code == Http200
    check parseJson(listed.body)["recipeIds"] == %*[specialId, "recipe-a", "recipe-c"]

    let textHeaders = newHttpHeaders({"Content-Type": "text/plain; charset=UTF-8"})
    let compact = client.request(base & "/maintenance/compact",
        httpMethod = HttpPost, body = "recipe-a", headers = textHeaders)
    check compact.code == Http204
    let specialCompact = client.request(base & "/maintenance/compact/",
        httpMethod = HttpPost, body = specialId, headers = textHeaders)
    check specialCompact.code == Http204
    check store.metadata(specialId)["recipeId"].getStr == specialId
    check store.metadata("recipe-a") == current
    check fileExists(store.publicFolder / first.filename("url"))
    check fileExists(store.publicFolder / current.filename("thumbUrl"))
    check fileExists(store.publicFolder / superseded.filename("url"))
    check fileExists(store.publicFolder / superseded.filename("thumbUrl"))
    check not fileExists(store.publicFolder / stale.filename("url"))
    check not fileExists(store.publicFolder / stale.filename("thumbUrl"))
    let repeatedCompact = client.request(base & "/maintenance/compact/",
        httpMethod = HttpPost, body = "recipe-a", headers = textHeaders)
    check repeatedCompact.code == Http204
    check store.metadata("recipe-a") == current
    check fileExists(store.publicFolder / current.filename("url"))
    check fileExists(store.publicFolder / superseded.filename("url"))

    let purge = client.request(base & "/maintenance/recipes/purge/",
        httpMethod = HttpPost, body = "recipe-c", headers = textHeaders)
    check purge.code == Http204
    let repeated = client.request(base & "/maintenance/recipes/purge",
        httpMethod = HttpPost, body = "recipe-c", headers = textHeaders)
    check repeated.code == Http204
    let specialPurge = client.request(base & "/maintenance/recipes/purge/",
        httpMethod = HttpPost, body = specialId, headers = textHeaders)
    check specialPurge.code == Http204
    check not fileExists(store.manifestPath(specialId))
    check parseJson(client.getContent(base & "/maintenance/recipe-ids"))["recipeIds"] ==
        %*["recipe-a"]

    let manifestBeforeInvalid = readFile(store.manifestPath("recipe-a"))
    for path in ["/maintenance/recipes/purge", "/maintenance/recipes/purge/",
        "/maintenance/compact", "/maintenance/compact/"]:
      for invalid in ["", "../recipe-a", "recipe-a\n", repeat('a', 129), "\xFF"]:
        let response = client.request(base & path, httpMethod = HttpPost,
            body = invalid, headers = textHeaders)
        check response.code == Http400
        let problem = parseJson(response.body)
        check problem["code"].getStr == "invalid-input"
        check not problem.hasKey("field")
        check not problem.hasKey("errors")
        check problem["detail"].getStr.len > 0
      for contentType in ["application/octet-stream", "text/plain; charset=iso-8859-1"]:
        let response = client.request(base & path, httpMethod = HttpPost,
            body = "recipe-a", headers = newHttpHeaders({"Content-Type": contentType}))
        check response.code == Http415
        check parseJson(response.body)["code"].getStr == "unsupported-content-type"
      check readFile(store.manifestPath("recipe-a")) == manifestBeforeInvalid

    let blockedUpload = client.request(base & "/images/recipe-a",
        httpMethod = HttpPost, body = "not an image",
        headers = newHttpHeaders({"Content-Type": "image/png"}))
    check blockedUpload.code == Http503
    check parseJson(blockedUpload.body)["code"].getStr == "maintenance-mode"
    let blockedDelete = client.request(base & "/images/recipe-a",
        httpMethod = HttpDelete)
    check blockedDelete.code == Http503
    check parseJson(blockedDelete.body)["code"].getStr == "maintenance-mode"
    let blockedImageDelete = client.request(base & "/images/recipe-a/" &
        current["id"].getStr, httpMethod = HttpDelete)
    check blockedImageDelete.code == Http503
    check parseJson(blockedImageDelete.body)["code"].getStr == "maintenance-mode"
    check store.collection("recipe-a").len == 2
    let manifestBeforeBlockedReorder = readFile(store.manifestPath("recipe-a"))
    let blockedOrder = %*[superseded["id"], current["id"]]
    let blockedReorder = client.request(base & "/images/recipe-a/order",
        httpMethod = HttpPut, body = $blockedOrder,
        headers = newHttpHeaders({"Content-Type": "application/json"}))
    check blockedReorder.code == Http503
    check parseJson(blockedReorder.body)["code"].getStr == "maintenance-mode"
    check readFile(store.manifestPath("recipe-a")) == manifestBeforeBlockedReorder
    let blockedReset = client.request(base & "/images", httpMethod = HttpDelete)
    check blockedReset.code == Http404
    check fileExists(store.manifestPath("recipe-a"))

    writeFile(store.manifestPath("recipe-a"), "{")
    let invalidState = client.request(base & "/maintenance/compact",
        httpMethod = HttpPost, body = "recipe-a", headers = textHeaders)
    check invalidState.code == Http409
    check parseJson(invalidState.body)["code"].getStr == "image-state-invalid"
    check parseImageName(extractFilename(store.publicFolder / first.filename("url"))).valid

    client.close()
    server.stopServer()
    for mode in ["testing", "production"]:
      server = startServer(mode = some(mode))
      let unavailable = client.get(base & "/maintenance/status")
      check unavailable.code == Http404
      check parseJson(unavailable.body)["code"].getStr == "not-found"
      for path in ["/maintenance/recipes/purge", "/maintenance/recipes/purge/",
          "/maintenance/compact", "/maintenance/compact/"]:
        let denied = client.request(base & path, httpMethod = HttpPost,
            body = "recipe-a", headers = textHeaders)
        check denied.code == Http404
        check parseJson(denied.body)["code"].getStr == "not-found"
      check readFile(store.manifestPath("recipe-a")) == "{"
      if mode == "testing":
        client.close()
        server.stopServer()

  test "collection, default, individual deletion, and image limit routes":
    if dirExists(root):
      removeDir(root)
    var server = startServer()
    let client = newHttpClient(timeout = 5000)
    defer:
      client.close()
      server.stopServer()
      if dirExists(root):
        removeDir(root)

    proc imageBytes(color: string): string =
      let image = newImage(70, 40)
      image.fill(parseHtmlColor(color))
      image.encodeImage(PngFormat)

    proc upload(recipeId, color: string): Response =
      client.request(base & "/images/" & recipeId, httpMethod = HttpPost,
          body = imageBytes(color),
          headers = newHttpHeaders({"Content-Type": "image/png"}))

    let empty = client.get(base & "/images/empty/meta/")
    check empty.code == Http200
    check empty.headers["Cache-Control"] == "no-store"
    check parseJson(empty.body) == newJArray()
    let invalidRecipe = client.get(base & "/images/invalid..id/meta")
    check invalidRecipe.code == Http404
    check parseJson(invalidRecipe.body)["code"].getStr == "image-not-found"
    let invalidRecipeDefault = client.get(base & "/images/invalid..id/meta/0")
    check invalidRecipeDefault.code == Http404
    check parseJson(invalidRecipeDefault.body)["code"].getStr == "image-not-found"
    for path in ["/images/empty/meta/0", "/images/empty/meta/0/"]:
      let missing = client.get(base & path)
      check missing.code == Http404
      check parseJson(missing.body)["code"].getStr == "image-not-found"

    let uploadA = upload("collection", "#ff0000")
    let uploadB = upload("collection", "#0000ff")
    check uploadA.code == Http201
    check uploadB.code == Http201
    let a = parseJson(uploadA.body)
    let b = parseJson(uploadB.body)
    check a["id"].getStr == outputHash(client.getContent(base & a["url"].getStr))
    check a["id"].getStr.len == 64
    for c in a["id"].getStr:
      check c in {'0'..'9', 'a'..'f'}

    let collection = client.get(base & "/images/collection/meta/")
    check collection.code == Http200
    check parseJson(collection.body).kind == JArray
    check parseJson(collection.body).len == 2
    check parseJson(collection.body)[0] == b
    check parseJson(collection.body)[1] == a
    for path in ["/images/collection/meta/0", "/images/collection/meta/0/"]:
      let defaultOnly = client.get(base & path)
      check defaultOnly.code == Http200
      check defaultOnly.headers["Content-Type"] == "application/json"
      check defaultOnly.headers["Cache-Control"] == "no-store"
      check parseJson(defaultOnly.body) == b

    for malformed in ["not-an-image-id", repeat('A', 64)]:
      let malformedId = client.request(base & "/images/collection/" & malformed,
          httpMethod = HttpDelete)
      check malformedId.code == Http400
      check parseJson(malformedId.body)["code"].getStr == "invalid-image-id"
      check not parseJson(malformedId.body).hasKey("errors")
      check not parseJson(malformedId.body).hasKey("field")
    let invalidRecipeDelete = client.request(
        base & "/images/invalid..id/" & a["id"].getStr, httpMethod = HttpDelete)
    check invalidRecipeDelete.code == Http404
    check parseJson(invalidRecipeDelete.body)["code"].getStr == "image-not-found"
    let crossRecipe = client.request(base & "/images/other/" & a["id"].getStr,
        httpMethod = HttpDelete)
    check crossRecipe.code == Http404
    check parseJson(client.getContent(base & "/images/collection/meta"))[0] == b
    let opaqueRecipe = "recipe #?+%:ümlaut"
    let opaqueUpload = upload(encodeUrl(opaqueRecipe, usePlus = false), "#808080")
    check opaqueUpload.code == Http201
    let opaquePath = encodeUrl(opaqueRecipe, usePlus = false)
    let opaqueMetadata = client.getContent(
        base & "/images/" & opaquePath & "/meta/0")
    check parseJson(opaqueMetadata)["recipeId"].getStr == opaqueRecipe

    let removedB = client.request(base & "/images/collection/" & b["id"].getStr & "/",
        httpMethod = HttpDelete)
    check removedB.code == Http204
    check removedB.body.len == 0
    check client.get(base & b["url"].getStr).code == Http200
    check parseJson(client.getContent(base & "/images/collection/meta")) == %*[a]
    check parseJson(client.getContent(base & "/images/collection/meta/0")) == a

    let removedA = client.request(base & "/images/collection/" & a["id"].getStr,
        httpMethod = HttpDelete)
    check removedA.code == Http204
    check parseJson(client.getContent(base & "/images/collection/meta")) == newJArray()
    check client.get(base & "/images/collection/meta/0").code == Http404
    check client.request(base & "/images/collection/" & a["id"].getStr,
        httpMethod = HttpDelete).code == Http404

    let colors = [
      "#ff0000", "#0000ff", "#00ff00", "#ffff00", "#ff00ff",
      "#00ffff", "#ffffff", "#000000", "#808080", "#ffa500", "#800080",
    ]
    var capacityImages: seq[JsonNode]
    for color in colors[0 ..< 10]:
      let response = upload("capacity", color)
      check response.code == Http201
      capacityImages.add(parseJson(response.body))
    let fullCollection = client.getContent(base & "/images/capacity/meta")
    check parseJson(fullCollection).len == 10
    let duplicateAtCapacity = upload("capacity", colors[0])
    check duplicateAtCapacity.code == Http201
    let afterDuplicate = parseJson(client.getContent(base & "/images/capacity/meta"))
    check afterDuplicate.len == 10
    check afterDuplicate[0]["id"] == capacityImages[0]["id"]
    for i in 0 ..< afterDuplicate.len:
      for j in i + 1 ..< afterDuplicate.len:
        check afterDuplicate[i]["id"] != afterDuplicate[j]["id"]

    var fileCountBeforeOverflow = 0
    for _, _ in walkDir(ImageStorage(root: root).publicFolder):
      inc fileCountBeforeOverflow
    let overflow = upload("capacity", colors[10])
    check overflow.code == Http409
    check overflow.headers["Content-Type"] == "application/problem+json"
    check overflow.headers["Cache-Control"] == "no-store"
    let problem = parseJson(overflow.body)
    check problem["code"].getStr == "image-limit-reached"
    check problem["detail"].getStr.contains("10")
    check parseJson(client.getContent(base & "/images/capacity/meta")) == afterDuplicate
    check parseJson(client.getContent(base & "/images/capacity/meta/0")) ==
        afterDuplicate[0]
    var fileCountAfterOverflow = 0
    for _, _ in walkDir(ImageStorage(root: root).publicFolder):
      inc fileCountAfterOverflow
    check fileCountAfterOverflow == fileCountBeforeOverflow

  test "reorder route persists complete order and rejects stale or invalid membership":
    if dirExists(root):
      removeDir(root)
    var server = startServer()
    var client = newHttpClient(timeout = 5000)
    defer:
      client.close()
      server.stopServer()
      if dirExists(root):
        removeDir(root)

    proc imageBytes(color: string): string =
      let image = newImage(70, 40)
      image.fill(parseHtmlColor(color))
      image.encodeImage(PngFormat)

    proc upload(recipeId, color: string): JsonNode =
      let response = client.request(base & "/images/" & recipeId,
          httpMethod = HttpPost, body = imageBytes(color),
          headers = newHttpHeaders({"Content-Type": "image/png"}))
      check response.code == Http201
      parseJson(response.body)

    proc reorder(recipeId: string, ids: JsonNode): Response =
      client.request(base & "/images/" & recipeId & "/order",
          httpMethod = HttpPut, body = $ids,
          headers = newHttpHeaders({"Content-Type": "application/json"}))

    let empty = reorder("empty", newJArray())
    check empty.code == Http200
    check parseJson(empty.body) == newJArray()

    let
      imageA = upload("reorder", "#ff0000")
      imageB = upload("reorder", "#0000ff")
      imageC = upload("other-recipe", "#00ff00")
      store = ImageStorage(root: root)
      filesBefore = toSeq(walkDir(store.publicFolder))
          .mapIt((extractFilename(it.path), readFile(it.path)))
    let currentOrder = %*[imageB["id"], imageA["id"]]
    let savedManifest = readFile(store.manifestPath("reorder"))
    for (invalid, pointer) in [
        (%*{}, ""),
        (newJArray(), ""),
        (%*[imageB["id"]], ""),
        (%*[%1, imageA["id"]], "/0"),
        (%*[imageB["id"], %1], "/1"),
        (%*[imageB["id"], imageB["id"]], "/1"),
        (%*[%("f".repeat(64)), imageA["id"]], "/0"),
        (%*[imageB["id"], %("f".repeat(64))], "/1"),
        (%*[imageB["id"], imageC["id"]], "/1"),
    ]:
      let rejected = reorder("reorder", invalid)
      check rejected.code == Http400
      check rejected.headers["Content-Type"] == "application/problem+json"
      check rejected.headers["Cache-Control"] == "no-store"
      let problem = parseJson(rejected.body)
      check problem["status"].getInt == 400
      check problem["code"].getStr == "invalid-image-order"
      check problem["errors"][0]["pointer"].getStr == pointer
      check problem["errors"][0]["detail"] == problem["detail"]
      check not problem.hasKey("field")
      check readFile(store.manifestPath("reorder")) == savedManifest

    let changedOrder = %*[imageA["id"], imageB["id"]]
    let success = reorder("reorder", changedOrder)
    check success.code == Http200
    check success.headers["Content-Type"] == "application/json"
    check success.headers["Cache-Control"] == "no-store"
    check parseJson(success.body) == %*[imageA, imageB]
    check parseJson(client.getContent(base & "/images/reorder/meta/0")) == imageA
    check toSeq(walkDir(store.publicFolder))
        .mapIt((extractFilename(it.path), readFile(it.path))) == filesBefore

    let noOpManifest = readFile(store.manifestPath("reorder"))
    check parseJson(reorder("reorder", changedOrder).body) == %*[imageA, imageB]
    check readFile(store.manifestPath("reorder")) == noOpManifest
    let laterOrder = reorder("reorder", currentOrder)
    check laterOrder.code == Http200
    check parseJson(laterOrder.body) == %*[imageB, imageA]
    check parseJson(client.getContent(base & "/images/reorder/meta/0")) == imageB
    server.stopServer()
    server = startServer()
    client.close()
    client = newHttpClient(timeout = 5000)
    check parseJson(client.getContent(base & "/images/reorder/meta")) ==
        %*[imageB, imageA]
    let staleOrder = currentOrder
    let imageD = upload("reorder", "#ffff00")
    let manifestAfterAdd = readFile(store.manifestPath("reorder"))
    let staleAfterAdd = reorder("reorder", staleOrder)
    check staleAfterAdd.code == Http400
    let orderProblem = parseJson(staleAfterAdd.body)
    check orderProblem["code"].getStr == "invalid-image-order"
    check orderProblem["errors"][0]["pointer"].getStr == ""
    check orderProblem["errors"][0]["detail"] == orderProblem["detail"]
    check not orderProblem.hasKey("field")
    check readFile(store.manifestPath("reorder")) == manifestAfterAdd

    let removed = client.request(base & "/images/reorder/" & imageD["id"].getStr,
        httpMethod = HttpDelete)
    check removed.code == Http204
    let manifestAfterDelete = readFile(store.manifestPath("reorder"))
    let staleAfterDelete = reorder("reorder", %*[imageA["id"], imageD["id"],
        imageB["id"]])
    check staleAfterDelete.code == Http400
    check readFile(store.manifestPath("reorder")) == manifestAfterDelete

    let invalidJson = client.request(base & "/images/reorder/order",
        httpMethod = HttpPut, body = "{",
        headers = newHttpHeaders({"Content-Type": "application/json"}))
    check invalidJson.code == Http400
    check parseJson(invalidJson.body)["code"].getStr == "invalid-input"
