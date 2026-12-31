defmodule Homelab.Networking.CloudflareRemovalTest do
  @moduledoc """
  Removing an app's records with the real Cloudflare driver, when Cloudflare answers 404 for
  the id HIAB stored.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory

  alias Homelab.DnsProviders.Cloudflare
  alias Homelab.{Networking, Settings}

  setup do
    bypass = Bypass.open()
    provider = Application.get_env(:homelab, :public_dns_provider)
    Application.put_env(:homelab, :public_dns_provider, Cloudflare)
    Application.put_env(:homelab, Cloudflare, base_url: "http://localhost:#{bypass.port}")

    on_exit(fn ->
      Application.put_env(:homelab, :public_dns_provider, provider)
      Application.delete_env(:homelab, Cloudflare)
    end)

    Settings.init_cache()
    Settings.set("cloudflare_api_token", "cf-test-token")

    deployment = insert(:deployment, domain: "app.example.com")

    record =
      insert(:dns_record,
        dns_zone: insert(:dns_zone, name: "example.com", provider_zone_id: "zone_123"),
        deployment: deployment,
        name: "app",
        value: "203.0.113.5",
        scope: :public,
        provider_record_id: "rec_old"
      )

    answer(bypass, "DELETE", "rec_old", 404, %{
      "success" => false,
      "errors" => [%{"code" => 81_044, "message" => "Record does not exist."}]
    })

    %{bypass: bypass, deployment: deployment, record: record}
  end

  defp answer(bypass, method, path, status, body) do
    path = Path.join("/zones/zone_123/dns_records", path)

    Bypass.expect_once(bypass, method, path, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.resp(status, Jason.encode!(body))
    end)
  end

  defp listed(records), do: %{"result" => records, "result_info" => %{"total_pages" => 1}}

  test "a record that is not in the zone is gone", context do
    answer(context.bypass, "GET", "", 200, listed([]))

    assert Networking.cleanup_deployment_dns_records(context.deployment.id) == :ok
    assert Networking.get_dns_record(context.record.id) == {:error, :not_found}
  end

  test "a record that is in the zone under another id is deleted there", context do
    there = %{
      "id" => "rec_new",
      "name" => "app.example.com",
      "type" => "A",
      "content" => "203.0.113.5",
      "ttl" => 300
    }

    answer(context.bypass, "GET", "", 200, listed([there]))
    answer(context.bypass, "DELETE", "rec_new", 200, %{"result" => %{"id" => "rec_new"}})

    assert Networking.cleanup_deployment_dns_records(context.deployment.id) == :ok
    assert Networking.get_dns_record(context.record.id) == {:error, :not_found}
  end
end
