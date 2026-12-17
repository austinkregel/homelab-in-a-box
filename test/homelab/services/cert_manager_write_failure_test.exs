defmodule Homelab.Services.CertManagerWriteFailureTest do
  @moduledoc """
  A pass whose write for a domain fails puts that failure on the Activity feed, where an
  operator looks, rather than only in the server log.

  `async: false`: the probe's staged answer is global app env, and the gateway mock is
  global so the manager's process can see it.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Homelab.Factory

  alias Homelab.Networking.{Domain, TlsProbeStub}
  alias Homelab.Services.{ActivityLog, CertManager}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
    on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
    :ok
  end

  defp run_pass do
    pid = start_supervised!({CertManager, enabled: false, interval: :timer.hours(1)})
    send(pid, :check_certs)
    _ = :sys.get_state(pid)
    :ok
  end

  test "a domain the pass could not record is reported on the Activity feed" do
    insert(:domain, fqdn: "unsaved.homelab.local", tls_status: :pending)
    recorded = insert(:domain, fqdn: "saved.homelab.local", tls_status: :pending)

    Application.put_env(:homelab, :tls_probe_result, %{
      "unsaved.homelab.local" =>
        {:ok, %{TlsProbeStub.healthy("unsaved.homelab.local") | status: :revoked}}
    })

    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

    capture_log(&run_pass/0)

    assert_received {:activity_event, %{level: :error, source: "tls", message: message}}
    assert message =~ "unsaved.homelab.local"
    refute_received {:activity_event, %{source: "tls"}}

    assert Repo.get!(Domain, recorded.id).tls_observed_status == :valid
  end

  test "a pass that records every domain reports nothing on the Activity feed" do
    insert(:domain, fqdn: "fine.homelab.local", tls_status: :pending)
    Application.put_env(:homelab, :tls_probe_result, :healthy)

    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())

    capture_log(&run_pass/0)

    refute_received {:activity_event, %{source: "tls"}}
  end
end
