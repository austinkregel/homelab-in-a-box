defmodule Homelab.SocketOriginConfigTest do
  # Which pages may open the LiveView socket in production: config/runtime.exs's
  # `check_origin`, put through the check Phoenix makes on a socket request.
  #
  # Reads runtime.exs with `Config.Reader` the way a boot does. The variables it reads are
  # set here and restored after, so the suite runs serially.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Phoenix.Socket.Transport

  @vars ~w(BOOTSTRAP DATABASE_URL OBAN_DATABASE_URL PHX_HOST SECRET_KEY_BASE
           HOMELAB_SECRETS_DIR)

  setup do
    previous = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    Enum.each(@vars, &System.delete_env/1)

    System.put_env(%{
      "PHX_HOST" => "homelab.example.test",
      "SECRET_KEY_BASE" => String.duplicate("a", 64),
      "HOMELAB_SECRETS_DIR" => System.tmp_dir!()
    })

    :ok
  end

  for origin <- [
        "https://homelab.example.test",
        "http://homelab.example.test",
        "http://homelab.example.test:4000",
        "http://localhost:4000",
        "http://localhost:8080",
        "http://127.0.0.1:4000"
      ] do
    test "a page at #{origin} may open the socket" do
      refute refused?(unquote(origin))
    end
  end

  for origin <- [
        "https://attacker.example",
        "https://app.homelab.example.test",
        "https://localhost.attacker.example"
      ] do
    test "a page at #{origin} may not" do
      {refused?, log} = with_log(fn -> refused?(unquote(origin)) end)

      assert refused?
      assert log =~ "Could not check origin for Phoenix.Socket transport"
    end
  end

  defp refused?(origin) do
    config = Config.Reader.read!(Path.expand("../../config/runtime.exs", __DIR__), env: :prod)
    allowed = config[:homelab][HomelabWeb.Endpoint][:check_origin]

    :get
    |> Plug.Test.conn("/live/websocket")
    |> Plug.Conn.put_req_header("origin", origin)
    |> Transport.check_origin(
      __MODULE__,
      HomelabWeb.Endpoint,
      [check_origin: allowed],
      & &1
    )
    |> Map.fetch!(:halted)
  end
end
