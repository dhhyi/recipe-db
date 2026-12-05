defmodule Recipes.Application do
  @moduledoc """
  Starts the recipe repository and HTTP server.
  """

  use Application

  @impl true
  def start(_type, _args) do
    mode = Recipes.RuntimeMode.from_env!()
    Application.put_env(:recipes, :mode, mode)
    Recipes.Schema.load!()

    children = [
      {Recipes.Repository, []},
      {Bandit,
       plug: Recipes.Router, port: 5000, ip: {0, 0, 0, 0}, http_1_options: [max_requests: 1]}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Recipes.Supervisor)
  end
end
