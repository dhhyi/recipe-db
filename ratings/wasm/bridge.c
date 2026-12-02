#include "app.h"
#include "IoList.h"
#include "IoMessage.h"
#include "IoNumber.h"
#include "IoObject.h"
#include "IoSeq.h"
#include "IoState.h"
#include "IoState_eval.h"
#include "IoState_symbols.h"
#include "parson.h"
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "routes.h"

static void set_string(IoState *vm, const char *name, const char *value, size_t len) {
    IoObject_setSlot_to_(IoState_lobby(vm), IoState_symbolWithCString_(vm, name),
                         IoSeq_newWithCString_length_(vm, value, len));
}

static IoObject *slot(IoState *vm, IoObject *object, const char *name) {
    return IoObject_getSlot_(object, IoState_symbolWithCString_(vm, name));
}

static void mark_sql_failed(IoState *vm) {
    fprintf(stderr, "Ratings SQLite operation failed\n");
    IoObject_setSlot_to_(IoState_lobby(vm),
                         IoState_symbolWithCString_(vm, "sqlFailed"),
                         vm->ioTrue);
}

static void log_sql_error(const fermyon_spin_sqlite_error_t *error) {
    fprintf(stderr, "Ratings SQLite error %u", error->tag);
    if (error->tag == FERMYON_SPIN_SQLITE_ERROR_IO) {
        fputs(": ", stderr);
        fwrite(error->val.io.ptr, 1, error->val.io.len, stderr);
    }
    fputc('\n', stderr);
}

static char *copy_bytes(const uint8_t *bytes, size_t len) {
    char *copy = malloc(len + 1);
    if (!copy) abort();
    memcpy(copy, bytes, len);
    copy[len] = '\0';
    return copy;
}

static void free_parameters(fermyon_spin_sqlite_list_value_t *values) {
    for (size_t i = 0; i < values->len; i++) {
        if (values->ptr[i].tag == FERMYON_SPIN_SQLITE_VALUE_TEXT) {
            free(values->ptr[i].val.text.ptr);
        }
    }
    free(values->ptr);
}

static bool make_parameters(IoState *vm, IoList *array,
                            fermyon_spin_sqlite_list_value_t *values) {
    values->len = IoList_rawSize(array);
    values->ptr = calloc(values->len, sizeof(*values->ptr));
    if (values->len && !values->ptr) abort();

    for (size_t i = 0; i < values->len; i++) {
        IoObject *value = IoList_rawAt_(array, (int)i);
        fermyon_spin_sqlite_value_t *parameter = &values->ptr[i];
        if (ISSEQ(value)) {
            size_t len = IoSeq_rawSizeInBytes(value);
            parameter->tag = FERMYON_SPIN_SQLITE_VALUE_TEXT;
            parameter->val.text.ptr = (uint8_t *)copy_bytes(IoSeq_rawBytes(value), len);
            parameter->val.text.len = len;
        } else if (ISNUMBER(value)) {
            double number = IoNumber_asDouble(value);
            if (number >= -9.0e18 && number <= 9.0e18 &&
                number == (int64_t)number) {
                parameter->tag = FERMYON_SPIN_SQLITE_VALUE_INTEGER;
                parameter->val.integer = (int64_t)number;
            } else {
                parameter->tag = FERMYON_SPIN_SQLITE_VALUE_REAL;
                parameter->val.real = number;
            }
        } else if (value == vm->ioNil) {
            parameter->tag = FERMYON_SPIN_SQLITE_VALUE_NULL;
        } else {
            return false;
        }
    }
    return true;
}

static bool set_json_value(JSON_Object *object, const char *key,
                           const fermyon_spin_sqlite_value_t *value) {
    switch (value->tag) {
        case FERMYON_SPIN_SQLITE_VALUE_INTEGER:
            return json_object_set_number(object, key, (double)value->val.integer) == JSONSuccess;
        case FERMYON_SPIN_SQLITE_VALUE_REAL:
            return json_object_set_number(object, key, value->val.real) == JSONSuccess;
        case FERMYON_SPIN_SQLITE_VALUE_TEXT: {
            char *text = copy_bytes(value->val.text.ptr, value->val.text.len);
            JSON_Status status = json_object_set_string(object, key, text);
            free(text);
            return status == JSONSuccess;
        }
        case FERMYON_SPIN_SQLITE_VALUE_BLOB: {
            JSON_Value *array_value = json_value_init_array();
            JSON_Array *array = json_value_get_array(array_value);
            for (size_t i = 0; i < value->val.blob.len; i++) {
                if (json_array_append_number(array, value->val.blob.ptr[i]) != JSONSuccess) {
                    json_value_free(array_value);
                    return false;
                }
            }
            return json_object_set_value(object, key, array_value) == JSONSuccess;
        }
        case FERMYON_SPIN_SQLITE_VALUE_NULL:
            return json_object_set_value(object, key, json_value_init_null()) == JSONSuccess;
        default:
            return false;
    }
}

static JSON_Value *query_as_json(const fermyon_spin_sqlite_query_result_t *result) {
    JSON_Value *rows_value = json_value_init_array();
    JSON_Array *rows = json_value_get_array(rows_value);

    for (size_t r = 0; r < result->rows.len; r++) {
        JSON_Value *row_value = json_value_init_object();
        JSON_Object *row = json_value_get_object(row_value);
        const fermyon_spin_sqlite_row_result_t *source = &result->rows.ptr[r];
        if (source->values.len != result->columns.len) {
            json_value_free(row_value);
            json_value_free(rows_value);
            return NULL;
        }
        for (size_t c = 0; c < source->values.len; c++) {
            char *name = copy_bytes(result->columns.ptr[c].ptr, result->columns.ptr[c].len);
            bool ok = set_json_value(row, name, &source->values.ptr[c]);
            free(name);
            if (!ok) {
                json_value_free(row_value);
                json_value_free(rows_value);
                return NULL;
            }
        }
        if (json_array_append_value(rows, row_value) != JSONSuccess) {
            json_value_free(row_value);
            json_value_free(rows_value);
            return NULL;
        }
    }
    JSON_Value *query_value = json_value_init_object();
    if (json_object_set_value(json_value_get_object(query_value), "rows", rows_value) !=
        JSONSuccess) {
        json_value_free(query_value);
        json_value_free(rows_value);
        return NULL;
    }
    return query_value;
}

static IoObject *sqlite_execute(IoObject *self, IoObject *locals, IoObject *message) {
    (void)self;
    char *statement = IoMessage_locals_cStringArgAt_(message, locals, 0);
    IoObject *parameter_object = IoMessage_locals_valueArgAt_(message, locals, 1);
    if (!ISLIST(parameter_object)) {
        mark_sql_failed(IOSTATE);
        return IOSTATE->ioNil;
    }

    fermyon_spin_sqlite_list_value_t parameters = {0};
    if (!make_parameters(IOSTATE, (IoList *)parameter_object, &parameters)) {
        free_parameters(&parameters);
        mark_sql_failed(IOSTATE);
        return IOSTATE->ioNil;
    }

    app_string_t database = {(uint8_t *)"ratings", 7};
    fermyon_spin_sqlite_own_connection_t connection;
    fermyon_spin_sqlite_error_t error;
    if (!fermyon_spin_sqlite_static_connection_open(&database, &connection, &error)) {
        log_sql_error(&error);
        fermyon_spin_sqlite_error_free(&error);
        free_parameters(&parameters);
        mark_sql_failed(IOSTATE);
        return IOSTATE->ioNil;
    }

    app_string_t query = {(uint8_t *)statement, strlen(statement)};
    fermyon_spin_sqlite_query_result_t result;
    bool ok = fermyon_spin_sqlite_method_connection_execute(
        fermyon_spin_sqlite_borrow_connection(connection), &query, &parameters, &result, &error);
    fermyon_spin_sqlite_connection_drop_own(connection);
    free_parameters(&parameters);
    if (!ok) {
        log_sql_error(&error);
        fermyon_spin_sqlite_error_free(&error);
        mark_sql_failed(IOSTATE);
        return IOSTATE->ioNil;
    }

    JSON_Value *json_value = query_as_json(&result);
    fermyon_spin_sqlite_query_result_free(&result);
    if (!json_value) {
        mark_sql_failed(IOSTATE);
        return IOSTATE->ioNil;
    }

    char *json = json_serialize_to_string(json_value);
    json_value_free(json_value);
    if (!json) {
        mark_sql_failed(IOSTATE);
        return IOSTATE->ioNil;
    }
    IoObject *answer = IoSeq_newWithCString_length_(IOSTATE, json, strlen(json));
    json_free_serialized_string(json);
    return answer;
}

static IoObject *json_string_method(IoObject *self, IoObject *locals, IoObject *message) {
    (void)self;
    IoObject *value = IoMessage_locals_valueArgAt_(message, locals, 0);
    if (!ISSEQ(value)) return IOSTATE->ioNil;
    char *text = copy_bytes(IoSeq_rawBytes(value), IoSeq_rawSizeInBytes(value));
    JSON_Value *json_value = json_value_init_string(text);
    free(text);
    char *json = json_serialize_to_string(json_value);
    json_value_free(json_value);
    if (!json) return IOSTATE->ioNil;
    IoObject *answer = IoSeq_newWithCString_length_(IOSTATE, json, strlen(json));
    json_free_serialized_string(json);
    return answer;
}

static int hex_digit(uint8_t byte) {
    if (byte >= '0' && byte <= '9') return byte - '0';
    if (byte >= 'A' && byte <= 'F') return byte - 'A' + 10;
    return -1;
}

static bool valid_utf8(const uint8_t *bytes, size_t len) {
    for (size_t i = 0; i < len;) {
        uint8_t first = bytes[i++];
        if (first < 0x80) continue;

        size_t remaining;
        uint8_t minimum = 0x80, maximum = 0xbf;
        if (first >= 0xc2 && first <= 0xdf) {
            remaining = 1;
        } else if (first >= 0xe0 && first <= 0xef) {
            remaining = 2;
            if (first == 0xe0) minimum = 0xa0;
            if (first == 0xed) maximum = 0x9f;
        } else if (first >= 0xf0 && first <= 0xf4) {
            remaining = 3;
            if (first == 0xf0) minimum = 0x90;
            if (first == 0xf4) maximum = 0x8f;
        } else {
            return false;
        }
        if (remaining > len - i || bytes[i] < minimum || bytes[i] > maximum) return false;
        i++;
        for (size_t j = 1; j < remaining; j++, i++) {
            if (bytes[i] < 0x80 || bytes[i] > 0xbf) return false;
        }
    }
    return true;
}

static IoObject *url_decode(IoObject *self, IoObject *locals, IoObject *message) {
    (void)self;
    IoObject *value = IoMessage_locals_valueArgAt_(message, locals, 0);
    if (!ISSEQ(value)) return IOSTATE->ioNil;
    size_t input_len = IoSeq_rawSizeInBytes(value);
    const uint8_t *input = IoSeq_rawBytes(value);
    uint8_t *output = malloc(input_len + 1);
    if (!output) abort();
    size_t output_len = 0;
    for (size_t i = 0; i < input_len; i++) {
        if (input[i] == '+' ) {
            output[output_len++] = ' ';
        } else if (input[i] == '%' && i + 2 < input_len &&
                   hex_digit(input[i + 1]) >= 0 && hex_digit(input[i + 2]) >= 0) {
            output[output_len++] = (uint8_t)(hex_digit(input[i + 1]) * 16 +
                                              hex_digit(input[i + 2]));
            i += 2;
        } else {
            output[output_len++] = input[i];
        }
    }
    if (!valid_utf8(output, output_len)) {
        IoObject_setSlot_to_(IoState_lobby(IOSTATE),
                             IoState_symbolWithCString_(IOSTATE, "invalidInput"),
                             IOSTATE->ioTrue);
        output_len = 0;
    }
    IoObject *answer = IoSeq_newWithCString_length_(IOSTATE, (char *)output, output_len);
    free(output);
    return answer;
}

static void header(wasi_http_types_borrow_fields_t fields, const char *name, const char *value) {
    wasi_http_types_field_key_t key = {(uint8_t *)name, strlen(name)};
    wasi_http_types_field_value_t val = {(uint8_t *)value, strlen(value)};
    wasi_http_types_header_error_t error;
    if (!wasi_http_types_method_fields_append(fields, &key, &val, &error)) abort();
}

static bool read_body(wasi_http_types_borrow_incoming_request_t request,
                      char **body, size_t *body_len) {
    wasi_http_types_own_incoming_body_t incoming_body;
    if (!wasi_http_types_method_incoming_request_consume(request, &incoming_body)) return false;
    wasi_http_types_own_input_stream_t input;
    if (!wasi_http_types_method_incoming_body_stream(
            wasi_http_types_borrow_incoming_body(incoming_body), &input)) {
        wasi_http_types_incoming_body_drop_own(incoming_body);
        return false;
    }

    size_t capacity = 0;
    *body = NULL;
    *body_len = 0;
    bool ok = true;
    for (;;) {
        app_list_u8_t bytes;
        wasi_io_streams_stream_error_t error;
        if (!wasi_io_streams_method_input_stream_blocking_read(
                wasi_io_streams_borrow_input_stream(input), 4096, &bytes, &error)) {
            if (error.tag == WASI_IO_STREAMS_STREAM_ERROR_CLOSED) break;
            if (error.tag == WASI_IO_STREAMS_STREAM_ERROR_LAST_OPERATION_FAILED) {
                wasi_io_error_error_drop_own(error.val.last_operation_failed);
            }
            ok = false;
            break;
        }
        if (bytes.len == 0) {
            app_list_u8_free(&bytes);
            continue;
        }
        if (bytes.len > SIZE_MAX - *body_len - 1) {
            app_list_u8_free(&bytes);
            ok = false;
            break;
        } else {
            size_t needed = *body_len + bytes.len + 1;
            if (needed > capacity) {
                capacity = needed > 8192 ? needed : 8192;
                char *next = realloc(*body, capacity);
                if (!next) abort();
                *body = next;
            }
            memcpy(*body + *body_len, bytes.ptr, bytes.len);
            *body_len += bytes.len;
        }
        app_list_u8_free(&bytes);
    }
    wasi_io_streams_input_stream_drop_own(input);
    wasi_http_types_own_future_trailers_t trailers =
        wasi_http_types_static_incoming_body_finish(incoming_body);
    wasi_http_types_future_trailers_drop_own(trailers);
    if (!*body) {
        *body = malloc(1);
        if (!*body) abort();
    }
    (*body)[*body_len] = '\0';
    return ok;
}

void exports_wasi_http_incoming_handler_handle(
    exports_wasi_http_incoming_handler_own_incoming_request_t request,
    exports_wasi_http_incoming_handler_own_response_outparam_t response_out) {
    wasi_http_types_borrow_incoming_request_t in = wasi_http_types_borrow_incoming_request(request);
    wasi_http_types_method_t method;
    app_string_t path;
    wasi_http_types_method_incoming_request_method(in, &method);
    if (!wasi_http_types_method_incoming_request_path_with_query(in, &path)) abort();

    const char *method_name = method.tag == WASI_HTTP_TYPES_METHOD_GET ? "GET" :
                              method.tag == WASI_HTTP_TYPES_METHOD_HEAD ? "HEAD" :
                              method.tag == WASI_HTTP_TYPES_METHOD_POST ? "POST" :
                              method.tag == WASI_HTTP_TYPES_METHOD_PUT ? "PUT" :
                              method.tag == WASI_HTTP_TYPES_METHOD_DELETE ? "DELETE" : "OTHER";
    char *body = NULL;
    size_t body_len = 0;
    bool body_ok = read_body(in, &body, &body_len);

    wasi_http_types_own_headers_t headers = wasi_http_types_method_incoming_request_headers(in);
    wasi_http_types_field_key_t content_type_key = {(uint8_t *)"content-type", 12};
    wasi_http_types_list_field_value_t content_types;
    wasi_http_types_method_fields_get(wasi_http_types_borrow_fields(headers),
                                      &content_type_key, &content_types);

    IoState *vm = IoState_new();
    IoState_init(vm);
    IoObject *sqlite = IoObject_new(vm);
    IoMethodTable methods[] = {{"execute", sqlite_execute}, {NULL, NULL}};
    IoObject_addMethodTable_(sqlite, methods);
    IoObject_setSlot_to_(IoState_lobby(vm), IoState_symbolWithCString_(vm, "SQLite"), sqlite);
    IoObject *json = IoObject_new(vm);
    IoMethodTable json_methods[] = {{"string", json_string_method}, {NULL, NULL}};
    IoObject_addMethodTable_(json, json_methods);
    IoObject_setSlot_to_(IoState_lobby(vm), IoState_symbolWithCString_(vm, "JSON"), json);
    IoObject *url = IoObject_new(vm);
    IoMethodTable url_methods[] = {{"decode", url_decode}, {NULL, NULL}};
    IoObject_addMethodTable_(url, url_methods);
    IoObject_setSlot_to_(IoState_lobby(vm), IoState_symbolWithCString_(vm, "URL"), url);
    IoObject_setSlot_to_(IoState_lobby(vm), IoState_symbolWithCString_(vm, "sqlFailed"), vm->ioFalse);
    IoObject_setSlot_to_(IoState_lobby(vm), IoState_symbolWithCString_(vm, "invalidInput"), vm->ioFalse);
    set_string(vm, "requestMethod", method_name, strlen(method_name));
    set_string(vm, "requestPath", (const char *)path.ptr, path.len);
    set_string(vm, "requestBody", body ? body : "", body_len);
    if (content_types.len) {
        wasi_http_types_field_value_t *content_type = &content_types.ptr[content_types.len - 1];
        set_string(vm, "requestContentType", (const char *)content_type->ptr, content_type->len);
    } else {
        IoObject_setSlot_to_(IoState_lobby(vm),
                             IoState_symbolWithCString_(vm, "requestContentType"),
                             vm->ioNil);
    }
    wasi_http_types_list_field_value_free(&content_types);
    wasi_http_types_fields_drop_own(headers);
    IoState_doCString_(vm, routes_source);
    const char *handler = !body_ok ? "invalidBody" :
                          !valid_utf8((const uint8_t *)body, body_len) ? "invalidEncoding" : "handle";
    IoObject *result = IoState_doCString_(vm, handler);

    int status = IoNumber_asInt(slot(vm, result, "status"));
    const char *content_type = IoSeq_asCString(slot(vm, result, "contentType"));
    const char *body_text = IoSeq_asCString(slot(vm, result, "body"));
    size_t response_len = IoSeq_rawSizeInBytes(slot(vm, result, "body"));
    char length[32];
    snprintf(length, sizeof(length), "%zu", response_len);
    wasi_http_types_own_fields_t fields = wasi_http_types_constructor_fields();
    wasi_http_types_borrow_fields_t f = wasi_http_types_borrow_fields(fields);
    if (*content_type) header(f, "content-type", content_type);
    if (status != 204) header(f, "content-length", length);

    wasi_http_types_own_outgoing_response_t out =
        wasi_http_types_constructor_outgoing_response(fields);
    wasi_http_types_borrow_outgoing_response_t o = wasi_http_types_borrow_outgoing_response(out);
    if (!wasi_http_types_method_outgoing_response_set_status_code(o, status)) abort();
    wasi_http_types_own_outgoing_body_t outgoing_body;
    if (!wasi_http_types_method_outgoing_response_body(o, &outgoing_body)) abort();
    wasi_http_types_result_own_outgoing_response_error_code_t result_out =
        {.is_err = false, .val.ok = out};
    wasi_http_types_static_response_outparam_set(response_out, &result_out);
    wasi_io_streams_own_output_stream_t stream;
    if (!wasi_http_types_method_outgoing_body_write(
            wasi_http_types_borrow_outgoing_body(outgoing_body), &stream)) abort();
    app_list_u8_t bytes = {(uint8_t *)body_text, response_len};
    wasi_io_streams_stream_error_t stream_error;
    if (response_len && !wasi_io_streams_method_output_stream_blocking_write_and_flush(
            wasi_io_streams_borrow_output_stream(stream), &bytes, &stream_error)) abort();
    wasi_io_streams_output_stream_drop_own(stream);
    wasi_http_types_error_code_t body_error;
    if (!wasi_http_types_static_outgoing_body_finish(outgoing_body, NULL, &body_error)) abort();
    wasi_http_types_incoming_request_drop_own(request);
    app_string_free(&path);
    wasi_http_types_method_free(&method);
    free(body);
    IoState_free(vm);
}
