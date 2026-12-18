defmodule Homelab.Deployments.StatusChangedAtTest do
  @moduledoc """
  `status_changed_at` records when a deployment entered its current status: every write
  that changes the status sets it, and nothing else moves it.
  """
  use Homelab.DataCase, async: true

  import Homelab.Factory

  alias Homelab.Deployments
  alias Homelab.Deployments.Deployment
  alias Homelab.Repo

  @an_hour_ago_s -3600

  # A row that entered its status an hour ago.
  defp aged(attrs) do
    at = DateTime.utc_now() |> DateTime.add(@an_hour_ago_s, :second) |> DateTime.truncate(:second)

    :deployment
    |> insert(attrs)
    |> Ecto.Changeset.change(status_changed_at: at)
    |> Repo.update!()
  end

  defp reload(deployment), do: Repo.get!(Deployment, deployment.id)

  defp assert_now(%DateTime{} = at),
    do: assert(abs(DateTime.diff(DateTime.utc_now(), at, :second)) <= 5)

  describe "on insert" do
    test "a row inserted without one is stamped now" do
      assert_now(insert(:deployment).status_changed_at)
    end

    test "a row created through the changeset is stamped now" do
      tenant = insert(:tenant)
      template = insert(:app_template)

      {:ok, deployment} =
        Deployments.create_deployment(%{
          tenant_id: tenant.id,
          app_template_id: template.id,
          domain: "clock.acme.test"
        })

      assert_now(reload(deployment).status_changed_at)
    end
  end

  describe "transition_status/4" do
    test "moving to another status stamps it" do
      dep = aged(status: :pending)

      {:ok, _} = Deployments.transition_status(dep, :deploying, [:pending])

      assert_now(reload(dep).status_changed_at)
    end

    test "a transition to the status the row already has leaves it" do
      dep = aged(status: :running, external_id: "c1")

      {:ok, _} = Deployments.transition_status(dep, :running, [:pending, :deploying, :running])

      assert reload(dep).status_changed_at == dep.status_changed_at
    end

    test "a transition whose guard does not match leaves it" do
      dep = aged(status: :running, external_id: "c1")

      {:noop, _} = Deployments.transition_status(dep, :failed, [:deploying])

      assert reload(dep).status_changed_at == dep.status_changed_at
    end
  end

  describe "update_status/3" do
    test "moving to another status stamps it" do
      dep = aged(status: :deploying, external_id: "c1")

      {:ok, _} = Deployments.update_status(dep, :failed, error: "boom")

      assert_now(reload(dep).status_changed_at)
    end

    test "writing the status the row already has leaves it" do
      dep = aged(status: :failed, external_id: "c1")

      {:ok, _} = Deployments.update_status(dep, :failed, error: "boom again")

      updated = reload(dep)
      assert updated.error_message == "boom again"
      assert updated.status_changed_at == dep.status_changed_at
    end
  end

  describe "update_deployment/2" do
    test "an edit that leaves the status leaves it" do
      dep = aged(status: :running, external_id: "c1")

      {:ok, _} = Deployments.update_deployment(dep, %{env_overrides: %{"A" => "1"}})

      assert reload(dep).status_changed_at == dep.status_changed_at
    end

    test "an edit that changes the status stamps it" do
      dep = aged(status: :deploying, external_id: "c1")

      {:ok, _} = Deployments.update_deployment(dep, %{status: :stopped, external_id: nil})

      assert_now(reload(dep).status_changed_at)
    end
  end

  test "an operator stop stamps it" do
    dep = aged(status: :running, external_id: "c1")

    {:ok, _} = dep |> Deployment.stop_changeset(:operator) |> Repo.update()

    assert_now(reload(dep).status_changed_at)
  end

  describe "status_changed_from" do
    test "is nil on a row still in the status it was inserted with" do
      assert is_nil(insert(:deployment, status: :pending).status_changed_from)
    end

    test "records the status a transition left, and only when the status changed" do
      dep = aged(status: :running, external_id: "c1")

      {:ok, _} = Deployments.transition_status(dep, :deploying, [:running])
      assert reload(dep).status_changed_from == :running

      {:ok, _} = Deployments.transition_status(dep, :deploying, [:deploying])
      assert reload(dep).status_changed_from == :running

      {:ok, _} = Deployments.transition_status(dep, :failed, [:deploying])
      assert reload(dep).status_changed_from == :deploying
    end

    test "records the status a changeset write left" do
      dep = aged(status: :pending)

      {:ok, _} = Deployments.update_status(dep, :failed, error: "boom")
      assert reload(dep).status_changed_from == :pending

      {:ok, _} = Deployments.update_status(reload(dep), :failed, error: "boom again")
      assert reload(dep).status_changed_from == :pending
    end
  end

  test "the reconciler's heartbeat leaves it" do
    dep = aged(status: :deploying, external_id: "c1")

    {:ok, _} = Deployments.mark_reconciled(dep)

    updated = reload(dep)
    assert updated.last_reconciled_at
    assert updated.status_changed_at == dep.status_changed_at
  end
end
