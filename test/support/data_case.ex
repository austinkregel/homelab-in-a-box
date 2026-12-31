defmodule Homelab.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Homelab.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias Homelab.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Homelab.DataCase
    end
  end

  setup tags do
    Homelab.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags. A test with a `:timeout` of its own keeps
  its connections that long, instead of the sandbox's two minutes.
  """
  def setup_sandbox(tags) do
    opts =
      case tags do
        %{timeout: timeout} -> [shared: not tags[:async], ownership_timeout: timeout]
        _ -> [shared: not tags[:async]]
      end

    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Homelab.Repo, opts)
    # Oban runs on its own repo; own its sandbox too so code that enqueues jobs
    # (e.g. ReleaseRunner.enqueue/1) is testable.
    oban_pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Homelab.ObanRepo, opts)

    # The settings cache is a global ETS table the SQL sandbox can't roll back, so
    # a prior test's cached values (base_domain, registry creds, setup_completed,
    # driver selections, …) leak and cause seed-dependent failures. Clear it so
    # each test reads the clean, sandboxed DB via get/2.
    Homelab.Settings.reset_cache()

    stub_dns_provider()

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(oban_pid)
    end)
  end

  # What `Networking` asks a DNS provider about itself on every push, so a test only states
  # these when they are what it is about. A sync test before this one may have left Mox in
  # global mode, where only that test's process can stub.
  defp stub_dns_provider do
    Mox.set_mox_private()

    Homelab.Mocks.DnsProvider
    |> Mox.stub(:supported_types, fn -> ~w(A AAAA CNAME MX TXT SRV NS) end)
    |> Mox.stub(:driver_id, fn -> "mock" end)
    |> Mox.stub(:display_name, fn -> "Mock DNS" end)
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
