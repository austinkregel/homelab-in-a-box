defmodule Homelab.Deployments.ReleaseLeaseExpiryTest do
  @moduledoc """
  Every reading of a release's lease agrees on when it has run out: once
  `lease_expires_at < now`, the moment `acquire_lease/3` would grant it to another
  runner. Expiries are written truncated to the second, so a lease spends its last second
  with `lease_expires_at == now`. It is still held then: no other runner can take it, and
  its own runner is still renewing it.

  Each case pins `now` to that last second, and to the one after.
  """
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.Deployments.{Release, Releases}

  @expires ~U[2030-01-01 12:00:01Z]
  @run_out ~U[2030-01-01 12:00:02Z]

  defp leased_release(deployment, owner \\ "holder") do
    {:ok, release} = Releases.plan_release(deployment, [%{type: :network}])
    {:ok, release} = Releases.transition_release(release, :provisioning, [:planning])

    {1, _} =
      Release
      |> where([r], r.id == ^release.id)
      |> Repo.update_all(set: [lease_owner: owner, lease_expires_at: @expires])

    Releases.get_release(release.id)
  end

  describe "in a lease's last second" do
    test "abandoning the release leaves the lease to its runner" do
      release = leased_release(insert(:deployment))

      assert {:ok, abandoned} = Releases.abandon_release(release, now: @expires)
      assert abandoned.lease_owner == "holder"
      assert abandoned.lease_expires_at == @expires
    end

    test "the deployment's next release waits for it" do
      deployment = insert(:deployment)
      outgoing = leased_release(deployment)
      {:ok, _} = Releases.supersede_release(outgoing)
      {:ok, successor} = Releases.plan_release(deployment, [%{type: :network}])

      assert Releases.deployment_leased_elsewhere?(successor, @expires)
    end

    test "the deployment is in the leased set" do
      deployment = insert(:deployment)
      _release = leased_release(deployment)

      assert MapSet.member?(Releases.leased_deployment_ids(@expires), deployment.id)
    end

    test "the release is not offered for resuming" do
      release = leased_release(insert(:deployment))

      refute Enum.any?(Releases.list_resumable_releases(@expires), &(&1.id == release.id))
    end

    test "the lease reads as active, at any instant within that second" do
      release = leased_release(insert(:deployment))

      assert Releases.lease_active?(release, @expires)
      assert Releases.lease_active?(release, DateTime.add(@expires, 999_999, :microsecond))
    end
  end

  describe "once the lease has run out" do
    test "abandoning the release clears it" do
      release = leased_release(insert(:deployment))

      assert {:ok, abandoned} = Releases.abandon_release(release, now: @run_out)
      assert abandoned.lease_owner == nil
      assert abandoned.lease_expires_at == nil
    end

    test "the deployment's next release does not wait for it" do
      deployment = insert(:deployment)
      outgoing = leased_release(deployment)
      {:ok, _} = Releases.supersede_release(outgoing)
      {:ok, successor} = Releases.plan_release(deployment, [%{type: :network}])

      refute Releases.deployment_leased_elsewhere?(successor, @run_out)
    end

    test "the deployment is not in the leased set" do
      deployment = insert(:deployment)
      _release = leased_release(deployment)

      refute MapSet.member?(Releases.leased_deployment_ids(@run_out), deployment.id)
    end

    test "the release is offered for resuming" do
      release = leased_release(insert(:deployment))

      assert Enum.any?(Releases.list_resumable_releases(@run_out), &(&1.id == release.id))
    end

    test "the lease reads as inactive" do
      release = leased_release(insert(:deployment))

      refute Releases.lease_active?(release, @run_out)
    end
  end
end
