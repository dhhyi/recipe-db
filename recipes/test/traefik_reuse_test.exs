defmodule Recipes.TraefikReuseTest do
  use ExUnit.Case, async: false

  @endpoint "http://127.0.0.1:18888"

  setup do
    assert {:ok, listener} = :gen_tcp.listen(18_888, ip: {127, 0, 0, 1}, active: false),
           "Traefik test requires unused loopback port 18888"

    :ok = :gen_tcp.close(listener)
    owner = self()
    proxy = spawn(fn -> proxy_process(owner) end)

    on_exit(fn ->
      monitor = Process.monitor(proxy)
      send(proxy, {:stop, self()})

      receive do
        {:proxy_stopped, ^proxy, :ok} ->
          :ok

        {:proxy_stopped, ^proxy, error} ->
          flunk("Traefik shutdown failed: #{inspect(error)}")

        {:DOWN, ^monitor, :process, ^proxy, reason} ->
          flunk("Traefik exited unexpectedly: #{inspect(reason)}")
      after
        7_000 -> flunk("Traefik did not exit within 7 seconds")
      end
    end)

    assert_receive {:proxy_started, ^proxy}, 5_000
    wait_for_proxy(proxy, 30)
    :ok
  end

  defp proxy_process(owner) do
    Process.flag(:trap_exit, true)
    monitor = Process.monitor(owner)

    proxy =
      Port.open({:spawn_executable, System.find_executable("traefik")}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: [
          "--entrypoints.test.address=127.0.0.1:18888",
          "--providers.file.filename=#{Path.expand("test/support/traefik-reuse.yml")}"
        ]
      ])

    {:os_pid, os_pid} = Port.info(proxy, :os_pid)
    send(owner, {:proxy_started, self()})
    proxy_loop(proxy, os_pid, owner, monitor)
  end

  defp proxy_loop(proxy, os_pid, owner, monitor) do
    receive do
      {:stop, caller} ->
        send(caller, {:proxy_stopped, self(), stop_proxy(proxy, os_pid)})

      {^proxy, {:data, data}} ->
        send(owner, {:proxy_log, data})
        proxy_loop(proxy, os_pid, owner, monitor)

      {^proxy, {:exit_status, status}} ->
        send(owner, {:proxy_failed, status})

        receive do
          {:stop, caller} -> send(caller, {:proxy_stopped, self(), {:unexpected_exit, status}})
        after
          5_000 -> :ok
        end

      {:EXIT, ^proxy, _reason} ->
        proxy_loop(proxy, os_pid, owner, monitor)

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        receive do
          {:stop, caller} -> send(caller, {:proxy_stopped, self(), stop_proxy(proxy, os_pid)})
        after
          5_000 -> stop_proxy(proxy, os_pid)
        end
    end
  end

  defp stop_proxy(proxy, os_pid) do
    case System.cmd("kill", ["-TERM", Integer.to_string(os_pid)], stderr_to_stdout: true) do
      {"", 0} -> await_proxy_exit(proxy, System.monotonic_time(:millisecond) + 5_000)
      result -> {:signal_failed, result}
    end
  end

  defp await_proxy_exit(proxy, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^proxy, {:exit_status, 0}} -> :ok
      {^proxy, {:exit_status, status}} -> {:exit_status, status}
      {^proxy, {:data, _data}} -> await_proxy_exit(proxy, deadline)
      {:EXIT, ^proxy, reason} -> {:port_exit, reason}
    after
      remaining -> :shutdown_timeout
    end
  end

  defp wait_for_proxy(_proxy, 0),
    do: flunk("Traefik did not become ready; check loopback port 18888")

  defp wait_for_proxy(proxy, attempts) do
    assert Process.alive?(proxy), "Traefik supervisor exited during startup"
    refute_received {:proxy_failed, _}

    case System.cmd("curl", [
           "--silent",
           "--fail",
           "--max-time",
           "1",
           "--write-out",
           "%{http_code}",
           "#{@endpoint}/health"
         ]) do
      {"204", 0} ->
        :ok

      _ ->
        Process.sleep(100)
        wait_for_proxy(proxy, attempts - 1)
    end
  end

  def handle_request([:bandit, :request, :start], _measurements, %{conn: conn} = metadata, owner) do
    peer = Plug.Conn.get_peer_data(conn)
    protocol = Plug.Conn.get_http_protocol(conn)

    if conn.query_string in ["wave=1", "wave=2"] do
      send(
        owner,
        {:arrived, self(), metadata.connection_telemetry_span_context, peer, protocol,
         conn.request_path}
      )

      receive do
        :release -> :ok
      after
        10_000 -> send(owner, {:barrier_timeout, self()})
      end
    else
      send(owner, {:observed, self(), metadata.connection_telemetry_span_context, peer, protocol})
    end
  rescue
    error -> send(owner, {:telemetry_error, error})
  end

  def handle_request(_event, _measurements, metadata, owner) do
    send(owner, {:unexpected_metadata, metadata})
  end

  @tag timeout: 120_000
  test "Traefik reuses two simultaneous HTTP/1 connections without mixing responses" do
    previous_mode = Application.fetch_env!(:recipes, :mode)
    on_exit(fn -> Application.put_env(:recipes, :mode, previous_mode) end)
    Application.put_env(:recipes, :mode, :testing)
    assert :ok = Recipes.Repository.clear()
    {:ok, first} = Recipes.Repository.create(%{"name" => "first"})
    {:ok, second} = Recipes.Repository.create(%{"name" => "second"})

    handler = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler,
               [:bandit, :request, :start],
               &__MODULE__.handle_request/4,
               self()
             )

    on_exit(fn -> :telemetry.detach(handler) end)

    connections1 = wave(1, [first, second])
    connections2 = wave(2, [first, second])
    assert connections1 == connections2

    assert {200, ^first} = request("GET", "/recipes/#{first["id"]}")
    assert {200, ^second} = request("GET", "/recipes/#{second["id"]}")
    sequential = observations(2)
    assert length(Enum.uniq(sequential)) == 1

    IO.puts(
      "Traefik HTTP/1.1 wave connections: #{inspect(connections1)}; sequential: #{inspect(sequential)}"
    )

    for round <- 1..25 do
      tasks =
        for n <- 1..4 do
          Task.async(fn ->
            name = "recipe-#{round}-#{n}"
            method = String.duplicate("#{n}-", Enum.at([4097, 8193, 16_385, 32_769], n - 1))

            {201, created} =
              request("POST", "/recipes", Jason.encode!(%{name: name, method: method}))

            assert created["name"] == name
            assert created["method"] == method
            assert {200, ^created} = request("GET", "/recipes/#{created["id"]}")
            assert {404, problem} = request("GET", "/missing-#{round}-#{n}")
            assert problem == problem(404, "Not Found", "Route not found", "not-found")
            assert {400, problem} = request("POST", "/recipes", "{")
            assert problem == problem(400, "Bad Request", "Invalid JSON", "invalid-json")
          end)
        end

      Enum.each(tasks, &Task.await(&1, 20_000))
    end

    frequencies = observations(400) |> Enum.frequencies()
    assert Enum.any?(frequencies, fn {_, count} -> count > 1 end)
    IO.puts("Traefik HTTP/1.1 workload: 400 requests, connection counts: #{inspect(frequencies)}")

    assert {400, %{"code" => "invalid-json"}} = request("POST", "/recipes", "{")
    assert {200, ^first} = request("GET", "/recipes/#{first["id"]}")
    error_followup = observations(2)
    assert error_followup |> Enum.uniq() |> length() == 1
    IO.puts("Traefik HTTP/1.1 malformed body -> GET reuse: #{inspect(error_followup)}")

    for {method, path, body, status, code} <- [
          {"POST", "/recipes", ~s({"name":""}), 422, "schema-validation-failed"},
          {"PATCH", "/recipes/missing", ~s({"name":"missing"}), 404, "recipe-not-found"}
        ] do
      assert {^status, response} = request(method, path, body)

      expected =
        if status == 422 do
          problem(422, "Unprocessable Content", "Recipe validation failed.", code)
          |> Map.put("errors", [%{"pointer" => "/name", "detail" => "Must not be empty."}])
        else
          problem(404, "Not Found", "Recipe not found", code)
        end

      assert response == expected
      assert {200, ^first} = request("GET", "/recipes/#{first["id"]}")
      identities = observations(2)
      assert identities |> Enum.uniq() |> length() == 1
      IO.puts("Traefik HTTP/1.1 #{status} -> GET reuse: #{inspect(identities)}")
    end

    assert {:ok, expected} = Recipes.Repository.all()
    assert {200, ^expected} = request("GET", "/recipes")
    assert length(expected) == 102
    observations(1)

    assert {415, %{"code" => "unsupported-media-type"}} =
             request("POST", "/recipes", ~s({"name":"rejected"}), "text/plain")

    assert {200, ^first} = request("GET", "/recipes/#{first["id"]}")
    assert observations(2) |> Enum.uniq() |> length() == 1

    assert {204, ""} = request("GET", "/health")
    assert {404, %{"code" => "not-found"}} = request("GET", "/maintenance/status")

    for mode <- [:production, :backup] do
      Application.put_env(:recipes, :mode, mode)
      assert {204, ""} = request("GET", "/health")
      expected = if mode == :backup, do: 503, else: 404

      assert {^expected, _} = request("DELETE", "/recipes/")

      assert {200, ^first} = request("GET", "/recipes/#{first["id"]}")
    end

    assert {200, %{"mode" => "backup", "service" => "recipes"}} =
             request("GET", "/maintenance/status")

    assert {503, %{"code" => "maintenance-mode"}} =
             request("POST", "/recipes", ~s({"name":"rejected"}))

    assert {200, ^first} = request("GET", "/recipes/#{first["id"]}")
    assert {:ok, ^expected} = Recipes.Repository.all()

    Application.put_env(:recipes, :mode, :testing)
    assert {204, ""} = request("DELETE", "/recipes/")
    assert {404, %{"code" => "recipe-not-found"}} = request("GET", "/recipes/#{first["id"]}")
    refute_received {:telemetry_error, _}
    refute_received {:unexpected_metadata, _}
    refute_received {:barrier_timeout, _}
    refute_received {:proxy_failed, _}
  end

  defp problem(status, title, detail, code) do
    %{
      "type" => "about:blank",
      "status" => status,
      "title" => title,
      "detail" => detail,
      "code" => code
    }
  end

  defp observations(count) do
    for _ <- 1..count do
      assert_receive {:observed, pid, connection, %{address: address, port: port}, :"HTTP/1.1"},
                     5_000

      {pid, connection, address, port}
    end
  end

  defp wave(number, recipes) do
    tasks =
      Enum.map(recipes, fn recipe ->
        Task.async(fn -> request("GET", "/recipes/#{recipe["id"]}?wave=#{number}") end)
      end)

    deadline = System.monotonic_time(:millisecond) + 5_000

    arrivals =
      for _ <- recipes do
        remaining = max(deadline - System.monotonic_time(:millisecond), 0)

        assert_receive {:arrived, pid, connection, %{address: address, port: port}, :"HTTP/1.1",
                        path},
                       remaining

        assert is_tuple(address)
        assert is_integer(port)
        {pid, connection, {address, port}, path}
      end

    assert MapSet.new(arrivals, fn {_, _, _, path} -> path end) ==
             MapSet.new(recipes, fn recipe -> "/recipes/#{recipe["id"]}" end)

    ids = MapSet.new(arrivals, fn {pid, connection, peer, _} -> {pid, connection, peer} end)
    assert MapSet.size(ids) == 2
    assert MapSet.size(MapSet.new(arrivals, fn {_, _, peer, _} -> peer end)) == 2
    Enum.each(arrivals, fn {pid, _, _, _} -> send(pid, :release) end)

    Enum.zip(tasks, recipes)
    |> Enum.each(fn {task, recipe} -> assert {200, ^recipe} = Task.await(task, 20_000) end)

    refute_received {:barrier_timeout, _}
    ids
  end

  defp request(method, path, body \\ nil, content_type \\ nil) do
    args = [
      "--silent",
      "--show-error",
      "--retry",
      "0",
      "--max-time",
      "15",
      "--request",
      method,
      "--write-out",
      "\n%{http_code}\n%{content_type}",
      @endpoint <> path
    ]

    args =
      if body do
        content_type =
          content_type ||
            if(method == "PATCH", do: "application/merge-patch+json", else: "application/json")

        args ++ ["--header", "Content-Type: #{content_type}", "--data-binary", body]
      else
        args
      end

    {output, 0} = System.cmd("curl", args, stderr_to_stdout: true)
    {response_type, lines} = output |> String.split("\n") |> List.pop_at(-1)
    {status, lines} = List.pop_at(lines, -1)
    status = String.to_integer(status)
    if status >= 400, do: assert(response_type == "application/problem+json; charset=utf-8")
    body = Enum.join(lines, "\n")
    {status, if(body == "", do: "", else: Jason.decode!(body))}
  end
end
