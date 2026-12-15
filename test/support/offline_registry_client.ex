defmodule Homelab.Registries.OfflineRegistryClient do
  @moduledoc """
  The registry client tests get by default (`config :homelab, :registry_client`), so
  opening a deployment's Settings tab never reaches Docker Hub or GHCR from a test.

  Every call fails the way an unreachable registry does. A test that wants real tag
  listing sets `:registry_client` to `Homelab.Registries.Distribution` and points it
  at `Homelab.FakeRegistry`.
  """

  def connect(_image_ref), do: {:error, {:unreachable, :offline_in_tests}}
  def tags(_session), do: {:error, {:unreachable, :offline_in_tests}}
end
