open Lwt.Infix

type category = { id : string; name : string; color : string; position : int }

type tag = { id : string; category : string; name : string }

type location = Pointer of string | Query_parameter of string

type problem = {
  status : int;
  title : string;
  detail : string;
  code : string;
  location : location option;
}

exception Problem of problem
exception Database_error of string

type mode = Production | Testing | Backup

let mode_of_environment = function
  | None | Some "production" -> Production
  | Some "testing" -> Testing
  | Some "backup" -> Backup
  | Some _ -> invalid_arg "Invalid MODE; expected production, testing or backup"

let database_file = function
  | None -> "tags.sqlite"
  | Some path
    when Filename.check_suffix path ".sqlite" || Filename.check_suffix path ".db" ->
      path
  | Some directory -> Filename.concat directory "tags.sqlite"

let pointer field =
  let escape = function '~' -> "~0" | '/' -> "~1" | c -> String.make 1 c in
  "/" ^ (String.to_seq field |> Seq.map escape |> List.of_seq |> String.concat "")

let problem ?location status title detail code =
  { status; title; detail; code; location }

let invalid_request ?field detail =
  let location = Option.map (fun field -> Pointer (pointer field)) field in
  raise (Problem (problem ?location 422 "Invalid request" detail "invalid-request"))

let invalid_ids ?field detail =
  let location = Option.map (fun field -> Pointer (pointer field)) field in
  raise (Problem (problem ?location 422 "Invalid tag IDs" detail "invalid-tag-ids"))

let invalid_name detail =
  raise
    (Problem
       (problem ~location:(Pointer "/name") 422 "Invalid tag name" detail "invalid-tag-name"))

let rec decode_utf8 text index accumulated =
  if index >= String.length text then Some (List.rev accumulated)
  else
    let decoded = String.get_utf_8_uchar text index in
    if not (Uchar.utf_decode_is_valid decoded) then None
    else
      decode_utf8 text
        (index + Uchar.utf_decode_length decoded)
        (Uchar.utf_decode_uchar decoded :: accumulated)

let encode_uchar buffer value = Buffer.add_utf_8_uchar buffer value

let encode_uchars values =
  let buffer = Buffer.create 32 in
  List.iter (encode_uchar buffer) values;
  Buffer.contents buffer

let validate_utf8 text =
  match decode_utf8 text 0 [] with
  | Some values -> values
  | None -> invalid_name "The name must contain valid Unicode text."

let display_name input =
  let points = validate_utf8 input in
  let rec drop_leading = function
    | value :: rest when Uucp.White.is_white_space value -> drop_leading rest
    | rest -> rest
  in
  let rec drop_trailing = function
    | [] -> []
    | values ->
        let reversed = List.rev values in
        drop_leading reversed |> List.rev
  in
  let trimmed = points |> drop_leading |> drop_trailing |> encode_uchars in
  let normalized = Uunf_string.normalize_utf_8 `NFC trimmed in
  let normalized_points = validate_utf8 normalized in
  if List.length normalized_points < 1 || List.length normalized_points > 100 then
    invalid_name "The name must contain between 1 and 100 Unicode code points.";
  if
    List.exists
      (fun value -> Uucp.Gc.general_category value = `Cc)
      normalized_points
  then invalid_name "The name must not contain control characters.";
  normalized

let fold_utf8 text =
  let values = validate_utf8 text in
  let buffer = Buffer.create (String.length text * 2) in
  List.iter
    (fun value ->
      match Uucp.Case.Fold.fold value with
      | `Self -> encode_uchar buffer value
      | `Uchars folded -> List.iter (encode_uchar buffer) folded)
    values;
  Buffer.contents buffer

let is_mark = function `Mn | `Mc | `Me -> true | _ -> false

let is_letter_or_number = function
  | `Ll | `Lm | `Lo | `Lt | `Lu | `Nd | `Nl | `No -> true
  | _ -> false

let identity_key name =
  let display = display_name name in
  let decomposed = Uunf_string.normalize_utf_8 `NFKD display in
  let folded = decomposed |> fold_utf8 |> Uunf_string.normalize_utf_8 `NFKD in
  let points = validate_utf8 folded in
  let key = Buffer.create (String.length folded) in
  List.iter
    (fun value ->
      let category = Uucp.Gc.general_category value in
      if is_letter_or_number category && Uchar.to_int value > 127 then
        invalid_name "The name contains letters or numbers that do not fold to ASCII.";
      match Uchar.to_int value with
      | code when code >= Char.code 'a' && code <= Char.code 'z' ->
          Buffer.add_char key (Char.chr code)
      | code when code >= Char.code '0' && code <= Char.code '9' ->
          Buffer.add_char key (Char.chr code)
      | _ when is_mark category -> ()
      | _ -> ())
    points;
  let value = Buffer.contents key in
  if value = "" then invalid_name "The name must contain an ASCII letter or number.";
  value

let id_for category name =
  category ^ "-" ^ identity_key name

let tag_json (tag : tag) =
  `Assoc
    [
      ("id", `String tag.id);
      ("category", `String tag.category);
      ("name", `String tag.name);
    ]

let tags_json tags = `List (List.map tag_json tags)

let category_json (category : category) =
  `Assoc
    [
      ("id", `String category.id);
      ("name", `String category.name);
      ("color", `String category.color);
    ]

let database_failure detail =
  raise (Database_error detail)

let check_rc db action = function
  | Sqlite3.Rc.OK -> ()
  | result ->
      database_failure
        (Printf.sprintf "%s: %s (%s)" action (Sqlite3.errmsg db)
           (Sqlite3.Rc.to_string result))

let exec db sql = check_rc db sql (Sqlite3.exec db sql)

let with_statement db sql action =
  let statement = Sqlite3.prepare db sql in
  Fun.protect
    ~finally:(fun () -> ignore (Sqlite3.finalize statement))
    (fun () -> action statement)

let bind_text db statement index value =
  check_rc db "bind text"
    (Sqlite3.bind statement index (Sqlite3.Data.TEXT value))

let step db statement =
  match Sqlite3.step statement with
  | Sqlite3.Rc.ROW -> true
  | Sqlite3.Rc.DONE -> false
  | result -> check_rc db "execute statement" result; false

let column_text statement index =
  match Sqlite3.column statement index with
  | Sqlite3.Data.TEXT value -> value
  | _ -> database_failure "Expected a text column in the tags database"

let valid_category_id id =
  String.length id >= 1 && String.length id <= 64
  && List.for_all
       (fun part ->
         part <> ""
         && String.for_all
              (function 'a' .. 'z' | '0' .. '9' -> true | _ -> false)
              part)
       (String.split_on_char '-' id)

let tag_of_statement statement =
  let id = column_text statement 0 in
  let category = column_text statement 1 in
  let name = column_text statement 2 in
  let valid =
    try valid_category_id category && display_name name = name && id_for category name = id
    with Problem _ -> false
  in
  if not valid then database_failure "Invalid stored tag identity or name";
  { id; category; name }

let valid_color color =
  String.length color = 7 && color.[0] = '#'
  && String.for_all
       (function '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true | _ -> false)
       (String.sub color 1 6)

let select_categories db =
  with_statement db "SELECT id, name, color, position FROM categories ORDER BY position, id"
    (fun statement ->
      let rec collect accumulated =
        if step db statement then
          let position =
            match Sqlite3.column statement 3 with
            | Sqlite3.Data.INT value -> Int64.to_int value
            | _ -> database_failure "Expected a category position"
          in
          let color = column_text statement 2 in
          if not (valid_color color) then
            database_failure "Invalid category color in the tags database";
          let id = column_text statement 0 in
          if not (valid_category_id id) then
            database_failure "Invalid category ID in the tags database";
          let category =
            { id; name = column_text statement 1;
              color; position }
          in
          collect (category :: accumulated)
        else List.rev accumulated
      in
      collect [])

let sort_tags db tags =
  let categories = select_categories db in
  let sort_key (tag : tag) =
    let category =
      match List.find_opt (fun (category : category) -> category.id = tag.category) categories with
      | Some category -> category
      | None -> database_failure "Tag references a missing category"
    in
    (category.position, category.id,
     fold_utf8 (Uunf_string.normalize_utf_8 `NFC tag.name), tag.id)
  in
  tags
  |> List.map (fun tag -> (sort_key tag, tag))
  |> List.sort (fun (left, _) (right, _) -> compare left right)
  |> List.map snd

let validate_category ?(location = Pointer "/category") db value =
  with_statement db "SELECT 1 FROM categories WHERE id = ?" (fun statement ->
      bind_text db statement 1 value;
      if not (valid_category_id value) || not (step db statement) then
        raise
          (Problem
             (problem ~location 422 "Invalid category"
                "The category does not exist." "invalid-category")));
  value

let rec ensure_directory path =
  if path <> "" && path <> "." && not (Sys.file_exists path) then (
    ensure_directory (Filename.dirname path);
    Unix.mkdir path 0o755)

let open_database ?(mode = Production) configured_location =
  let path = database_file configured_location in
  if mode = Backup then (
    match
      try Some (Unix.lstat path)
      with Unix.Unix_error (Unix.ENOENT, _, _) -> None
    with
    | Some { Unix.st_kind = Unix.S_REG; _ } -> ()
    | _ -> database_failure "database file is missing or not a regular file in backup mode");
  ensure_directory (Filename.dirname path);
  let db = Sqlite3.db_open path in
  Sqlite3.busy_timeout db 5000;
  (try
     if mode = Backup then
       List.iter
         (fun table ->
           with_statement db
             ("SELECT name FROM sqlite_master WHERE type='table' AND name='" ^ table ^ "'")
             (fun statement ->
               if not (step db statement) then
                 database_failure ("missing " ^ table ^ " table in backup mode")))
         [ "categories"; "tags"; "assignments" ]
   with error ->
     ignore (Sqlite3.db_close db);
     raise error);
  exec db "PRAGMA foreign_keys = ON";
  if mode <> Backup then exec db "PRAGMA journal_mode = WAL";
  if mode <> Backup then (
    let has_table name =
      with_statement db
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?" (fun statement ->
          bind_text db statement 1 name;
          step db statement)
    in
    exec db "BEGIN IMMEDIATE";
    (try
    let fresh = not (has_table "categories") in
    if fresh && has_table "tags" then
      database_failure "tags database requires a storage migration";
    exec db
      "CREATE TABLE IF NOT EXISTS categories (\
       id TEXT PRIMARY KEY NOT NULL CHECK (\
       length(CAST(id AS BLOB)) BETWEEN 1 AND 64 \
       AND id NOT GLOB '*[^a-z0-9-]*' \
       AND id NOT GLOB '-*' AND id NOT GLOB '*-' \
       AND instr(id, '--') = 0 AND instr(id, char(0)) = 0),\
       name TEXT NOT NULL,\
       color TEXT NOT NULL CHECK (length(CAST(color AS BLOB)) = 7 AND color GLOB \
       '#[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]'),\
       position INTEGER NOT NULL DEFAULT 4)";
    if fresh then exec db
      "INSERT INTO categories(id, name, color, position) VALUES \
       ('cuisine', 'Küche', '#93c5fd', 0),\
       ('dietary-style', 'Ernährungsweise', '#86efac', 1),\
       ('course', 'Gang', '#d8b4fe', 2),\
       ('other', 'Sonstiges', '#9ca3af', 3)";
    exec db
      "CREATE TABLE IF NOT EXISTS tags (\
       id TEXT PRIMARY KEY NOT NULL,\
       category TEXT NOT NULL REFERENCES categories(id),\
       name TEXT NOT NULL)";
    exec db
      "CREATE TABLE IF NOT EXISTS assignments (\
       recipe_id TEXT NOT NULL,\
       tag_id TEXT NOT NULL REFERENCES tags(id),\
       PRIMARY KEY (recipe_id, tag_id)) WITHOUT ROWID";
    exec db "COMMIT"
    with error ->
      ignore (Sqlite3.exec db "ROLLBACK");
      ignore (Sqlite3.db_close db);
      raise error));
  db

let close_database db = ignore (Sqlite3.db_close db)

let with_transaction db action =
  exec db "BEGIN IMMEDIATE";
  try
    let result = action () in
    exec db "COMMIT";
    result
  with error ->
    (try exec db "ROLLBACK"
     with rollback_error ->
       prerr_endline ("tags rollback error: " ^ Printexc.to_string rollback_error));
    raise error

let raise_collision name =
  raise
    (Problem
       (problem ~location:(Pointer "/name") 409 "Tag collision"
          "A tag with this category and normalized name already exists."
          "tag-collision"))

let create_tag db category name =
  let display = display_name name in
  let id = id_for category display in
  with_transaction db (fun () ->
      with_statement db
        "INSERT INTO tags(id, category, name) VALUES (?, ?, ?) \
         ON CONFLICT(id) DO NOTHING"
        (fun statement ->
          bind_text db statement 1 id;
          bind_text db statement 2 category;
          bind_text db statement 3 display;
          ignore (step db statement));
      if Sqlite3.changes db = 0 then raise_collision name;
      { id; category; name = display })

let select_tags db ?category () =
  let query, bind =
    match category with
    | None ->
        ("SELECT id, category, name FROM tags", fun _ -> ())
    | Some category ->
        ( "SELECT id, category, name FROM tags WHERE category = ?",
          fun statement -> bind_text db statement 1 category )
  in
  with_statement db query (fun statement ->
      bind statement;
      let rec collect accumulated =
        if step db statement then
          collect (tag_of_statement statement :: accumulated)
        else sort_tags db (List.rev accumulated)
      in
      collect [])

let select_tag db id =
  with_statement db "SELECT id, category, name FROM tags WHERE id = ?" (fun statement ->
      bind_text db statement 1 id;
      if step db statement then Some (tag_of_statement statement) else None)

let tag_exists db id =
  with_statement db "SELECT 1 FROM tags WHERE id = ?" (fun statement ->
      bind_text db statement 1 id;
      step db statement)

let assigned_tags db recipe_id =
  with_statement db
    "SELECT tags.id, tags.category, tags.name \
     FROM assignments JOIN tags ON tags.id = assignments.tag_id \
     WHERE assignments.recipe_id = ?"
    (fun statement ->
      bind_text db statement 1 recipe_id;
      let rec collect accumulated =
        if step db statement then
          collect (tag_of_statement statement :: accumulated)
        else sort_tags db (List.rev accumulated)
      in
      collect [])

let assigned_recipe_ids db =
  with_statement db
    "SELECT DISTINCT recipe_id FROM assignments ORDER BY recipe_id"
    (fun statement ->
      let rec collect accumulated =
       if step db statement then
         collect (column_text statement 0 :: accumulated)
       else List.rev accumulated
      in
      collect [])

let purge_recipe_assignments db recipe_id =
  with_transaction db (fun () ->
      with_statement db "DELETE FROM assignments WHERE recipe_id = ?"
       (fun statement ->
         bind_text db statement 1 recipe_id;
         ignore (step db statement)))

let unknown_tag tag_id =
  raise
    (Problem
       (problem 404 "Tag not found"
          "The requested tag does not exist." "tag-not-found"))

let assign_one db recipe_id tag_id =
  with_transaction db (fun () ->
      if not (tag_exists db tag_id) then unknown_tag tag_id;
      with_statement db
        "INSERT INTO assignments(recipe_id, tag_id) VALUES (?, ?) \
         ON CONFLICT(recipe_id, tag_id) DO NOTHING"
        (fun statement ->
          bind_text db statement 1 recipe_id;
          bind_text db statement 2 tag_id;
          ignore (step db statement)))

let remove_one db recipe_id tag_id =
  with_transaction db (fun () ->
      with_statement db
        "DELETE FROM assignments WHERE recipe_id = ? AND tag_id = ?"
        (fun statement ->
          bind_text db statement 1 recipe_id;
          bind_text db statement 2 tag_id;
          ignore (step db statement)))

let normalize_ids field = function
  | None -> []
  | Some (`List values) ->
      let ids =
        List.mapi
          (fun index -> function
            | `String value when value <> "" -> value
            | _ ->
                raise
                  (Problem
                     (problem
                        ~location:(Pointer (pointer field ^ "/" ^ string_of_int index))
                        422 "Invalid tag IDs" "Each ID must be a non-empty string."
                        "invalid-tag-ids")))
          values
      in
      List.sort_uniq String.compare ids
  | Some _ -> invalid_ids ~field "The value must be an array of tag IDs."

let bulk_change ?(location_for_id = fun field _ -> pointer field) db recipe_id add_ids remove_ids =
  let add_ids = List.sort_uniq String.compare add_ids in
  let remove_ids = List.sort_uniq String.compare remove_ids in
  if List.exists (fun id -> List.mem id remove_ids) add_ids then
    raise
      (Problem
         (problem 422 "Conflicting tag change"
            "A tag ID cannot be added and removed in the same request."
            "conflicting-tag-change"));
  with_transaction db (fun () ->
      let check_ids field ids =
        List.iter
          (fun id ->
            if not (tag_exists db id) then
              raise
                (Problem
                   (problem ~location:(Pointer (location_for_id field id)) 422 "Unknown tag"
                      "The tag ID does not exist in the inventory."
                      "unknown-tag")))
          ids
      in
      check_ids "addTagIds" add_ids;
      check_ids "removeTagIds" remove_ids;
      List.iter
        (fun id ->
          with_statement db
            "INSERT INTO assignments(recipe_id, tag_id) VALUES (?, ?) \
             ON CONFLICT(recipe_id, tag_id) DO NOTHING"
            (fun statement ->
              bind_text db statement 1 recipe_id;
              bind_text db statement 2 id;
              ignore (step db statement)))
        add_ids;
      List.iter
        (fun id ->
          with_statement db
            "DELETE FROM assignments WHERE recipe_id = ? AND tag_id = ?"
            (fun statement ->
              bind_text db statement 1 recipe_id;
              bind_text db statement 2 id;
              ignore (step db statement)))
        remove_ids;
      assigned_tags db recipe_id)

let delete_tag db tag_id =
  with_transaction db (fun () ->
      if not (tag_exists db tag_id) then unknown_tag tag_id;
      let count =
        with_statement db
          "SELECT COUNT(*) FROM assignments WHERE tag_id = ?"
          (fun statement ->
            bind_text db statement 1 tag_id;
            if step db statement then
              match Sqlite3.column statement 0 with
              | Sqlite3.Data.INT count -> count
              | _ -> database_failure "Expected an assignment count"
            else database_failure "Missing assignment count")
      in
      if count > 0L then
        raise
          (Problem
             (problem 409 "Tag is in use"
                "The tag is assigned to one or more recipes." "tag-in-use"));
      with_statement db "DELETE FROM tags WHERE id = ?" (fun statement ->
          bind_text db statement 1 tag_id;
          ignore (step db statement)))

let reset_database db =
  with_transaction db (fun () ->
      exec db "DELETE FROM assignments";
      exec db "DELETE FROM tags")

let category_parameter db request =
  match Dream.query request "category" with
  | None -> None
  | Some value -> Some (validate_category ~location:(Query_parameter "category") db value)

let json_response ?(status = 200) json =
  Dream.response ~status:(Dream.int_to_status status)
    ~headers:[ ("Content-Type", "application/json") ]
    (Yojson.Basic.to_string json)

let problem_response ?(headers = []) problem =
  let fields =
    [
      ("type", `String "about:blank");
      ("title", `String problem.title);
      ("status", `Int problem.status);
      ("detail", `String problem.detail);
      ("code", `String problem.code);
    ]
  in
  let fields =
    match problem.location with
    | None -> fields
    | Some location ->
        let key, value =
          match location with
          | Pointer value -> ("pointer", value)
          | Query_parameter value -> ("queryParameter", value)
        in
        fields
        @ [ ("errors", `List [ `Assoc [ ("detail", `String problem.detail); (key, `String value) ] ]) ]
  in
  Dream.response ~status:(Dream.int_to_status problem.status)
    ~headers:(("Content-Type", "application/problem+json") :: headers)
    (Yojson.Basic.to_string (`Assoc fields))

let decode_segment segment =
  let buffer = Buffer.create (String.length segment) in
  let rec loop index =
    if index >= String.length segment then Buffer.contents buffer
    else if segment.[index] <> '%' then (
      Buffer.add_char buffer segment.[index];
      loop (index + 1))
    else if index + 2 >= String.length segment then
      invalid_request "The URL contains an invalid encoded path segment."
    else
      let is_hex = function
        | '0' .. '9' | 'a' .. 'f' | 'A' .. 'F' -> true
        | _ -> false
      in
      if not (is_hex segment.[index + 1] && is_hex segment.[index + 2]) then
        invalid_request "The URL contains an invalid encoded path segment."
      else
        let byte = int_of_string ("0x" ^ String.sub segment (index + 1) 2) in
        Buffer.add_char buffer (Char.chr byte);
        loop (index + 3)
  in
  loop 0

let raw_path request =
  let target = Dream.target request in
  match String.index_opt target '?' with
  | None -> target
  | Some index -> String.sub target 0 index

let path_segments request =
  raw_path request |> String.split_on_char '/'
  |> List.filteri (fun index _ -> index > 0)
  |> List.map decode_segment

let object_fields json =
  match json with
  | `Assoc fields ->
      let rec validate seen = function
        | [] -> fields
        | (name, _) :: rest ->
            if List.mem name seen then
              invalid_request ~field:name "The field must not be repeated.";
            validate (name :: seen) rest
      in
      validate [] fields
  | _ ->
      raise
        (Problem
           (problem ~location:(Pointer "") 422 "Invalid request"
              "The request body must be a JSON object." "invalid-request"))

let string_field field fields =
  match List.assoc_opt field fields with
  | Some (`String value) -> value
  | Some _ -> invalid_request ~field "The field must be a string."
  | None -> invalid_request ~field "The field is required."

let reject_unknown_fields fields allowed =
  match List.find_opt (fun (name, _) -> not (List.mem name allowed)) fields with
  | Some (name, _) -> invalid_request ~field:name "The field is not allowed."
  | None -> ()

let request_json request =
  let unsupported_media_type =
    problem 415 "Unsupported media type"
      "The request must use application/json." "unsupported-media-type"
  in
  match Dream.header request "content-type" with
  | None -> Lwt.return (Error unsupported_media_type)
  | Some content_type ->
      let media_type =
        String.split_on_char ';' content_type |> List.hd |> String.trim
        |> String.lowercase_ascii
      in
      if media_type <> "application/json" then
        Lwt.return (Error unsupported_media_type)
      else
            Dream.body request >|= fun body ->
            try Ok (Yojson.Basic.from_string body)
            with Yojson.Json_error _ ->
              Error
                (problem 400 "Invalid JSON" "The request body is not valid JSON."
                   "invalid-json")

let is_utf8_text_plain value =
  let normalize value = String.trim value |> String.lowercase_ascii in
  let strip_quotes value =
    let first = ref 0 and last = ref (String.length value - 1) in
    while !first <= !last && value.[!first] = '"' do incr first done;
    while !last >= !first && value.[!last] = '"' do decr last done;
    String.sub value !first (!last - !first + 1)
  in
  match String.split_on_char ';' value with
  | media_type :: parameters ->
      normalize media_type = "text/plain"
      && List.for_all
           (fun parameter ->
             match String.index_opt parameter '=' with
             | None -> normalize parameter <> "charset"
             | Some index ->
                 let name = String.sub parameter 0 index |> normalize in
                 let value =
                   String.sub parameter (index + 1)
                     (String.length parameter - index - 1)
                   |> String.trim |> strip_quotes |> String.lowercase_ascii
                 in
                 name <> "charset" || value = "utf-8")
           parameters
  | [] -> false

let method_not_allowed allowed =
  problem_response
    ~headers:[ ("Allow", String.concat ", " allowed) ]
    (problem 405 "Method Not Allowed"
       "The request method is not allowed for this route."
       "method-not-allowed")

let not_found () =
  problem_response
    (problem 404 "Not Found" "The requested route was not found." "not-found")

let handle mode db request =
  let method_ = Dream.method_ request |> Dream.method_to_string in
  let rec trim_trailing_empty = function
    | "" :: rest -> trim_trailing_empty rest
    | reversed_segments -> List.rev reversed_segments
  in
  let segments = path_segments request |> List.rev |> trim_trailing_empty in
  let allowed methods =
    if List.mem method_ methods then None else Some (method_not_allowed methods)
  in
  let respond operation =
    try operation () with
    | Problem problem -> Lwt.return (problem_response problem)
    | Database_error detail ->
        prerr_endline ("tags database error: " ^ detail);
        Lwt.return
          (problem_response
             (problem 500 "Database error"
                "The tags database operation failed." "database-error"))
    | error ->
        prerr_endline ("tags server error: " ^ Printexc.to_string error);
        Lwt.return
          (problem_response
             (problem 500 "Internal Server Error"
                "An unexpected server error occurred." "internal-error"))
  in
  let with_json request operation =
    request_json request >>= function
    | Error problem -> Lwt.return (problem_response problem)
    | Ok json -> respond (fun () -> operation json)
  in
  let empty () = Dream.empty `No_Content in
  let backup_mutation =
    mode = Backup
    && List.mem method_ [ "POST"; "PUT"; "PATCH"; "DELETE" ]
    && (match segments with "maintenance" :: _ -> false | _ -> true)
  in
  if backup_mutation then
    Lwt.return
      (problem_response
         (problem 503 "Service Unavailable"
            "Application writes are unavailable during backup maintenance."
            "maintenance-mode"))
  else
  match segments with
  | [ "health" ] -> (
      match allowed [ "GET" ] with
      | Some response -> Lwt.return response
      | None ->
          (try
             with_statement db "SELECT 1" (fun statement ->
                 ignore (step db statement));
             empty ()
           with
          | Database_error detail ->
              prerr_endline ("tags health database error: " ^ detail);
               Lwt.return
                 (problem_response
                    (problem 503 "Database unavailable"
                       "The tags database is unavailable."
                       "database-unavailable"))
          | error ->
              prerr_endline ("tags health error: " ^ Printexc.to_string error);
               Lwt.return
                 (problem_response
                    (problem 503 "Database unavailable"
                       "The tags database is unavailable."
                       "database-unavailable"))))
  | [ "maintenance"; "status" ] ->
      if mode <> Backup then Lwt.return (not_found ())
      else if method_ <> "GET" then Lwt.return (method_not_allowed [ "GET" ])
      else
        Lwt.return
          (json_response
             (`Assoc
               [
                 ("service", `String "tags");
                 ("mode", `String "backup");
               ]))
  | [ "maintenance"; "recipe-ids" ] ->
      if mode <> Backup then Lwt.return (not_found ())
      else if method_ <> "GET" then Lwt.return (method_not_allowed [ "GET" ])
      else
        respond (fun () ->
            `Assoc
              [
                ( "recipeIds",
                  `List
                    (List.map
                       (fun id -> `String id)
                       (assigned_recipe_ids db)) );
              ]
            |> json_response |> Lwt.return)
  | [ "maintenance"; "recipes"; "purge" ] ->
      if mode <> Backup then Lwt.return (not_found ())
      else if method_ <> "POST" then Lwt.return (method_not_allowed [ "POST" ])
      else
        if not (Option.fold ~none:false ~some:is_utf8_text_plain
                  (Dream.header request "content-type")) then
          Lwt.return
            (problem_response
               (problem 415 "Unsupported media type"
                  "The request must use UTF-8 text/plain." "unsupported-media-type"))
        else
          Dream.body request >>= fun recipe_id ->
          respond (fun () ->
              if recipe_id = "" then
                invalid_request "The recipe ID must not be empty.";
              if Option.is_none (decode_utf8 recipe_id 0 []) then
                invalid_request "The recipe ID must be valid UTF-8.";
              purge_recipe_assignments db recipe_id;
              empty ())
  | [ "tags" ] | [ "tags"; "" ] -> (
      match method_ with
      | "GET" ->
          respond (fun () ->
              json_response
                (tags_json (select_tags db ?category:(category_parameter db request) ()))
              |> Lwt.return)
      | "POST" ->
          with_json request (fun json ->
              let fields = object_fields json in
              reject_unknown_fields fields [ "category"; "name" ];
              let category_string = string_field "category" fields in
              let category = validate_category db category_string in
              let name = string_field "name" fields in
              let tag = create_tag db category name in
               json_response ~status:201 (tag_json tag) |> Lwt.return)
      | "DELETE" ->
          if
            mode <> Testing
          then
             Lwt.return (not_found ())
          else respond (fun () -> reset_database db; empty ())
       | _ -> Lwt.return (method_not_allowed [ "GET"; "POST"; "DELETE" ]))
  | [ "tags"; "categories" ] ->
      if method_ <> "GET" then Lwt.return (method_not_allowed [ "GET" ])
      else respond (fun () ->
          json_response (`List (List.map category_json (select_categories db)))
          |> Lwt.return)
  | [ "tags"; "recipes"; recipe_id ] -> (
      match method_ with
      | "GET" ->
          respond (fun () ->
              json_response (tags_json (assigned_tags db recipe_id))
              |> Lwt.return)
      | "PATCH" ->
          with_json request (fun json ->
              let fields = object_fields json in
              reject_unknown_fields fields [ "addTagIds"; "removeTagIds" ];
              let add_ids = normalize_ids "addTagIds" (List.assoc_opt "addTagIds" fields) in
              let remove_ids =
                normalize_ids "removeTagIds" (List.assoc_opt "removeTagIds" fields)
              in
              let location_for_id field id =
                match List.assoc_opt field fields with
                | Some (`List values) ->
                    let rec find index = function
                      | [] -> pointer field
                      | `String value :: _ when value = id ->
                          pointer field ^ "/" ^ string_of_int index
                      | _ :: rest -> find (index + 1) rest
                    in
                    find 0 values
                | _ -> pointer field
              in
              json_response
                 (tags_json (bulk_change ~location_for_id db recipe_id add_ids remove_ids))
               |> Lwt.return)
       | _ -> Lwt.return (method_not_allowed [ "GET"; "PATCH" ]))
  | [ "tags"; "recipes"; recipe_id; "assignments"; tag_id ] -> (
      match method_ with
      | "PUT" ->
          respond (fun () ->
              assign_one db recipe_id tag_id;
              empty ())
      | "DELETE" ->
          respond (fun () ->
              remove_one db recipe_id tag_id;
              empty ())
       | _ -> Lwt.return (method_not_allowed [ "PUT"; "DELETE" ]))
  | [ "tags"; tag_id ] -> (
      match method_ with
      | "GET" ->
          respond (fun () ->
              match select_tag db tag_id with
              | Some tag -> json_response (tag_json tag) |> Lwt.return
              | None -> unknown_tag tag_id)
      | "DELETE" ->
          respond (fun () ->
              delete_tag db tag_id;
              empty ())
      | _ -> Lwt.return (method_not_allowed [ "GET"; "DELETE" ]))
  | _ -> Lwt.return (not_found ())

let router ~mode db =
  let handler = Dream.router
    [
      Dream.any "/" (handle mode db);
      Dream.any "/**" (handle mode db);
    ]
  in
  fun request ->
    Lwt.catch
      (fun () -> handler request)
      (function
        | Problem problem -> Lwt.return (problem_response problem)
        | error ->
            prerr_endline ("tags server error: " ^ Printexc.to_string error);
            Lwt.return
              (problem_response
                 (problem 500 "Internal Server Error"
                    "An unexpected server error occurred." "internal-error")))
