defmodule Homelab.Observability.DeliveryTest do
  @moduledoc """
  What is read back about the observability stack. `StackInstallDaemonTest` asks a real one
  the same questions.
  """
  use Homelab.DataCase, async: false

  import Homelab.Factory
  import Mox

  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability

  alias Homelab.Observability.{
    Delivery,
    Exporter,
    Stack,
    StackHttp,
    StackMember,
    StackRoles,
    Stacks
  }

  alias Homelab.Test.StubOtlpExporter

  setup :verify_on_exit!

  setup do
    Process.put(:docker_client, DockerClient)
    Application.put_env(:homelab, StackHttp, plug: {Req.Test, __MODULE__})
    on_exit(fn -> Application.delete_env(:homelab, StackHttp) end)
  end

  defp stack!(roles) do
    tenant = insert(:tenant, slug: "obs")
    stack = Repo.insert!(%Stack{tenant_id: tenant.id, retention_days: 30})

    for role <- roles do
      template = insert(:app_template, slug: StackRoles.template(role).slug)
      deployment = insert(:deployment, tenant: tenant, app_template: template, domain: nil)
      Repo.insert!(%StackMember{stack_id: stack.id, deployment_id: deployment.id, role: role})
    end

    Stacks.get()
  end

  defp answers(fun), do: Req.Test.stub(__MODULE__, fun)

  describe "signals/0" do
    setup do
      previous = Application.get_env(:homelab, Observability)
      url = "http://otlp-#{System.unique_integer([:positive])}.invalid/v1/metrics"
      Application.put_env(:homelab, Observability, %{traces: nil, metrics: url, logs: nil})

      on_exit(fn ->
        Exporter.reset_status(:metrics, url)

        if previous,
          do: Application.put_env(:homelab, Observability, previous),
          else: Application.delete_env(:homelab, Observability)
      end)

      %{url: url}
    end

    test "says of each signal where it goes and when it last got there", %{url: url} do
      assert %{metrics: %{url: ^url, status: nil, last_sent_at: nil}, traces: %{url: nil}} =
               Delivery.signals()

      outcomes = start_supervised!({Agent, fn -> [:ok] end})

      {:ok, state} =
        Exporter.init(%{
          signal: :metrics,
          url: url,
          inner: StubOtlpExporter,
          outcomes: outcomes,
          test_pid: self()
        })

      Exporter.export([1], :resource, state)

      assert %{metrics: %{status: :ok, last_sent_at: %DateTime{}}} = Delivery.signals()
    end
  end

  describe "log_coverage/0" do
    defp container(id, labels) do
      %{
        "Config" => %{"Labels" => %{"homelab.deployment_id" => id}},
        "HostConfig" => %{"LogConfig" => %{"Type" => "json-file", "Config" => labels}}
      }
    end

    @labelled %{"max-size" => "20m", "labels" => Enum.join(StackRoles.log_labels(), ",")}

    defp running(containers) do
      stub(DockerClient, :get, fn
        "/containers/json?filters=" <> filters, _ ->
          assert URI.decode_www_form(filters) =~ "homelab.deployment_id"
          {:ok, for({id, _} <- containers, do: %{"Id" => id})}

        "/containers/" <> rest, _ ->
          [id, "json"] = String.split(rest, "/")
          Map.new(containers)[id]
      end)
    end

    test "counts the running apps whose log lines name the space and the app" do
      running([
        {"a", {:ok, container("1", @labelled)}},
        {"b", {:ok, container("2", %{})}},
        {"c", {:ok, container("3", %{"labels" => "homelab.app"})}},
        {"d",
         {:ok, put_in(container("4", @labelled), ["HostConfig", "LogConfig", "Type"], "local")}}
      ])

      assert Delivery.log_coverage() == {:ok, %{running: 4, collected: 1}}
    end

    test "an app with several containers counts once, and only when all of them are collected" do
      running([
        {"a", {:ok, container("1", @labelled)}},
        {"b", {:ok, container("1", %{})}},
        {"c", {:ok, container("2", @labelled)}},
        {"d", {:ok, container("2", @labelled)}}
      ])

      assert Delivery.log_coverage() == {:ok, %{running: 2, collected: 1}}
    end

    test "a container removed in the meantime is not running" do
      running([{"a", {:ok, container("1", @labelled)}}, {"b", {:error, {:not_found, "b"}}}])
      assert Delivery.log_coverage() == {:ok, %{running: 1, collected: 1}}
    end

    test "a daemon that does not answer is an error" do
      stub(DockerClient, :get, fn _, _ -> {:error, {:connection_error, :econnrefused}} end)
      assert Delivery.log_coverage() == {:error, {:connection_error, :econnrefused}}
    end
  end

  describe "newest_log_line/1" do
    test "asks VictoriaLogs for the newest line of any app" do
      stack = stack!([:logs])

      answers(fn conn ->
        assert {conn.host, conn.port} == {"homelab_obs_victoria-logs", 9428}
        assert conn.request_path == "/select/logsql/query"
        assert Plug.Conn.fetch_query_params(conn).query_params["query"] =~ "homelab.app"
        Plug.Conn.resp(conn, 200, ~s({"newest":"2026-12-19T10:00:02.5Z"}\n))
      end)

      assert {:ok, at} = Delivery.newest_log_line(stack)
      assert DateTime.truncate(at, :second) == ~U[2026-12-19 10:00:02Z]
    end

    test "no line in the last hour is nil" do
      stack = stack!([:logs])

      for body <- ["", ~s({"newest":""}\n)] do
        answers(&Plug.Conn.resp(&1, 200, body))
        assert Delivery.newest_log_line(stack) == {:ok, nil}
      end
    end

    test "an answer that is not a result is an error" do
      stack = stack!([:logs])
      answers(&Plug.Conn.resp(&1, 200, "<html>"))
      assert {:error, "VictoriaLogs answered" <> _} = Delivery.newest_log_line(stack)
    end
  end

  describe "newest_container_sample/1" do
    test "asks VictoriaMetrics when a container was last measured" do
      stack = stack!([:metrics])

      answers(fn conn ->
        assert {conn.host, conn.port} == {"homelab_obs_victoria-metrics", 8428}

        Plug.Conn.resp(
          conn,
          200,
          ~s({"status":"success","data":{"result":[{"metric":{},"value":[1,"1797674402.5"]}]}})
        )
      end)

      assert Delivery.newest_container_sample(stack) ==
               {:ok, DateTime.from_unix!(1_797_674_402)}
    end

    test "no measurement in the last hour is nil" do
      stack = stack!([:metrics])
      answers(&Plug.Conn.resp(&1, 200, ~s({"data":{"result":[]}})))
      assert Delivery.newest_container_sample(stack) == {:ok, nil}
    end
  end

  describe "a stack that cannot be asked" do
    test "is said to be deleted, not to answer, or what it answered" do
      stack = stack!([:metrics])

      assert Delivery.newest_log_line(stack) == {:error, "VictoriaLogs was deleted"}

      answers(&Req.Test.transport_error(&1, :econnrefused))

      assert Delivery.newest_container_sample(stack) ==
               {:error, "VictoriaMetrics does not answer: connection refused"}

      answers(&Plug.Conn.resp(&1, 503, "busy"))
      assert Delivery.unreachable(stack, :metrics) == "VictoriaMetrics answered 503"
      assert Delivery.unreachable(stack, :logs) == "VictoriaLogs was deleted"

      answers(&Plug.Conn.resp(&1, 200, "OK"))
      assert Delivery.unreachable(stack, :metrics) == nil
    end
  end
end
