defmodule Homelab.Networking.TlsObserverEdgesTest do
  @moduledoc """
  What `TlsObserver` records when its writes meet another check of the same domain, a
  domain deleted while its handshake was open, or a write the database refuses.

  Handshakes are held open with `TlsProbeStub`'s `{:held, test, result}`, so the order of
  two checks is set by the test rather than by timing.

  `async: false`: the probe's staged answer is global app env, and the observer's tasks
  share the test's sandbox connection.
  """
  use Homelab.DataCase, async: false

  import ExUnit.CaptureLog
  import Homelab.Factory

  alias Homelab.Networking.{Domain, TlsObserver, TlsProbeStub}

  setup do
    previous = Application.get_env(:homelab, :tls_probe_result, :healthy)
    on_exit(fn -> Application.put_env(:homelab, :tls_probe_result, previous) end)
    :ok
  end

  defp stage(staged), do: Application.put_env(:homelab, :tls_probe_result, staged)

  defp reload(domain), do: Repo.get!(Domain, domain.id)

  defp days_from_now(days),
    do: DateTime.utc_now() |> DateTime.add(days, :day) |> DateTime.truncate(:second)

  describe "two checks of the same domain" do
    test "a handshake that started before another and finished after it does not overwrite it" do
      # Unlike either check's reading, so each write changes every column it records.
      domain =
        insert(:domain,
          fqdn: "race.example.org",
          tls_status: :failed,
          tls_expires_at: days_from_now(-2),
          tls_observed_status: :expired
        )

      test = self()
      stage(%{"race.example.org" => {:held, test, :healthy}})

      recheck = Task.async(fn -> TlsObserver.observe_fqdns(["race.example.org"]) end)
      assert_receive {:tls_probe_held, "race.example.org", older}
      held_at = DateTime.utc_now()

      stage(%{"race.example.org" => :self_signed})
      capture_log(fn -> TlsObserver.observe_all() end)
      newer = reload(domain)

      send(older, :release_tls_probe)
      outcomes = Task.await(recheck)

      reloaded = reload(domain)
      assert reloaded.tls_observed_status == :self_signed
      assert reloaded.tls_issuer == "TRAEFIK DEFAULT CERT"
      assert reloaded.tls_status == :failed
      assert reloaded.tls_expires_at == newer.tls_expires_at
      assert reloaded.tls_checked_at == newer.tls_checked_at

      assert %{"race.example.org" => %{recorded: :superseded, renewed?: false}} = outcomes
      # The newer pass's time is when its handshake started, which was after the older
      # one was already held.
      assert DateTime.compare(reloaded.tls_checked_at, held_at) == :gt
    end

    test "records when the handshake started, not when it was written" do
      domain = insert(:domain, fqdn: "slow.example.org", tls_status: :pending)

      test = self()
      stage(%{"slow.example.org" => {:held, test, :healthy}})

      check = Task.async(fn -> TlsObserver.observe_fqdns(["slow.example.org"]) end)
      assert_receive {:tls_probe_held, "slow.example.org", probe}
      released_at = DateTime.utc_now()
      send(probe, :release_tls_probe)
      outcomes = Task.await(check)

      assert DateTime.compare(reload(domain).tls_checked_at, released_at) == :lt
      assert %{"slow.example.org" => %{recorded: :ok}} = outcomes
    end

    test "decides the status from the row as it is when written, not as it was listed" do
      domain = insert(:domain, fqdn: "listed.example.org", tls_status: :pending)

      test = self()

      # A re-check's handshake starts first and sees a valid certificate.
      stage(%{"listed.example.org" => {:held, test, :healthy}})
      recheck = Task.async(fn -> TlsObserver.observe_fqdns(["listed.example.org"]) end)
      assert_receive {:tls_probe_held, "listed.example.org", first}

      # The pass lists the row while it is still pending, then its own handshake finds
      # Traefik's default certificate.
      stage(%{"listed.example.org" => {:held, test, :self_signed}})
      pass = Task.async(fn -> TlsObserver.observe_all() end)
      assert_receive {:tls_probe_held, "listed.example.org", second}

      send(first, :release_tls_probe)
      recheck_outcomes = Task.await(recheck)
      assert reload(domain).tls_status == :active

      log =
        capture_log([level: :error], fn ->
          send(second, :release_tls_probe)
          send(self(), {:pass_outcomes, Task.await(pass)})
        end)

      # The row the pass listed was pending, which would keep it pending. By the time
      # it wrote, the domain had served a valid certificate, so it has lost one.
      reloaded = reload(domain)
      assert reloaded.tls_observed_status == :self_signed
      assert reloaded.tls_status == :failed
      assert log =~ "listed.example.org is not serving a valid certificate"

      assert %{"listed.example.org" => %{recorded: :ok}} = recheck_outcomes
      assert_received {:pass_outcomes, %{"listed.example.org" => %{recorded: :ok}}}
    end

    test "counts a renewal once when two checks see the same renewed certificate" do
      renewed = days_from_now(80)

      domain =
        insert(:domain,
          fqdn: "renewal.example.org",
          tls_status: :active,
          tls_expires_at: days_from_now(10),
          tls_observed_status: :valid
        )

      served = {:ok, %{TlsProbeStub.healthy("renewal.example.org") | not_after: renewed}}
      test = self()

      stage(%{"renewal.example.org" => {:held, test, served}})
      first = Task.async(fn -> TlsObserver.observe_fqdns(["renewal.example.org"]) end)
      assert_receive {:tls_probe_held, "renewal.example.org", first_probe}

      second = Task.async(fn -> TlsObserver.observe_all() end)
      assert_receive {:tls_probe_held, "renewal.example.org", second_probe}

      send(first_probe, :release_tls_probe)
      assert %{"renewal.example.org" => %{renewed?: true}} = Task.await(first)

      send(second_probe, :release_tls_probe)
      second_outcomes = Task.await(second)

      # The first write already recorded this expiry, so the second saw no renewal.
      assert %{"renewal.example.org" => %{renewed?: false}} = second_outcomes
      assert %{"renewal.example.org" => %{recorded: :ok}} = second_outcomes

      assert reload(domain).tls_expires_at == renewed
    end
  end

  describe "a domain deleted while its handshake was open" do
    test "is skipped, and every other domain is still recorded" do
      deleted = insert(:domain, fqdn: "deleted.example.org", tls_status: :active)
      kept = insert(:domain, fqdn: "kept.example.org", tls_status: :pending)

      test = self()
      stage(%{"deleted.example.org" => {:held, test, :healthy}})

      pass = Task.async(fn -> TlsObserver.observe_all() end)
      assert_receive {:tls_probe_held, "deleted.example.org", probe}

      Repo.delete!(deleted)
      send(probe, :release_tls_probe)

      assert %{
               "deleted.example.org" => %{recorded: :deleted, renewed?: false},
               "kept.example.org" => %{recorded: :ok}
             } = Task.await(pass)

      assert reload(kept).tls_observed_status == :valid
      assert Repo.get(Domain, deleted.id) == nil
    end

    test "is skipped by a re-check too" do
      deleted = insert(:domain, fqdn: "gone-recheck.example.org", tls_status: :pending)

      test = self()
      stage(%{"gone-recheck.example.org" => {:held, test, :self_signed}})

      recheck = Task.async(fn -> TlsObserver.observe_fqdns(["gone-recheck.example.org"]) end)
      assert_receive {:tls_probe_held, "gone-recheck.example.org", probe}

      Repo.delete!(deleted)
      send(probe, :release_tls_probe)

      assert %{"gone-recheck.example.org" => %{recorded: :deleted}} = Task.await(recheck)
    end
  end

  describe "a write that fails" do
    test "a changeset the row refuses is a failure named for that domain" do
      bad = insert(:domain, fqdn: "refused.example.org", tls_status: :pending)
      fine = insert(:domain, fqdn: "fine.example.org", tls_status: :pending)

      stage(%{
        "refused.example.org" =>
          {:ok, %{TlsProbeStub.healthy("refused.example.org") | status: :revoked}}
      })

      log =
        capture_log([level: :error], fn ->
          send(self(), {:outcomes, TlsObserver.observe_all()})
        end)

      assert_received {:outcomes, outcomes}

      assert %{recorded: {:error, %Ecto.Changeset{} = changeset}} =
               outcomes["refused.example.org"]

      assert {:tls_observed_status, _} = List.keyfind(changeset.errors, :tls_observed_status, 0)
      assert log =~ "could not record refused.example.org: Tls observed status is invalid"

      assert TlsObserver.write_failures(outcomes) ==
               [{"refused.example.org", "Tls observed status is invalid"}]

      assert reload(bad).tls_observed_status == nil
      assert reload(fine).tls_observed_status == :valid
    end

    test "a write the database refuses is a failure named for that domain" do
      bad = insert(:domain, fqdn: "refused-db.example.org", tls_status: :pending)
      fine = insert(:domain, fqdn: "fine2.example.org", tls_status: :pending)

      refuse_domain_updates("refused-db.example.org")
      stage(:healthy)

      log =
        capture_log([level: :error], fn ->
          send(self(), {:outcomes, TlsObserver.observe_all()})
        end)

      assert_received {:outcomes, outcomes}

      assert %{recorded: {:error, %Postgrex.Error{}}} = outcomes["refused-db.example.org"]
      assert log =~ "could not record refused-db.example.org"

      assert [{"refused-db.example.org", reason}] = TlsObserver.write_failures(outcomes)
      assert reason =~ "domain write refused"

      assert reload(bad).tls_observed_status == nil
      assert reload(fine).tls_observed_status == :valid
    end
  end

  describe "a certificate with long names" do
    test "an issuer and a matched name longer than 255 characters are recorded" do
      domain = insert(:domain, fqdn: "longnames.example.org", tls_status: :pending)

      # Neither has a length limit in X.509.
      issuer =
        "CN=Example Organization Validation Secure Server Certification Authority 2026, " <>
          "OU=Certificate Services for Internal and Partner Infrastructure, " <>
          "OU=Issued under the Example Group Public Key Infrastructure Policy, " <>
          "O=Example Holdings International Limited Liability Company, " <>
          "L=Saint Petersburg, ST=Florida, C=US"

      matched_name = String.duplicate("a", 63) <> "." <> String.duplicate("b", 250)

      stage(%{
        "longnames.example.org" =>
          {:ok,
           %{
             TlsProbeStub.healthy("longnames.example.org")
             | issuer: issuer,
               matched_name: matched_name
           }}
      })

      assert %{"longnames.example.org" => %{recorded: :ok}} = TlsObserver.observe_all()

      recorded = reload(domain)
      assert String.length(issuer) > 255
      assert recorded.tls_issuer == issuer
      assert recorded.tls_matched_name == matched_name
      assert recorded.tls_observed_status == :valid
    end
  end

  # Changed inside the test's sandbox transaction, so the trigger is rolled back with it.
  defp refuse_domain_updates(fqdn) do
    Repo.query!("""
    CREATE FUNCTION refuse_domain_update() RETURNS trigger AS $$
    BEGIN
      IF NEW.fqdn = '#{fqdn}' THEN
        RAISE EXCEPTION 'domain write refused';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_domain_update BEFORE UPDATE ON domains
    FOR EACH ROW EXECUTE FUNCTION refuse_domain_update()
    """)
  end
end
