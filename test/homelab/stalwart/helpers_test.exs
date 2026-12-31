defmodule Homelab.Stalwart.HelpersTest do
  @moduledoc "What HIAB left on the daemon when it died while a mail helper ran."
  use Homelab.DataCase, async: false

  @moduletag :capture_log

  import Mox

  alias Homelab.{MailDaemon, StackDaemon}
  alias Homelab.Mocks.DockerClient
  alias Homelab.Services.MailUpkeep
  alias Homelab.Stalwart.{Cli, Helpers}

  setup :set_mox_global

  setup do
    StackDaemon.put_env(:docker_client, DockerClient)
    %{daemon: MailDaemon.start()}
  end

  defp left(daemon),
    do: Enum.sort(for c <- MailDaemon.left(daemon), do: c.body["Labels"]["homelab.helper"])

  test "a run of the CLI removes the one that was left, and only that", %{daemon: daemon} do
    for purpose <- ~w(stalwart-cli mail-setup backup), do: MailDaemon.leave(daemon, purpose)

    assert Cli.apply("stalwart", {"admin", "secret"}, "") == :ok
    assert left(daemon) == ["backup", "mail-setup"]
  end

  test "every one is removed when HIAB starts, and no helper of another feature", context do
    for purpose <- ~w(stalwart-cli mail-setup mail-certificate backup),
        do: MailDaemon.leave(context.daemon, purpose)

    service = start_supervised!(MailUpkeep)
    _ = :sys.get_state(service)
    assert left(context.daemon) == ["backup"]
  end

  test "one that is at work is not taken for one that was left", %{daemon: daemon} do
    test = self()

    MailDaemon.answer_cli(daemon, fn [name | _], _ ->
      send(test, {:running, name, self()})
      receive do: (:finish -> {0, ""})
    end)

    runs =
      for name <- ~w(first second) do
        Task.async(fn -> Cli.query("stalwart", {"admin", "secret"}, name, ["id"]) end)
      end

    assert_receive {:running, _query, first}
    refute_received {:running, _query, _second}
    assert left(daemon) == ["stalwart-cli"]
    send(first, :finish)

    assert_receive {:running, _query, second}, 10_000
    send(second, :finish)
    assert Task.await_many(runs, 10_000) == [{:ok, []}, {:ok, []}]
    assert left(daemon) == []
  end

  test "nothing is run while Docker does not say what was left", %{daemon: daemon} do
    stub(DockerClient, :get, fn _, _ -> {:error, {:connection_error, :econnrefused}} end)

    assert {:error, {:mail_helpers_not_removed, _}} = Cli.apply("stalwart", {"admin", "x"}, "")
    assert {:error, {:mail_helpers_not_removed, _}} = Helpers.remove_all()
    assert MailDaemon.containers(daemon) == []
  end
end
