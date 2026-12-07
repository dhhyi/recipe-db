defmodule Recipes.Problem do
  @moduledoc """
  Sends API errors as RFC 9457 Problem Details responses.
  """

  import Plug.Conn

  @spec send(Plug.Conn.t(), pos_integer(), String.t(), String.t(), String.t(), list() | nil) ::
          Plug.Conn.t()
  def send(conn, status, title, detail, code, errors \\ nil) do
    body = %{
      "type" => "about:blank",
      "title" => title,
      "status" => status,
      "detail" => detail,
      "code" => code
    }

    body = if errors, do: Map.put(body, "errors", errors), else: body

    conn
    |> put_resp_content_type("application/problem+json")
    |> send_resp(status, Jason.encode!(body))
  end

  def schema_validation(conn, errors) do
    body = %{
      "type" => "about:blank",
      "title" => "Unprocessable Content",
      "status" => 422,
      "detail" => "Recipe validation failed.",
      "code" => "schema-validation-failed",
      "errors" => errors
    }

    conn
    |> put_resp_content_type("application/problem+json")
    |> send_resp(422, Jason.encode!(body))
  end
end
