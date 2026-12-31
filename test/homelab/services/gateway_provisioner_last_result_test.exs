defmodule Homelab.Services.GatewayProvisionerLastResultTest do
  # async: false — toggles the global :gateway and :ingress_proxy_ensurer app-env.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Homelab.Services.GatewayProvisioner

  setup do
    prev_gateway = Application.get_env(:homelab, :gateway)
    prev_ensurer = Application.get_env(:homelab, :ingress_proxy_ensurer)
    Application.put_env(:homelab, :gateway, Homelab.Gateways.Traefik)

    on_exit(fn ->
      restore(:gateway, prev_gateway)
      restore(:ingress_proxy_ensurer, prev_ensurer)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:homelab, key)
  defp restore(key, val), do: Application.put_env(:homelab, key, val)

  test "says there is no provisioner when none is running" do
    assert GatewayProvisioner.last_result() == :provisioner_not_running
  end

  test "says nothing has been ensured before the first ensure" do
    start_supervised!(GatewayProvisioner)

    assert GatewayProvisioner.last_result() == :not_yet_ensured
  end

  test "is what the last ensure returned, each time" do
    failure = {:error, {:acme_account_unreadable, {:connection_error, :econnrefused}}}
    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> failure end)
    start_supervised!(GatewayProvisioner)

    capture_log(fn -> GatewayProvisioner.ensure_now() end)
    assert GatewayProvisioner.last_result() == failure

    Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:ok, :already_running} end)
    capture_log(fn -> GatewayProvisioner.ensure_now() end)
    assert GatewayProvisioner.last_result() == {:ok, :already_running}
  end

  describe "settled?/0" do
    test "waits for the first ensure, whatever comes of it" do
      Application.put_env(:homelab, :ingress_proxy_ensurer, fn -> {:error, :no_token} end)
      start_supervised!(GatewayProvisioner)
      refute GatewayProvisioner.settled?()

      capture_log(fn -> GatewayProvisioner.ensure_now() end)
      assert GatewayProvisioner.settled?()
    end

    test "waits for nothing where the gateway is not Traefik, or nothing provisions it" do
      assert GatewayProvisioner.settled?()

      Application.put_env(:homelab, :gateway, Homelab.Mocks.Gateway)
      start_supervised!(GatewayProvisioner)
      assert GatewayProvisioner.settled?()
    end
  end

  # The ensure runs inside the provisioner, and creating Traefik pulls its image. A reader
  # that had to ask the process would wait for all of that.
  test "is answered while an ensure is still running" do
    test_pid = self()

    Application.put_env(:homelab, :ingress_proxy_ensurer, fn ->
      send(test_pid, {:ensuring, self()})

      receive do
        :finish -> {:ok, :started}
      end
    end)

    start_supervised!(GatewayProvisioner)
    caller = Task.async(fn -> capture_log(fn -> GatewayProvisioner.ensure_now() end) end)
    assert_receive {:ensuring, provisioner}

    assert GatewayProvisioner.last_result() == :not_yet_ensured

    send(provisioner, :finish)
    Task.await(caller)
    assert GatewayProvisioner.last_result() == {:ok, :started}
  end
end
