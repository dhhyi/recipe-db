const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("c.zig").c;
const Config = @import("config.zig").Config;
const Response = @import("http.zig").Response;
const http = @import("http.zig").http;
const natsCheck = @import("bus.zig").natsCheck;
const json = @import("json.zig");
const Value = json.Value;
const parse = json.parse;
const encode = json.encode;
const object = json.object;
const str = json.str;
const get = json.get;
const text = json.text;
const array = json.array;
const operations = @import("operations.zig");

pub const collection = "/collections/recipes";

fn fieldPresent(schema: Value, name: []const u8, field_type: []const u8, facet: bool) !bool {
    for (try array(try get(schema, "fields"))) |field| {
        if (!std.mem.eql(u8, try text(try get(field, "name")), name)) continue;
        if (!std.mem.eql(u8, try text(try get(field, "type")), field_type) or
            try get(field, "facet") != .bool or (try get(field, "facet")).bool != facet or
            try get(field, "optional") != .bool or !(try get(field, "optional")).bool)
            return error.TypesenseSchema;
        return true;
    }
    return false;
}

fn tagFieldPresent(schema: Value, name: []const u8, facet: bool) !bool {
    return fieldPresent(schema, name, "string[]", facet);
}

fn tagSchemaPresent(schema: Value) !bool {
    const ids = try tagFieldPresent(schema, "tag_ids", true);
    const names = try tagFieldPresent(schema, "tag_names", false);
    return ids and names;
}

fn recipeSchemaPresent(schema: Value) !bool {
    const tags = try tagSchemaPresent(schema);
    const thumbnail = try fieldPresent(schema, "thumbnail_url", "string", false);
    const image_complete = try fieldPresent(schema, "image_projection_complete", "bool", false);
    const image_pending = try fieldPresent(schema, "image_reconcile_pending", "bool", false);
    return tags and thumbnail and image_complete and image_pending;
}

const OptionalSource = enum { rating, image, inspirations, tags };
const GraphqlResponse = struct {
    data: Value,
    failed: std.EnumSet(OptionalSource) = std.EnumSet(OptionalSource).initEmpty(),
};

fn graphqlResponse(root: Value, allow_optional_errors: bool) !GraphqlResponse {
    if (root != .object) return error.InvalidDependencyResponse;
    var result = GraphqlResponse{ .data = try get(root, "data") };
    if (root.object.get("errors")) |errors| {
        for (try array(errors)) |err| {
            if (!allow_optional_errors) return error.GraphqlError;
            _ = try text(try get(err, "message"));
            const path = try array(try get(err, "path"));
            if (path.len < 2 or !std.mem.eql(u8, try text(path[0]), "recipe")) return error.GraphqlError;
            const source = std.meta.stringToEnum(OptionalSource, try text(path[1])) orelse return error.GraphqlError;
            const extensions = try get(err, "extensions");
            if (!std.mem.eql(u8, try text(try get(extensions, "code")), "service-unavailable") or
                try get(extensions, "status") != .integer or (try get(extensions, "status")).integer != 503 or
                !std.mem.eql(u8, try text(try get(extensions, "service")), serviceName(source)))
                return error.GraphqlError;
            for (path[2..]) |segment| switch (segment) {
                .string => {},
                .integer => |index| if (index < 0) return error.InvalidDependencyResponse,
                else => return error.InvalidDependencyResponse,
            };
            result.failed.insert(source);
        }
    }
    // Only an error-free null recipe confirms deletion.
    if (result.failed.count() != 0 and try get(result.data, "recipe") == .null) return error.GraphqlError;
    return result;
}

fn serviceName(source: OptionalSource) []const u8 {
    return switch (source) {
        .rating => "ratings",
        .image => "images",
        .inspirations => "inspirations",
        .tags => "tags",
    };
}

pub const Index = struct {
    cfg: Config,
    message: ?*c.natsMsg = null,
    checkpoint: u64 = 0,
    last_image_degraded: bool = false,

    pub fn saveCheckpoint(self: *Index, sequence: u64) !void {
        // O_PATH directory descriptors cannot be fsynced on Linux.
        var dir = try std.fs.openDirAbsolute(self.cfg.state_dir, .{ .iterate = true });
        defer dir.close();
        var file = try dir.createFile("checkpoint.tmp", .{ .mode = 0o600 });
        defer file.close();
        var buffer: [32]u8 = undefined;
        try file.writeAll(try std.fmt.bufPrint(&buffer, "{d}\n", .{sequence}));
        try file.sync();
        try dir.rename("checkpoint.tmp", "checkpoint");
        if (c.fsync(dir.fd) != 0) return error.CheckpointSyncFailed;
        self.checkpoint = sequence;
    }

    pub fn progress(self: *Index) !void {
        if (self.message) |m| try natsCheck(c.natsMsg_InProgress(m, null));
    }
    pub fn typesense(self: *Index, a: Allocator, method: [:0]const u8, path: []const u8, body: ?[]const u8) !Response {
        try self.progress();
        return http(a, method, try std.mem.concat(a, u8, &.{ self.cfg.typesense, path }), body, self.cfg.key);
    }
    fn gql(self: *Index, a: Allocator, query: []const u8, variables: Value, allow_optional_errors: bool) !GraphqlResponse {
        try self.progress();
        const response = try http(a, "POST", self.cfg.graphql, try encode(a, .{ .query = query, .variables = variables }), null);
        if (response.status != 200) return error.GraphqlUnavailable;
        return graphqlResponse(try parse(a, response.body), allow_optional_errors);
    }
    fn schema(self: *Index, a: Allocator) !void {
        const existing = try self.typesense(a, "GET", collection, null);
        if (existing.status == 200) {
            const current = try parse(a, existing.body);
            const ids = try tagFieldPresent(current, "tag_ids", true);
            const names = try tagFieldPresent(current, "tag_names", false);
            const thumbnail = try fieldPresent(current, "thumbnail_url", "string", false);
            const image_complete = try fieldPresent(current, "image_projection_complete", "bool", false);
            const image_pending = try fieldPresent(current, "image_reconcile_pending", "bool", false);
            if (ids and names and thumbnail and image_complete and image_pending) return;
            var fields = std.ArrayList(Value).init(a);
            if (!ids) try fields.append(try parse(a, "{\"name\":\"tag_ids\",\"type\":\"string[]\",\"optional\":true,\"facet\":true}"));
            if (!names) try fields.append(try parse(a, "{\"name\":\"tag_names\",\"type\":\"string[]\",\"optional\":true,\"facet\":false,\"locale\":\"de\"}"));
            if (!thumbnail) try fields.append(try parse(a, "{\"name\":\"thumbnail_url\",\"type\":\"string\",\"optional\":true,\"facet\":false}"));
            if (!image_complete) try fields.append(try parse(a, "{\"name\":\"image_projection_complete\",\"type\":\"bool\",\"optional\":true,\"facet\":false}"));
            if (!image_pending) try fields.append(try parse(a, "{\"name\":\"image_reconcile_pending\",\"type\":\"bool\",\"optional\":true,\"facet\":false}"));
            const migrated = try self.typesense(a, "PATCH", collection, try encode(a, .{ .fields = fields.items }));
            if (migrated.status != 200) return error.TypesenseSchema;
            // Confirm the deployed schema, not merely acceptance of the update.
            const updated = try self.typesense(a, "GET", collection, null);
            if (updated.status != 200 or !try recipeSchemaPresent(try parse(a, updated.body))) return error.TypesenseSchema;
            return;
        }
        if (existing.status != 404) return error.TypesenseUnavailable;
        const response = try self.typesense(a, "POST", "/collections", @embedFile("schema.json"));
        if (response.status != 201) return error.TypesenseSchema;
    }
    fn previous(self: *Index, a: Allocator, id: []const u8) !?Value {
        const response = try self.typesense(a, "GET", try docPath(a, id), null);
        if (response.status == 404) return null;
        if (response.status != 200) return error.TypesenseUnavailable;
        return try parse(a, response.body);
    }
    fn remove(self: *Index, a: Allocator, id: []const u8) !void {
        const response = try self.typesense(a, "DELETE", try docPath(a, id), null);
        if (response.status != 200 and response.status != 404) return error.TypesenseUnavailable;
    }
    pub fn reload(self: *Index, a: Allocator, id: []const u8) !bool {
        self.last_image_degraded = false;
        var vars = object(a);
        try vars.object.put("id", str(id));
        const response = try self.gql(a, operations.IndexRecipe, vars, true);
        const recipe = try get(response.data, "recipe");
        if (recipe == .null) {
            try self.remove(a, id);
            return false;
        }
        const old = try self.previous(a, id);
        var doc = try recipeDocument(a, recipe, response.failed, old, id);
        try doc.object.put("image_reconcile_pending", .{ .bool = response.failed.contains(.image) });
        // POST upsert replaces the whole document, unlike PATCH which retains omitted fields.
        const written = try self.typesense(a, "POST", collection ++ "/documents?action=upsert", try encode(a, doc));
        if (written.status != 200 and written.status != 201) return error.TypesenseWriteFailed;
        self.last_image_degraded = response.failed.contains(.image);
        return true;
    }
    pub fn reconcileImage(self: *Index, a: Allocator, page: *u64) !bool {
        const path = try std.fmt.allocPrint(a, collection ++ "/documents/search?q=%2A&query_by=name&filter_by=image_reconcile_pending%3A%3Dtrue&sort_by=recipe_id_sort%3Aasc&per_page=1&page={d}&include_fields=id&highlight_fields=none", .{page.*});
        const response = try self.typesense(a, "GET", path, null);
        if (response.status != 200) return error.TypesenseUnavailable;
        const pending = try pendingImageHit(try parse(a, response.body), page.*);
        const id = pending.id orelse {
            page.* = 1;
            return false;
        };
        const cleared = if (self.reload(a, id)) |_| !self.last_image_degraded else |err| failed: {
            std.log.warn("image reconciliation for recipe {s} failed: {s}", .{ id, @errorName(err) });
            break :failed false;
        };
        return advanceImagePage(page, pending.found, cleared);
    }
    pub fn rebuild(self: *Index, a: Allocator) !void {
        try self.schema(a);
        const response = try self.gql(a, operations.RecipeIds, object(a), false);
        const recipes = try array(try get(response.data, "recipes"));
        var ids = std.StringHashMap(void).init(a);
        for (recipes) |recipe| {
            const id = try text(try get(recipe, "id"));
            try ids.put(id, {});
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            _ = try self.reload(arena.allocator(), id);
        }
        const exported = try self.typesense(a, "GET", collection ++ "/documents/export", null);
        if (exported.status != 200) return error.TypesenseUnavailable;
        var lines = std.mem.tokenizeScalar(u8, exported.body, '\n');
        while (lines.next()) |line| {
            const id = try text(try get(try parse(a, line), "id"));
            if (!ids.contains(id)) {
                // Recheck the source rather than treating an old list snapshot as proof of deletion.
                _ = try self.reload(a, id);
            }
        }
    }
};

fn pendingImageHit(root: Value, page: u64) !struct { id: ?[]const u8, found: u64 } {
    const cutoff = try get(root, "search_cutoff");
    if (cutoff != .bool or cutoff.bool) return error.InvalidDependencyResponse;
    const count = try get(root, "found");
    if (count != .integer or count.integer < 0) return error.InvalidDependencyResponse;
    const found: u64 = @intCast(count.integer);
    const hits = try array(try get(root, "hits"));
    if (hits.len > 1 or page == 0) return error.InvalidDependencyResponse;
    if (hits.len == 0) {
        if (page <= found) return error.InvalidDependencyResponse;
        return .{ .id = null, .found = found };
    }
    if (page > found) return error.InvalidDependencyResponse;
    const id = try text(try get(try get(hits[0], "document"), "id"));
    if (id.len == 0) return error.InvalidDependencyResponse;
    return .{ .id = id, .found = found };
}

test "image reconciliation rejects incomplete or malformed search results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "{\"found\":1,\"hits\":[{\"document\":{\"id\":\"a\"}}]}",
        "{\"found\":1,\"search_cutoff\":true,\"hits\":[{\"document\":{\"id\":\"a\"}}]}",
        "{\"found\":1,\"search_cutoff\":false}",
        "{\"found\":1,\"search_cutoff\":false,\"hits\":[]}",
        "{\"found\":1,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"\"}}]}",
        "{\"found\":0,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"a\"}}]}",
    }) |response| try std.testing.expectError(error.InvalidDependencyResponse, pendingImageHit(try parse(a, response), 1));
    try std.testing.expect((try pendingImageHit(try parse(a, "{\"found\":0,\"search_cutoff\":false,\"hits\":[]}"), 1)).id == null);
    try std.testing.expect((try pendingImageHit(try parse(a, "{\"found\":1,\"search_cutoff\":false,\"hits\":[]}"), 2)).id == null);
}

fn advanceImagePage(page: *u64, found: u64, cleared: bool) bool {
    if (!cleared) page.* += 1;
    const end = if (cleared) found - 1 else found;
    if (page.* > end) {
        page.* = 1;
        return false;
    }
    return true;
}

test "image reconciliation rotates past failures and handles shrinking results" {
    var page: u64 = 1;
    try std.testing.expect(advanceImagePage(&page, 3, false));
    try std.testing.expectEqual(@as(u64, 2), page);
    try std.testing.expect(advanceImagePage(&page, 3, true));
    try std.testing.expectEqual(@as(u64, 2), page);
    try std.testing.expect(!advanceImagePage(&page, 2, false));
    try std.testing.expectEqual(@as(u64, 1), page);
    try std.testing.expect(!advanceImagePage(&page, 1, true));
}

fn recipeDocument(a: Allocator, recipe: Value, failed: std.EnumSet(OptionalSource), old: ?Value, id: []const u8) !Value {
    if (!std.mem.eql(u8, try text(try get(recipe, "id")), id)) return error.InvalidDependencyResponse;
    var doc = object(a);
    try doc.object.put("id", str(id));
    try doc.object.put("recipe_id_sort", str(id));
    const name = try text(try get(recipe, "name"));
    try doc.object.put("name", str(name));
    try doc.object.put("name_sort", str(try @import("name_sort.zig").key(a, name)));
    inline for (.{ .{ "createdAt", "created_at" }, .{ "updatedAt", "updated_at" } }) |fields| {
        const value = sourceTimestamp(recipe, fields[0]) catch |err| {
            std.log.warn("recipe {s}: invalid required metadata {s}: {s}", .{ id, fields[0], @errorName(err) });
            return err;
        };
        try doc.object.put(fields[1], .{ .integer = value });
    }
    const method = try get(recipe, "method");
    if (method != .null) try doc.object.put("method", str(try text(method)));
    var ingredients = std.ArrayList(Value).init(a);
    var units = std.ArrayList(Value).init(a);
    const items = try get(recipe, "ingredients");
    if (items != .null) for (try array(items)) |ingredient| {
        try ingredients.append(str(try text(try get(ingredient, "name"))));
        const unit = try get(ingredient, "unit");
        if (unit != .null) try units.append(str(try text(unit)));
    };
    try doc.object.put("ingredients", .{ .array = ingredients });
    try doc.object.put("ingredient_units", .{ .array = units });
    try optional(a, &doc, old, recipe, failed, .rating, &.{ "rating_average", "rating_count" });
    try optional(a, &doc, old, recipe, failed, .image, &.{ "has_image", "thumbnail_url", "image_projection_complete" });
    try optional(a, &doc, old, recipe, failed, .inspirations, &.{"inspiration_urls"});
    try optional(a, &doc, old, recipe, failed, .tags, &.{ "tag_ids", "tag_names" });
    return doc;
}

fn optional(a: Allocator, doc: *Value, old: ?Value, recipe: Value, failed: std.EnumSet(OptionalSource), source: OptionalSource, names: []const []const u8) !void {
    if (failed.contains(source)) {
        std.log.warn("optional source {s} unavailable (GraphQL error)", .{@tagName(source)});
        return preserveSource(doc, old, source, names);
    }
    const value = try get(recipe, @tagName(source));
    if (value == .null and source != .image) {
        std.log.warn("optional source {s} unavailable (GraphQL null)", .{@tagName(source)});
        return preserveSource(doc, old, source, names);
    }
    switch (source) {
        .tags => {
            var ids = std.ArrayList(Value).init(a);
            var tag_names = std.ArrayList(Value).init(a);
            var seen = std.StringHashMap(void).init(a);
            for (try array(value)) |tag| {
                const id = try text(try get(tag, "id"));
                const name = try text(try get(tag, "name"));
                if (id.len == 0) return error.InvalidDependencyResponse;
                if ((try seen.getOrPut(id)).found_existing) continue;
                try ids.append(str(id));
                try tag_names.append(str(name));
            }
            try doc.object.put("tag_ids", .{ .array = ids });
            try doc.object.put("tag_names", .{ .array = tag_names });
        },
        .image => {
            if (value != .null and value != .object) return error.InvalidDependencyResponse;
            try doc.object.put("has_image", .{ .bool = value != .null });
            try doc.object.put("image_projection_complete", .{ .bool = true });
            if (value != .null) try doc.object.put("thumbnail_url", str(try text(try get(value, "thumbUrl"))));
        },
        .inspirations => {
            var urls = std.ArrayList(Value).init(a);
            for (try array(value)) |link| try urls.append(str(try text(try get(link, "url"))));
            try doc.object.put("inspiration_urls", .{ .array = urls });
        },
        .rating => {
            for ([_][]const u8{ "average", "count" }, names) |field, name| {
                const v = try get(value, field);
                try doc.object.put(name, if (v == .null) .{ .integer = 0 } else v);
            }
        },
    }
}

fn preserveSource(doc: *Value, old: ?Value, source: OptionalSource, names: []const []const u8) !void {
    if (source == .image) {
        const previous = old orelse return error.OptionalSourceUnavailableWithoutPreviousDocument;
        const has_image = get(previous, "has_image") catch return error.OptionalSourceUnavailableWithoutPreviousDocument;
        if (has_image != .bool) return error.InvalidDependencyResponse;
        if (has_image.bool) {
            const thumbnail = get(previous, "thumbnail_url") catch return error.OptionalSourceUnavailableWithoutPreviousDocument;
            _ = try text(thumbnail);
        } else {
            if (previous.object.contains("thumbnail_url")) return error.InvalidDependencyResponse;
            const complete = get(previous, "image_projection_complete") catch return error.OptionalSourceUnavailableWithoutPreviousDocument;
            if (complete != .bool or !complete.bool) return error.OptionalSourceUnavailableWithoutPreviousDocument;
        }
    }
    if (source == .tags) {
        const previous = old orelse return error.OptionalSourceUnavailableWithoutPreviousDocument;
        const ids = get(previous, "tag_ids") catch return error.OptionalSourceUnavailableWithoutPreviousDocument;
        for (try array(ids)) |id| {
            if ((try text(id)).len == 0) return error.InvalidDependencyResponse;
        }
        const tag_names = get(previous, "tag_names") catch return error.OptionalSourceUnavailableWithoutPreviousDocument;
        const values = try array(tag_names);
        if (values.len != (try array(ids)).len) return error.InvalidDependencyResponse;
        for (values) |name| _ = try text(name);
    }
    try preserve(doc, old, names);
}

fn preserve(doc: *Value, old: ?Value, names: []const []const u8) !void {
    const previous = old orelse return error.OptionalSourceUnavailableWithoutPreviousDocument;
    if (previous != .object) return error.InvalidDependencyResponse;
    for (names) |name| if (previous.object.get(name)) |v| {
        try doc.object.put(name, v);
    };
}

fn sourceTimestamp(recipe: Value, field: []const u8) !i64 {
    return @import("timestamp.zig").microseconds(try text(try get(recipe, field)));
}

test "required source metadata is copied and name key is derived" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const failed = std.EnumSet(OptionalSource).initEmpty();
    var recipe = try parse(a, recipeFixture);
    const doc = try recipeDocument(a, recipe, failed, null, "r1");
    try std.testing.expectEqualStrings("updated", try text(try get(doc, "name_sort")));
    try std.testing.expectEqualStrings("Updated", try text(try get(doc, "name")));
    try std.testing.expectEqualStrings("r1", try text(try get(doc, "recipe_id_sort")));
    try std.testing.expectEqual(@as(i64, 1791464400123456), (try get(doc, "created_at")).integer);
    try std.testing.expectEqual(try sourceTimestamp(recipe, "updatedAt"), (try get(doc, "updated_at")).integer);
    for ([_][]const u8{ "createdAt", "updatedAt", "name" }) |field| {
        const original = try get(recipe, field);
        _ = recipe.object.swapRemove(field);
        try std.testing.expectError(error.InvalidDependencyResponse, recipeDocument(a, recipe, failed, doc, "r1"));
        try recipe.object.put(field, .null);
        try std.testing.expectError(error.InvalidDependencyResponse, recipeDocument(a, recipe, failed, doc, "r1"));
        try recipe.object.put(field, original);
    }
    try recipe.object.put("createdAt", str("not a timestamp"));
    try std.testing.expectError(error.InvalidTimestamp, recipeDocument(a, recipe, failed, doc, "r1"));
}

test "unrated values become sortable zeros and optional reloads preserve source dates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recipe = try parse(a, recipeFixture);
    try recipe.object.put("rating", try parse(a, "{\"average\":null,\"count\":0}"));
    const doc = try recipeDocument(a, recipe, std.EnumSet(OptionalSource).initEmpty(), null, "r1");
    try std.testing.expectEqual(@as(i64, 0), (try get(doc, "rating_average")).integer);
    try std.testing.expectEqual(@as(i64, 0), (try get(doc, "rating_count")).integer);
    try recipe.object.put("rating", .null);
    const reloaded = try recipeDocument(a, recipe, std.EnumSet(OptionalSource).initEmpty(), doc, "r1");
    for ([_][]const u8{ "created_at", "updated_at", "rating_average", "rating_count" }) |field| {
        try std.testing.expectEqual((try get(doc, field)).integer, (try get(reloaded, field)).integer);
    }
}

test "tag IDs and names are unique, empty success clears, and errors or null require recoverable tag data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recipe = try parse(a, recipeFixture);
    const old = try parse(a, previousFixture);
    var failed = std.EnumSet(OptionalSource).initEmpty();
    try recipe.object.put("tags", try parse(a, "[{\"id\":\"tag-b\",\"name\":\"Beta\"},{\"id\":\"tag-a\",\"name\":\"Alpha\"},{\"id\":\"tag-b\",\"name\":\"Beta\"}]"));
    const fresh = try recipeDocument(a, recipe, failed, null, "r1");
    const ids = try array(try get(fresh, "tag_ids"));
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    try std.testing.expectEqualStrings("tag-b", try text(ids[0]));
    try std.testing.expectEqualStrings("tag-a", try text(ids[1]));
    const tag_names = try array(try get(fresh, "tag_names"));
    try std.testing.expectEqual(@as(usize, 2), tag_names.len);
    try std.testing.expectEqualStrings("Beta", try text(tag_names[0]));
    try std.testing.expectEqualStrings("Alpha", try text(tag_names[1]));
    const cleared = try recipeDocument(a, try parse(a, recipeFixture), failed, old, "r1");
    try std.testing.expectEqual(@as(usize, 0), (try array(try get(cleared, "tag_ids"))).len);
    try std.testing.expectEqual(@as(usize, 0), (try array(try get(cleared, "tag_names"))).len);
    try recipe.object.put("tags", .null);
    for (0..2) |step| {
        if (step == 1) {
            const response = try graphqlResponse(try parse(a,
                \\{"data":{"recipe":{}},"errors":[{"message":"offline","path":["recipe","tags",0,"id"],"extensions":{"code":"service-unavailable","status":503,"service":"tags"}}]}
            ), true);
            failed = response.failed;
            _ = recipe.object.swapRemove("tags");
        }
        const preserved = try recipeDocument(a, recipe, failed, old, "r1");
        try std.testing.expectEqualStrings("old-tag", try text((try array(try get(preserved, "tag_ids")))[0]));
        try std.testing.expectEqualStrings("Old tag", try text((try array(try get(preserved, "tag_names")))[0]));
        try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, null, "r1"));
        var legacy = try parse(a, previousFixture);
        _ = legacy.object.swapRemove("tag_ids");
        try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, legacy, "r1"));
        legacy = try parse(a, previousFixture);
        _ = legacy.object.swapRemove("tag_names");
        try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, legacy, "r1"));
        const known_empty = try recipeDocument(a, recipe, failed, cleared, "r1");
        try std.testing.expectEqual(@as(usize, 0), (try array(try get(known_empty, "tag_ids"))).len);
        try std.testing.expectEqual(@as(usize, 0), (try array(try get(known_empty, "tag_names"))).len);
    }
}

test "image projection follows the default and preserves only known images during outages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var recipe = try parse(a, recipeFixture);
    const healthy = std.EnumSet(OptionalSource).initEmpty();
    const absent = try recipeDocument(a, recipe, healthy, null, "r1");
    try recipe.object.put("image", try parse(a, "{\"thumbUrl\":\"/first\"}"));
    const added = try recipeDocument(a, recipe, healthy, absent, "r1");
    try std.testing.expect((try get(added, "has_image")).bool);
    try std.testing.expectEqualStrings("/first", try text(try get(added, "thumbnail_url")));
    try recipe.object.put("image", try parse(a, "{\"thumbUrl\":\"/second\"}"));
    const reordered = try recipeDocument(a, recipe, healthy, added, "r1");
    try std.testing.expectEqualStrings("/second", try text(try get(reordered, "thumbnail_url")));
    var failed = healthy;
    failed.insert(.image);
    const preserved = try recipeDocument(a, recipe, failed, reordered, "r1");
    try std.testing.expectEqualStrings("/second", try text(try get(preserved, "thumbnail_url")));
    const preserved_absence = try recipeDocument(a, recipe, failed, absent, "r1");
    try std.testing.expect(!(try get(preserved_absence, "has_image")).bool);
    try std.testing.expect(!preserved_absence.object.contains("thumbnail_url"));
    var legacy = try parse(a, previousFixture);
    _ = legacy.object.swapRemove("thumbnail_url");
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, legacy, "r1"));
    try legacy.object.put("has_image", .{ .bool = false });
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, legacy, "r1"));
    _ = legacy.object.swapRemove("has_image");
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, legacy, "r1"));
    try recipe.object.put("image", .null);
    const deleted = try recipeDocument(a, recipe, healthy, reordered, "r1");
    try std.testing.expect(!(try get(deleted, "has_image")).bool);
    try std.testing.expect(!deleted.object.contains("thumbnail_url"));
}

test "tag schema reconciliation requires an optional faceted string array" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try tagSchemaPresent(try parse(a, @embedFile("schema.json"))));
    try std.testing.expect(try recipeSchemaPresent(try parse(a, @embedFile("schema.json"))));
    try std.testing.expect(!try tagSchemaPresent(try parse(a, "{\"fields\":[]}")));
    for ([_][]const u8{
        \\{"name":"tag_ids","type":"string","optional":true,"facet":true}
        ,
        \\{"name":"tag_ids","type":"string[]","optional":false,"facet":true}
        ,
        \\{"name":"tag_ids","type":"string[]","optional":true,"facet":false}
        ,
    }) |field| {
        try std.testing.expectError(error.TypesenseSchema, tagSchemaPresent(try parse(a, try std.fmt.allocPrint(a, "{{\"fields\":[{s}]}}", .{field}))));
    }
}
pub fn escape(a: Allocator, value: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).init(a);
    for (value) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-_.~", ch) != null) {
            try out.append(ch);
        } else try out.writer().print("%{X:0>2}", .{ch});
    }
    return out.items;
}
fn docPath(a: Allocator, id: []const u8) ![]const u8 {
    return std.mem.concat(a, u8, &.{ collection, "/documents/", try escape(a, id) });
}

const recipeFixture =
    \\{"id":"r1","name":"Updated","createdAt":"2026-10-08T13:00:00.123456Z",
    \\"updatedAt":"2026-10-09T14:00:00.654321Z","method":null,"ingredients":[],
    \\"rating":{"average":5,"count":2},"image":null,"inspirations":[],"tags":[]}
;
const previousFixture =
    \\{"id":"r1","name":"Old","method":"Old method","rating_average":3,"rating_count":1,
    \\"has_image":true,"thumbnail_url":"/old-thumb","inspiration_urls":["https://old.example"],"tag_ids":["old-tag"],"tag_names":["Old tag"]}
;

test "mixed GraphQL success updates healthy sources and preserves only failed sources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try parse(a, previousFixture);
    for ([_][]const u8{
        \\["recipe","image"]
        ,
        \\["recipe","rating","average"]
        ,
        \\["recipe","inspirations",0,"url"]
        ,
    }, [_]OptionalSource{ .image, .rating, .inspirations }) |path, source| {
        const root = try parse(a, try std.fmt.allocPrint(a,
            \\{{"data":{{"recipe":{s}}},"errors":[{{"message":"source failed","path":{s},"extensions":{{"code":"service-unavailable","status":503,"service":"{s}"}}}}]}}
        , .{ recipeFixture, path, serviceName(source) }));
        const response = try graphqlResponse(root, true);
        var recipe = try get(response.data, "recipe");
        // async-graphql can omit failed fields instead of serializing them as null.
        _ = recipe.object.swapRemove(@tagName(source));
        const doc = try recipeDocument(a, recipe, response.failed, old, "r1");
        try std.testing.expectEqualStrings("Updated", try text(try get(doc, "name")));
        try std.testing.expect(!doc.object.contains("method"));
        try std.testing.expectEqual(source == .image, (try get(doc, "has_image")).bool);
        try std.testing.expectEqual(@as(i64, if (source == .rating) 3 else 5), (try get(doc, "rating_average")).integer);
        try std.testing.expectEqual(@as(i64, if (source == .rating) 1 else 2), (try get(doc, "rating_count")).integer);
        const urls = try array(try get(doc, "inspiration_urls"));
        try std.testing.expectEqual(@as(usize, if (source == .inspirations) 1 else 0), urls.len);
        if (urls.len != 0) try std.testing.expectEqualStrings("https://old.example", try text(urls[0]));
        try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, response.failed, null, "r1"));
        try std.testing.expectError(error.GraphqlError, graphqlResponse(root, false));
    }
}

test "null optional sources preserve old values while confirmed absence clears them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old = try parse(a, previousFixture);
    var recipe = try parse(a, recipeFixture);
    try recipe.object.put("rating", .null);
    try recipe.object.put("inspirations", .null);
    const failed = std.EnumSet(OptionalSource).initEmpty();
    const doc = try recipeDocument(a, recipe, failed, old, "r1");
    try std.testing.expectEqual(@as(i64, 3), (try get(doc, "rating_average")).integer);
    try std.testing.expectEqual(@as(i64, 1), (try get(doc, "rating_count")).integer);
    try std.testing.expect(!(try get(doc, "has_image")).bool);
    try std.testing.expectEqualStrings("https://old.example", try text((try array(try get(doc, "inspiration_urls")))[0]));
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, recipeDocument(a, recipe, failed, null, "r1"));
    const fresh = try recipeDocument(a, try parse(a, recipeFixture), failed, null, "r1");
    try std.testing.expect(!(try get(fresh, "has_image")).bool);
    try std.testing.expectEqual(@as(usize, 0), (try array(try get(fresh, "inspiration_urls"))).len);
}

test "multiple optional errors preserve all affected sources without hiding core errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try parse(a,
        \\{"data":{"recipe":{"id":"r1","name":"Updated",
        \\"createdAt":"2026-10-08T13:00:00.123456Z","updatedAt":"2026-10-09T14:00:00.654321Z","method":null,"ingredients":[],"tags":[]}},
        \\"errors":[{"message":"offline","path":["recipe","image"],"extensions":{"code":"service-unavailable","status":503,"service":"images"}},
        \\{"message":"offline","path":["recipe","rating"],"extensions":{"code":"service-unavailable","status":503,"service":"ratings"}},
        \\{"message":"offline","path":["recipe","inspirations"],"extensions":{"code":"service-unavailable","status":503,"service":"inspirations"}}]}
    );
    const response = try graphqlResponse(root, true);
    const doc = try recipeDocument(a, try get(response.data, "recipe"), response.failed, try parse(a, previousFixture), "r1");
    try std.testing.expectEqualStrings("Updated", try text(try get(doc, "name")));
    try std.testing.expect((try get(doc, "has_image")).bool);
    try std.testing.expectEqual(@as(i64, 3), (try get(doc, "rating_average")).integer);
    try std.testing.expectEqual(@as(usize, 1), (try array(try get(doc, "inspiration_urls"))).len);
    try std.testing.expectError(error.InvalidDependencyResponse, recipeDocument(a, try get(response.data, "recipe"), response.failed, null, "wrong-id"));
    var mixed = root;
    var errors = try get(mixed, "errors");
    try errors.array.append(try parse(a,
        \\{"message":"core failed","path":["recipe","name"]}
    ));
    try mixed.object.put("errors", errors);
    try std.testing.expectError(error.GraphqlError, graphqlResponse(mixed, true));
}

test "only error-free null recipes confirm deletion and malformed errors fail closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deleted = try graphqlResponse(try parse(a,
        \\{"data":{"recipe":null},"errors":[]}
    ), true);
    try std.testing.expect(try get(deleted.data, "recipe") == .null);
    for ([_][]const u8{
        \\{"data":{"recipe":null},"errors":[{"message":"failed","path":["recipe","image"],"extensions":{"code":"service-unavailable","status":503,"service":"images"}}]}
        ,
        \\{"data":{"recipe":null},"errors":[{"message":"failed","path":["recipe"]}]}
        ,
        \\{"data":{},"errors":[{"message":"failed","path":["other","image"]}]}
        ,
        \\{"data":{},"errors":[{"message":"failed","path":["recipe","unknown"]}]}
        ,
    }) |bytes| {
        try std.testing.expectError(error.GraphqlError, graphqlResponse(try parse(a, bytes), true));
    }
    for ([_][]const u8{
        \\{"data":{},"errors":null}
        ,
        \\{"data":{},"errors":[{"message":"failed"}]}
        ,
        \\{"data":{},"errors":[{"message":"failed","path":["recipe","image",false]}]}
        ,
        \\{"data":{},"errors":[{"message":"failed","path":["recipe","inspirations",-1]}]}
        ,
        \\{"data":{},"errors":[{"path":["recipe","image"]}]}
        ,
    }) |bytes| {
        try std.testing.expectError(error.InvalidDependencyResponse, graphqlResponse(try parse(a, bytes), true));
    }
    try std.testing.expectError(error.GraphqlError, graphqlResponse(try parse(a,
        \\{"data":{"recipe":{}},"errors":[{"message":"failed","path":["recipe","image"],"extensions":{"code":"service-unavailable","status":503,"service":"ratings"}}]}
    ), true));
}

test "recoverable image outage preserves the thumbnail without blocking other reloads and deletion" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            for (0..16) |step| {
                var fds = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                const body = try (try request.reader()).readAllAlloc(a, 8192);
                switch (step) {
                    0, 9 => {
                        try std.testing.expectEqualStrings("/graphql", request.head.target);
                        try std.testing.expectEqual(.POST, request.head.method);
                        var headers = request.iterateHeaders();
                        while (headers.next()) |header| {
                            for ([_][]const u8{ "Authorization", "Cookie", "X-TYPESENSE-API-KEY", "X-Internal-Ingress-Token", "X-Auth-Request-Email" }) |name| {
                                try std.testing.expect(!std.ascii.eqlIgnoreCase(header.name, name));
                            }
                        }
                        const payload = try parse(a, body);
                        try std.testing.expectEqualStrings(operations.IndexRecipe, try text(try get(payload, "query")));
                        try std.testing.expectEqualStrings("r1", try text(try get(try get(payload, "variables"), "id")));
                        try request.respond(
                            \\{"data":{"recipe":{"id":"r1","name":"Updated",
                            \\"createdAt":"2026-10-08T13:00:00.123456Z","updatedAt":"2026-10-09T14:00:00.654321Z","method":null,"ingredients":[],
                            \\"rating":{"average":5,"count":2},"inspirations":[],"tags":[]}},
                            \\"errors":[{"message":"images unavailable","path":["recipe","image"],"extensions":{"code":"service-unavailable","status":503,"service":"images"}}]}
                        , .{ .keep_alive = false });
                    },
                    1, 10 => {
                        try std.testing.expectEqualStrings(collection ++ "/documents/r1", request.head.target);
                        try std.testing.expectEqual(.GET, request.head.method);
                        try request.respond(previousFixture, .{ .keep_alive = false });
                    },
                    2, 11 => {
                        try std.testing.expectEqualStrings(collection ++ "/documents?action=upsert", request.head.target);
                        try std.testing.expectEqual(.POST, request.head.method);
                        const doc = try parse(a, body);
                        try std.testing.expectEqualStrings("Updated", try text(try get(doc, "name")));
                        try std.testing.expectEqualStrings("updated", try text(try get(doc, "name_sort")));
                        try std.testing.expectEqualStrings("r1", try text(try get(doc, "recipe_id_sort")));
                        try std.testing.expectEqual(@as(i64, 1791464400123456), (try get(doc, "created_at")).integer);
                        try std.testing.expectEqual(try @import("timestamp.zig").microseconds("2026-10-09T14:00:00.654321Z"), (try get(doc, "updated_at")).integer);
                        try std.testing.expect((try get(doc, "has_image")).bool);
                        try std.testing.expectEqualStrings("/old-thumb", try text(try get(doc, "thumbnail_url")));
                        try std.testing.expect((try get(doc, "image_reconcile_pending")).bool);
                        try std.testing.expectEqual(@as(i64, 5), (try get(doc, "rating_average")).integer);
                        try std.testing.expectEqual(@as(usize, 0), (try array(try get(doc, "inspiration_urls"))).len);
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    3, 13 => {
                        try std.testing.expectEqualStrings("/graphql", request.head.target);
                        const payload = try parse(a, body);
                        const id = if (step == 3) "r2" else "r1";
                        try std.testing.expectEqualStrings(id, try text(try get(try get(payload, "variables"), "id")));
                        var recipe = try parse(a, recipeFixture);
                        try recipe.object.put("id", str(id));
                        try recipe.object.put("image", try parse(a, "{\"thumbUrl\":\"/recovered\"}"));
                        try request.respond(try encode(a, .{ .data = .{ .recipe = recipe } }), .{ .keep_alive = false });
                    },
                    4, 14 => {
                        try std.testing.expectEqualStrings(if (step == 4) collection ++ "/documents/r2" else collection ++ "/documents/r1", request.head.target);
                        try request.respond(previousFixture, .{ .keep_alive = false });
                    },
                    5, 15 => {
                        try std.testing.expectEqualStrings(collection ++ "/documents?action=upsert", request.head.target);
                        const doc = try parse(a, body);
                        try std.testing.expectEqualStrings(if (step == 5) "r2" else "r1", try text(try get(doc, "id")));
                        try std.testing.expectEqualStrings("/recovered", try text(try get(doc, "thumbnail_url")));
                        try std.testing.expect(!(try get(doc, "image_reconcile_pending")).bool);
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    6 => {
                        try std.testing.expectEqualStrings("/graphql", request.head.target);
                        const payload = try parse(a, body);
                        try std.testing.expectEqualStrings("r3", try text(try get(try get(payload, "variables"), "id")));
                        try request.respond("{\"data\":{\"recipe\":null}}", .{ .keep_alive = false });
                    },
                    7 => {
                        try std.testing.expectEqualStrings(collection ++ "/documents/r3", request.head.target);
                        try std.testing.expectEqual(.DELETE, request.head.method);
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    8, 12 => {
                        try std.testing.expect(std.mem.indexOf(u8, request.head.target, "filter_by=image_reconcile_pending%3A%3Dtrue") != null);
                        try request.respond("{\"found\":1,\"search_cutoff\":false,\"hits\":[{\"document\":{\"id\":\"r1\"}}]}", .{ .keep_alive = false });
                    },
                    else => unreachable,
                }
            }
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var fixture = Fixture{ .server = &server };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    var index = Index{ .cfg = .{
        .graphql = try std.mem.concat(a, u8, &.{ base, "/graphql" }),
        .typesense = base,
        .key = "",
        .nats = "",
        .port = 0,
        .state_dir = "",
        .checkpoint = 0,
    } };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const result = index.reload(a, "r1");
    const unrelated = index.reload(a, "r2");
    const deleted = index.reload(a, "r3");
    var page: u64 = 1;
    const retry = index.reconcileImage(a, &page);
    const recovered = index.reconcileImage(a, &page);
    thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expect(try result);
    try std.testing.expect(try unrelated);
    try std.testing.expect(!try deleted);
    try std.testing.expect(!try retry);
    try std.testing.expect(!try recovered);
    try std.testing.expectEqual(@as(u64, 1), page);
}

test "startup rebuild creates the recipe collection from the current schema" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const paths = [_][]const u8{ "/collections/recipes", "/collections", "/graphql", "/collections/recipes/documents/export" };
            for (paths, 0..) |path, step| {
                var fds = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                const body = try (try request.reader()).readAllAlloc(a, 8192);
                try std.testing.expectEqualStrings(path, request.head.target);
                try std.testing.expectEqual(if (step == 1 or step == 2) std.http.Method.POST else std.http.Method.GET, request.head.method);
                switch (step) {
                    0 => try request.respond("{}", .{ .status = .not_found, .keep_alive = false }),
                    1 => {
                        try std.testing.expectEqualStrings(@embedFile("schema.json"), body);
                        try std.testing.expectEqualStrings("recipes", try text(try get(try parse(a, body), "name")));
                        try request.respond("{}", .{ .status = .created, .keep_alive = false });
                    },
                    2 => try request.respond("{\"data\":{\"recipes\":[]}}", .{ .keep_alive = false }),
                    3 => try request.respond("", .{ .keep_alive = false }),
                    else => unreachable,
                }
            }
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    var index = Index{ .cfg = .{
        .graphql = try std.mem.concat(a, u8, &.{ base, "/graphql" }),
        .typesense = base,
        .key = "",
        .nats = "",
        .port = 0,
        .state_dir = "",
        .checkpoint = 0,
    } };
    var fixture = Fixture{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const result = index.rebuild(a);
    thread.join();
    if (fixture.failure) |err| return err;
    try result;
}

test "populated legacy thumbnail migration fails closed on image outage and recovers" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const paths = [_][]const u8{
                collection, collection, collection, "/graphql",                    "/graphql",                               collection ++ "/documents/r1",
                collection, "/graphql", "/graphql", collection ++ "/documents/r1", collection ++ "/documents?action=upsert", collection ++ "/documents/export",
                collection, "/graphql", "/graphql", collection ++ "/documents/r1", collection ++ "/documents?action=upsert", collection ++ "/documents/export",
                collection, "/graphql", "/graphql", collection ++ "/documents/r1", collection ++ "/documents?action=upsert", collection ++ "/documents/export",
            };
            for (paths, 0..) |path, step| {
                var fds = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                const body = try (try request.reader()).readAllAlloc(a, 8192);
                try std.testing.expectEqualStrings(path, request.head.target);
                switch (step) {
                    0 => {
                        var legacy = try parse(a, @embedFile("schema.json"));
                        const fields = &legacy.object.getPtr("fields").?.array;
                        var i: usize = 0;
                        while (i < fields.items.len) {
                            const name = try text(try get(fields.items[i], "name"));
                            if (std.mem.eql(u8, name, "thumbnail_url") or std.mem.eql(u8, name, "image_projection_complete") or std.mem.eql(u8, name, "image_reconcile_pending")) {
                                _ = fields.orderedRemove(i);
                            } else i += 1;
                        }
                        try legacy.object.put("num_documents", .{ .integer = 1 });
                        try request.respond(try encode(a, legacy), .{ .keep_alive = false });
                    },
                    1 => {
                        try std.testing.expectEqual(.PATCH, request.head.method);
                        const patch = try parse(a, body);
                        try std.testing.expectEqual(@as(usize, 3), (try array(try get(patch, "fields"))).len);
                        try std.testing.expect(try fieldPresent(patch, "thumbnail_url", "string", false));
                        try std.testing.expect(try fieldPresent(patch, "image_projection_complete", "bool", false));
                        try std.testing.expect(try fieldPresent(patch, "image_reconcile_pending", "bool", false));
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    2, 6, 12, 18 => try request.respond(@embedFile("schema.json"), .{ .keep_alive = false }),
                    3, 7, 13, 19 => try request.respond("{\"data\":{\"recipes\":[{\"id\":\"r1\"}]}}", .{ .keep_alive = false }),
                    4, 14 => try request.respond(try std.fmt.allocPrint(a,
                        \\{{"data":{{"recipe":{s}}},
                        \\"errors":[{{"message":"offline","path":["recipe","image"],"extensions":{{"code":"service-unavailable","status":503,"service":"images"}}}}]}}
                    , .{recipeFixture}), .{ .keep_alive = false }),
                    5, 9 => {
                        var old = try parse(a, previousFixture);
                        _ = old.object.swapRemove("thumbnail_url");
                        try old.object.put("has_image", .{ .bool = false });
                        try request.respond(try encode(a, old), .{ .keep_alive = false });
                    },
                    8, 20 => {
                        var recipe = try parse(a, recipeFixture);
                        try recipe.object.put("image", try parse(a, "{\"thumbUrl\":\"/recovered\"}"));
                        try request.respond(try encode(a, .{ .data = .{ .recipe = recipe } }), .{ .keep_alive = false });
                    },
                    15 => try request.respond("{\"has_image\":false,\"image_projection_complete\":true}", .{ .keep_alive = false }),
                    21 => try request.respond("{\"has_image\":false,\"image_projection_complete\":true}", .{ .keep_alive = false }),
                    16 => {
                        const doc = try parse(a, body);
                        try std.testing.expect(!(try get(doc, "has_image")).bool);
                        try std.testing.expect(!doc.object.contains("thumbnail_url"));
                        try std.testing.expect((try get(doc, "image_reconcile_pending")).bool);
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    10, 22 => {
                        try std.testing.expectEqualStrings("/recovered", try text(try get(try parse(a, body), "thumbnail_url")));
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    11, 17, 23 => try request.respond("{\"id\":\"r1\"}\n", .{ .keep_alive = false }),
                    else => unreachable,
                }
            }
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    var index = Index{ .cfg = .{
        .graphql = try std.mem.concat(a, u8, &.{ base, "/graphql" }),
        .typesense = base,
        .key = "",
        .nats = "",
        .port = 0,
        .state_dir = "",
        .checkpoint = 0,
    } };
    var fixture = Fixture{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    const first = index.rebuild(a);
    var state = @import("state.zig").State{};
    state.complete(1, if (first) null else |err| @errorName(err));
    try std.testing.expect(!state.ready);
    const retry = index.rebuild(a);
    state.complete(2, if (retry) null else |err| @errorName(err));
    const outage = index.rebuild(a);
    const recovered = index.rebuild(a);
    thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, first);
    try retry;
    try std.testing.expect(state.ready);
    try outage;
    try recovered;
}

test "legacy migration retries across restart and manual rebuild clears a private source reset" {
    const Fixture = struct {
        server: *std.net.Server,
        failure: ?anyerror = null,

        fn run(self: *@This()) void {
            self.serve() catch |err| {
                self.failure = err;
            };
        }
        fn serve(self: *@This()) !void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            // First rebuild migrates but cannot backfill tags; retry succeeds, then restart
            // reuses the migrated schema. A final manual rebuild observes a private
            // source reset and clears tags from every recipe without a reset event.
            const paths = [_][]const u8{
                collection,                    collection,                               collection,                        "/graphql",                    "/graphql",                               collection ++ "/documents/r1",
                collection,                    "/graphql",                               "/graphql",                        collection ++ "/documents/r1", collection ++ "/documents?action=upsert", collection ++ "/documents/export",
                collection,                    "/graphql",                               "/graphql",                        collection ++ "/documents/r1", collection ++ "/documents?action=upsert", collection ++ "/documents/export",
                collection,                    "/graphql",                               "/graphql",                        collection ++ "/documents/r1", collection ++ "/documents?action=upsert", "/graphql",
                collection ++ "/documents/r2", collection ++ "/documents?action=upsert", collection ++ "/documents/export",
            };
            for (paths, 0..) |path, step| {
                var fds = [_]std.posix.pollfd{.{ .fd = self.server.stream.handle, .events = std.posix.POLL.IN, .revents = 0 }};
                if (try std.posix.poll(&fds, 5000) == 0) return error.FixtureTimeout;
                const connection = try self.server.accept();
                defer connection.stream.close();
                var buffer: [8192]u8 = undefined;
                var server = std.http.Server.init(connection, &buffer);
                var request = try server.receiveHead();
                const body = try (try request.reader()).readAllAlloc(a, 8192);
                try std.testing.expectEqualStrings(path, request.head.target);
                switch (step) {
                    0 => try request.respond("{\"fields\":[{\"name\":\"tag_ids\",\"type\":\"string[]\",\"optional\":true,\"facet\":true}],\"num_documents\":1}", .{ .keep_alive = false }),
                    1 => {
                        try std.testing.expectEqual(.PATCH, request.head.method);
                        const patch = try parse(a, body);
                        try std.testing.expect(!try tagFieldPresent(patch, "tag_ids", true));
                        try std.testing.expect(try tagFieldPresent(patch, "tag_names", false));
                        try std.testing.expect(try fieldPresent(patch, "thumbnail_url", "string", false));
                        try std.testing.expect(try fieldPresent(patch, "image_projection_complete", "bool", false));
                        try std.testing.expect(try fieldPresent(patch, "image_reconcile_pending", "bool", false));
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    2, 6, 12, 18 => try request.respond(@embedFile("schema.json"), .{ .keep_alive = false }),
                    3, 7, 13 => try request.respond("{\"data\":{\"recipes\":[{\"id\":\"r1\"}]}}", .{ .keep_alive = false }),
                    19 => try request.respond("{\"data\":{\"recipes\":[{\"id\":\"r1\"},{\"id\":\"r2\"}]}}", .{ .keep_alive = false }),
                    4, 8, 14 => {
                        var recipe = try parse(a, recipeFixture);
                        try recipe.object.put("tags", if (step == 4) .null else try parse(a, "[{\"id\":\"migrated-tag\",\"name\":\"Migrated tag\"}]"));
                        try request.respond(try encode(a, .{ .data = .{ .recipe = recipe } }), .{ .keep_alive = false });
                    },
                    5, 9 => {
                        var legacy = try parse(a, previousFixture);
                        _ = legacy.object.swapRemove("tag_names");
                        try request.respond(try encode(a, legacy), .{ .keep_alive = false });
                    },
                    15, 21, 24 => try request.respond("{\"tag_ids\":[\"migrated-tag\"],\"tag_names\":[\"Migrated tag\"]}", .{ .keep_alive = false }),
                    20, 23 => {
                        var recipe = try parse(a, recipeFixture);
                        try recipe.object.put("id", str(if (step == 20) "r1" else "r2"));
                        try request.respond(try encode(a, .{ .data = .{ .recipe = recipe } }), .{ .keep_alive = false });
                    },
                    10, 16 => {
                        const doc = try parse(a, body);
                        try std.testing.expectEqualStrings("migrated-tag", try text((try array(try get(doc, "tag_ids")))[0]));
                        try std.testing.expectEqualStrings("Migrated tag", try text((try array(try get(doc, "tag_names")))[0]));
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    11, 17 => try request.respond("{\"id\":\"r1\",\"tag_ids\":[\"migrated-tag\"]}\n", .{ .keep_alive = false }),
                    22, 25 => {
                        const doc = try parse(a, body);
                        try std.testing.expectEqualStrings(if (step == 22) "r1" else "r2", try text(try get(doc, "id")));
                        try std.testing.expectEqual(@as(usize, 0), (try array(try get(doc, "tag_ids"))).len);
                        try std.testing.expectEqual(@as(usize, 0), (try array(try get(doc, "tag_names"))).len);
                        try request.respond("{}", .{ .keep_alive = false });
                    },
                    26 => try request.respond("{\"id\":\"r1\",\"tag_ids\":[]}\n{\"id\":\"r2\",\"tag_ids\":[]}\n", .{ .keep_alive = false }),
                    else => unreachable,
                }
            }
        }
    };
    if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) return error.CurlInit;
    defer c.curl_global_cleanup();
    var server = try (try std.net.Address.parseIp("127.0.0.1", 0)).listen(.{});
    defer server.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.listen_address.getPort()});
    const cfg = Config{
        .graphql = try std.mem.concat(a, u8, &.{ base, "/graphql" }),
        .typesense = base,
        .key = "",
        .nats = "",
        .port = 0,
        .state_dir = "",
        .checkpoint = 0,
    };
    var fixture = Fixture{ .server = &server };
    const thread = try std.Thread.spawn(.{}, Fixture.run, .{&fixture});
    var index = Index{ .cfg = cfg };
    const first = index.rebuild(a);
    const retry = index.rebuild(a);
    var restarted = Index{ .cfg = cfg };
    const restart = restarted.rebuild(a);
    const reset_recovery = restarted.rebuild(a);
    thread.join();
    if (fixture.failure) |err| return err;
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, first);
    try retry;
    try restart;
    try reset_recovery;
}

test "unavailable optional source requires a previous document, including known absence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var doc = object(a);
    try std.testing.expectError(error.OptionalSourceUnavailableWithoutPreviousDocument, preserve(&doc, null, &.{"has_image"}));
    var old = object(a);
    try old.object.put("has_image", .{ .bool = false });
    try preserve(&doc, old, &.{"has_image"});
    try std.testing.expect(!(try get(doc, "has_image")).bool);
    try old.object.put("has_image", .{ .bool = true });
    try preserve(&doc, old, &.{"has_image"});
    try std.testing.expect((try get(doc, "has_image")).bool);
    var absent = object(a);
    try preserve(&absent, object(a), &.{"has_image"});
    try std.testing.expect(!absent.object.contains("has_image"));
}

test "checkpoint persists across reloads and failed writes do not advance it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmp.dir.realpathAlloc(a, ".");
    var index = Index{ .cfg = .{
        .graphql = "",
        .typesense = "",
        .key = "",
        .nats = "",
        .port = 0,
        .state_dir = try a.dupeZ(u8, path),
        .checkpoint = 0,
    } };
    try index.saveCheckpoint(41);
    try std.testing.expectEqual(@as(u64, 41), index.checkpoint);
    try std.testing.expectEqualStrings("41\n", try tmp.dir.readFileAlloc(a, "checkpoint", 32));
    try index.saveCheckpoint(42);
    try std.testing.expectEqualStrings("42\n", try tmp.dir.readFileAlloc(a, "checkpoint", 32));
    index.cfg.state_dir = try std.fmt.allocPrintZ(a, "{s}/missing", .{path});
    try std.testing.expectError(error.FileNotFound, index.saveCheckpoint(43));
    try std.testing.expectEqual(@as(u64, 42), index.checkpoint);
    try std.testing.expectEqualStrings("42\n", try tmp.dir.readFileAlloc(a, "checkpoint", 32));
}
