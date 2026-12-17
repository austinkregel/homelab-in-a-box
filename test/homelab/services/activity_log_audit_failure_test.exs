defmodule Homelab.Services.ActivityLogAuditFailureTest do
  @moduledoc """
  Every activity event is also written to the audit table, which the Activity page
  reads. A write the database refuses is shown on the live feed as an error of its own
  and the caller carries on; it used to vanish under `rescue _ -> :ok`, and a changeset
  error vanished even without a raise. A write that fails because the caller passed
  something that can't be stored at all is a bug in the caller, and raises.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog

  alias Homelab.Audit
  alias Homelab.Services.ActivityLog

  setup do
    Phoenix.PubSub.subscribe(Homelab.PubSub, ActivityLog.topic())
    :ok
  end

  test "a write the changeset refuses is reported on the feed and the caller carries on" do
    log =
      capture_log(fn ->
        event =
          ActivityLog.info("deploy", "Sonarr deployed", %{deployment_id: "not-a-number"})

        assert event.message == "Sonarr deployed"
      end)

    assert_receive {:activity_event, %{message: "Sonarr deployed"}}
    assert_receive {:activity_event, %{level: :error, message: message}}
    assert message == "Couldn't save to the activity history: deploy.info: resource_id is invalid"
    assert log =~ message
    assert Audit.count() == 0
  end

  test "a write Postgres refuses is reported on the feed and the caller carries on" do
    refuse_audit_rows()

    log =
      capture_log(fn ->
        event = ActivityLog.error("backups", "Backup of Sonarr failed", %{deployment_id: 7})
        assert event.level == :error
      end)

    assert_receive {:activity_event, %{message: "Backup of Sonarr failed"}}
    assert_receive {:activity_event, %{level: :error, message: message}}

    assert message ==
             "Couldn't save to the activity history: backups.error: " <>
               "ERROR P0001 (raise_exception) audit refused"

    assert log =~ message
  end

  test "metadata that can't be stored at all raises in the caller" do
    assert_raise Protocol.UndefinedError, fn ->
      ActivityLog.info("deploy", "Sonarr deployed", %{owner: self()})
    end
  end

  test "a write that succeeds adds nothing to the feed" do
    ActivityLog.info("deploy", "Sonarr deployed", %{deployment_id: 7})

    assert_receive {:activity_event, %{message: "Sonarr deployed"}}
    refute_received {:activity_event, _}
    assert [%{action: "deploy.info", resource_id: 7}] = Audit.list_recent(10)
  end

  # Changed inside the test's sandbox transaction, so the trigger is rolled back with it.
  defp refuse_audit_rows do
    Repo.query!("""
    CREATE FUNCTION refuse_audit_row() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'audit refused';
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_audit_row BEFORE INSERT ON activity_logs
    FOR EACH ROW EXECUTE FUNCTION refuse_audit_row()
    """)
  end
end
