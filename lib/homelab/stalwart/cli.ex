defmodule Homelab.Stalwart.Cli do
  @moduledoc """
  Runs `stalwart-cli` against a Stalwart container, from inside its network namespace: the
  container is asked at its own loopback address, whatever networks it is on.
  """

  alias Homelab.Docker.HelperContainer
  alias Homelab.Stalwart.{Helpers, Roles}

  @image "ghcr.io/stalwartlabs/cli:2.0.2"
  @plan "plan.ndjson"

  @typedoc "Who to sign in as, and with what password."
  @type login :: {String.t(), String.t()}

  @doc "The image it runs."
  def image, do: @image

  @doc "Applies the operations of a `Homelab.Stalwart.Plan`."
  @spec apply(String.t(), login(), String.t()) :: :ok | {:error, term()}
  def apply(container, login, plan) do
    with {:ok, _output} <- run(container, login, ["apply", "--file", "/" <> @plan], plan), do: :ok
  end

  @doc "The objects of the kind `object`, each with the `fields` it has."
  @spec query(String.t(), login(), String.t(), [String.t()]) :: {:ok, [map()]} | {:error, term()}
  def query(container, login, object, fields) do
    arguments = ["query", object, "--fields", Enum.join(fields, ","), "--json"]

    with {:ok, output} <- run(container, login, arguments, "") do
      lines = String.split(output, ["\r\n", "\n"], trim: true)
      decoded = for line <- lines, String.trim(line) != "", do: Jason.decode(line)

      if Enum.all?(decoded, &match?({:ok, %{}}, &1)),
        do: {:ok, Enum.map(decoded, &elem(&1, 1))},
        else: {:error, {:stalwart_cli_failed, HelperContainer.tail(output)}}
    end
  end

  # The password is in the environment of a container that is gone when this returns, and the
  # plan can have others.
  defp run(container, {user, password}, arguments, plan) do
    body = %{
      "Image" => @image,
      "Cmd" => ["--no-color" | arguments],
      # Without a terminal the daemon frames every piece of the output.
      "Tty" => true,
      "Env" => [
        "STALWART_URL=http://127.0.0.1:#{Roles.http_port()}",
        "STALWART_USER=#{user}",
        "STALWART_PASSWORD=#{password}"
      ],
      "Labels" => %{"homelab.helper" => Helpers.cli()},
      "HostConfig" => %{
        "NetworkMode" => "container:#{container}",
        "LogConfig" => %{"Type" => "json-file", "Config" => %{}}
      }
    }

    Helpers.with_none_left(Helpers.cli(), fn ->
      with :ok <- HelperContainer.ensure_image(@image),
           {:ok, id} <- HelperContainer.create_from(body) do
        result = output(id, plan)
        with :ok <- HelperContainer.remove(id), do: result
      end
    end)
  end

  defp output(id, plan) do
    with :ok <- HelperContainer.put_files(id, [{@plan, plan}]),
         :ok <- HelperContainer.start(id),
         {:ok, status} <- HelperContainer.wait(id),
         {:ok, log} <- HelperContainer.logs(id) do
      if status == 0,
        do: {:ok, log},
        else: {:error, {:stalwart_cli_failed, HelperContainer.tail(log)}}
    end
  end
end
