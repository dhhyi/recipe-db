defmodule Recipes.Router do
  use Plug.Router

  require Logger

  alias Recipes.{Problem, Repository, Schema}

  plug(:normalize_trailing_slash)
  plug(:record_request)
  plug(:reject_backup_mutations)
  plug(:match)
  plug(:dispatch)

  get "/health" do
    send_resp(conn, 204, "")
  end

  get "/maintenance/status" do
    if Application.fetch_env!(:recipes, :mode) == :backup do
      json(conn, 200, %{service: "recipes", mode: "backup"})
    else
      Problem.send(conn, 404, "Not Found", "Route not found", "not-found")
    end
  end

  get "/maintenance/recipe-ids" do
    if Application.fetch_env!(:recipes, :mode) == :backup do
      case Repository.ids() do
        {:ok, recipe_ids} -> json(conn, 200, %{recipeIds: recipe_ids})
        {:error, error} -> database_error(conn, error)
      end
    else
      Problem.send(conn, 404, "Not Found", "Route not found", "not-found")
    end
  end

  get "/recipes" do
    case Repository.all() do
      {:ok, recipes} -> json(conn, 200, recipes)
      {:error, error} -> database_error(conn, error)
    end
  end

  head "/recipes" do
    if Application.fetch_env!(:recipes, :mode) == :testing do
      send_resp(conn, 204, "")
    else
      conn
      |> put_resp_header("allow", collection_methods())
      |> Problem.send(405, "Method Not Allowed", "Method not allowed", "method-not-allowed")
    end
  end

  post "/recipes" do
    case decode_body(conn, "application/json") do
      {:ok, document, conn} ->
        create_recipe(document, conn)

      {:error, conn, status, title, detail, code, errors} ->
        Problem.send(conn, status, title, detail, code, errors)

      {:error, conn, status, title, detail, code} ->
        Problem.send(conn, status, title, detail, code)
    end
  end

  delete "/recipes" do
    if Application.fetch_env!(:recipes, :mode) == :testing do
      case Repository.clear() do
        :ok -> send_resp(conn, 204, "")
        {:error, error} -> database_error(conn, error)
      end
    else
      Problem.send(conn, 404, "Not Found", "Route not found", "not-found")
    end
  end

  get "/recipes/:id" do
    case Repository.get(id) do
      {:ok, recipe} -> json(conn, 200, recipe)
      :not_found -> recipe_not_found(conn)
      {:error, error} -> database_error(conn, error)
    end
  end

  patch "/recipes/:id" do
    case decode_body(conn, "application/merge-patch+json") do
      {:ok, patch, conn} ->
        patch_recipe(id, patch, conn)

      {:error, conn, status, title, detail, code, errors} ->
        Problem.send(conn, status, title, detail, code, errors)

      {:error, conn, status, title, detail, code} ->
        Problem.send(conn, status, title, detail, code)
    end
  end

  delete "/recipes/:id" do
    case Repository.delete(id) do
      :ok -> send_resp(conn, 204, "")
      :not_found -> recipe_not_found(conn)
      {:error, error} -> database_error(conn, error)
    end
  end

  match "/recipes" do
    conn
    |> put_resp_header("allow", collection_methods())
    |> Problem.send(405, "Method Not Allowed", "Method not allowed", "method-not-allowed")
  end

  match "/recipes/:id" do
    conn
    |> put_resp_header("allow", "GET, PATCH, DELETE")
    |> Problem.send(405, "Method Not Allowed", "Method not allowed", "method-not-allowed")
  end

  match _ do
    Problem.send(conn, 404, "Not Found", "Route not found", "not-found")
  end

  defp normalize_trailing_slash(%Plug.Conn{path_info: path_info} = conn, _options) do
    case path_info do
      [_ | _] ->
        %{
          conn
          | path_info: Enum.drop_while(Enum.reverse(path_info), &(&1 == "")) |> Enum.reverse()
        }

      [] ->
        conn
    end
  end

  defp create_recipe(document, conn) do
    with :ok <- Schema.validate_input(document),
         {:ok, recipe} <- Repository.create(document) do
      json(conn, 201, recipe)
    else
      {:error, {:schema_validation, errors}} -> Problem.schema_validation(conn, errors)
      {:error, error} -> database_error(conn, error)
    end
  end

  defp patch_recipe(id, patch, conn) do
    with :ok <- Schema.validate_input(patch),
         {:ok, recipe} <- Repository.patch(id, patch) do
      json(conn, 200, recipe)
    else
      {:error, {:schema_validation, errors}} -> Problem.schema_validation(conn, errors)
      :not_found -> recipe_not_found(conn)
      {:error, error} -> database_error(conn, error)
    end
  end

  defp reject_backup_mutations(conn, _options) do
    if Application.fetch_env!(:recipes, :mode) == :backup and
         conn.method in ["POST", "PUT", "PATCH", "DELETE"] and
         List.first(conn.path_info) != "maintenance" do
      conn
      |> Problem.send(
        503,
        "Service Unavailable",
        "Application writes are unavailable during backup maintenance",
        "maintenance-mode"
      )
      |> halt()
    else
      conn
    end
  end

  defp record_request(conn, _options) do
    started_at = System.monotonic_time()
    verbose = System.get_env("VERBOSE") == "true"

    if verbose, do: Logger.info("#{conn.method} #{conn.request_path}")

    register_before_send(conn, fn response ->
      if verbose or response.status >= 400 do
        duration = System.monotonic_time() - started_at
        milliseconds = System.convert_time_unit(duration, :native, :microsecond) / 1_000
        Logger.info("#{conn.method} #{conn.request_path} #{response.status} #{milliseconds}ms")
      end

      response
    end)
  end

  defp decode_body(conn, expected_content_type) do
    case get_req_header(conn, "content-type") do
      [content_type | _] ->
        if media_type(content_type) == expected_content_type do
          parse_body(conn)
        else
          {:error, conn, 415, "Unsupported Media Type", "Expected #{expected_content_type}",
           "unsupported-media-type"}
        end

      [] ->
        {:error, conn, 415, "Unsupported Media Type", "Expected #{expected_content_type}",
         "unsupported-media-type"}
    end
  end

  defp parse_body(conn) do
    case read_body(conn) do
      {:ok, body, conn} ->
        decode_document(body, conn)

      {:more, _body, conn} ->
        {:error, conn, 413, "Content Too Large", "Request body is too large", "content-too-large"}
    end
  end

  defp decode_document(body, conn) do
    with {:ok, document} <- Jason.decode(body),
         true <- is_map(document) do
      {:ok, document, conn}
    else
      false ->
        detail = "Expected a JSON object"

        {:error, conn, 400, "Bad Request", detail, "invalid-json-object",
         [%{"pointer" => "", "detail" => detail}]}

      {:error, %Jason.DecodeError{}} ->
        {:error, conn, 400, "Bad Request", "Invalid JSON", "invalid-json"}
    end
  end

  defp media_type(content_type),
    do: content_type |> String.split(";", parts: 2) |> hd() |> String.trim()

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end

  defp recipe_not_found(conn) do
    Problem.send(conn, 404, "Not Found", "Recipe not found", "recipe-not-found")
  end

  defp database_error(conn, error) do
    Logger.error("Database error: #{inspect(error)}")

    Problem.send(
      conn,
      500,
      "Internal Server Error",
      "Database operation failed",
      "database-error"
    )
  end

  defp collection_methods do
    if Application.fetch_env!(:recipes, :mode) == :testing,
      do: "GET, POST, DELETE",
      else: "GET, POST"
  end
end
