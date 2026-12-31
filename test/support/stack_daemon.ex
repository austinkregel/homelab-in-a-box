defmodule Homelab.StackDaemon do
  @moduledoc """
  A mocked daemon with HIAB in a container on the observability stack's network, for tests
  of the pages that install, use and unlink the stack. Needs Mox in global mode.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]
  import Homelab.Factory, only: [env_vars: 2, insert: 2]
  import Mox

  alias Homelab.Catalog.AppTemplate
  alias Homelab.Deployments.SpecBuilder
  alias Homelab.Mocks.DockerClient
  alias Homelab.Observability
  alias Homelab.Observability.{Stack, StackHttp, StackMember, StackRoles, Stacks}
  alias Homelab.Repo

  @self "a1b2c3d4e5f6"

  @doc """
  Sets the daemon up. Every POST that is not for a helper container is sent to the calling
  test as `{:posted, path}`. `upload` answers the writing of a configuration.
  """
  def start(upload \\ :ok) do
    test_pid = self()
    put_env(:docker_client, DockerClient)
    put_env(StackHttp, plug: {Req.Test, __MODULE__})
    Req.Test.set_req_test_to_shared()
    Req.Test.stub(__MODULE__, &Plug.Conn.resp(&1, 200, ~s({"data":{"result":[]}})))
    in_container(true)
    on_network(true)
    put_env(Observability, %{traces: nil, metrics: nil, logs: nil})

    stub(DockerClient, :get, fn path, _opts -> answer(path) end)

    stub(DockerClient, :post, fn
      "/containers/create", _body, _opts ->
        {:ok, %{"Id" => "helper"}}

      path, _body, _opts ->
        send(test_pid, {:posted, path})
        {:ok, ""}
    end)

    stub(DockerClient, :delete, fn _path, _opts -> {:ok, ""} end)
    stub(DockerClient, :upload_archive, fn _id, "/", _tar -> upload end)
    :ok
  end

  @doc "What the daemon answers a GET of `path` with, for a test that changes some of it."
  def answer("/info"),
    do: {:ok, %{"DockerRootDir" => "/data/docker", "Swarm" => %{"LocalNodeState" => "inactive"}}}

  # Not part of a swarm, as `/info` says: Docker answers 503 there.
  def answer("/services"),
    do: {:error, {:http_error, 503, %{"message" => "This node is not a swarm manager."}}}

  def answer("/networks/" <> _), do: {:ok, %{"Driver" => "bridge"}}
  def answer("/images/" <> _), do: {:ok, %{"Id" => "sha256:helper"}}

  def answer("/containers/#{@self}/json"),
    do: {:ok, %{"NetworkSettings" => %{"Networks" => networks()}}}

  def answer("/containers/json" <> _), do: {:ok, []}
  def answer(path), do: {:error, {:not_found, path}}

  defp networks do
    if Application.get_env(:homelab, __MODULE__)[:on_network],
      do: %{"homelab_tenant_observability" => %{}},
      else: %{}
  end

  @doc "The path HIAB restarts itself with."
  def restart_path, do: "/containers/#{@self}/restart"

  @doc "Whether HIAB is on the stack's network."
  def on_network(yes?), do: put_env(__MODULE__, on_network: yes?)

  @doc "Whether HIAB runs in a container."
  def in_container(yes?) do
    previous = System.get_env("HOSTNAME")
    System.put_env("HOSTNAME", if(yes?, do: @self, else: "workstation.local"))

    on_exit(fn ->
      if previous, do: System.put_env("HOSTNAME", previous), else: System.delete_env("HOSTNAME")
    end)
  end

  @doc "A stack with an app per role, as an install leaves it."
  def stack!(attrs \\ %{}) do
    tenant = insert(:tenant, name: "Observability", slug: "observability")
    stack = Repo.insert!(struct!(%Stack{tenant_id: tenant.id, retention_days: 30}, attrs))

    context = %{
      hosts:
        Map.new(
          StackRoles.all(),
          &{&1, SpecBuilder.service_name(tenant, struct!(AppTemplate, StackRoles.template(&1)))}
        ),
      retention_days: 30,
      docker_root: "/data/docker",
      grafana_domain: "grafana.example.test"
    }

    for role <- StackRoles.all() do
      template = insert(:app_template, StackRoles.template(role))

      deployment =
        insert(
          :deployment,
          role
          |> StackRoles.deployment(context)
          |> Map.merge(%{tenant: tenant, app_template: template, status: :running})
          |> Map.put(:env_vars, stack_env(role, context))
          |> Map.put_new(:domain, nil)
        )

      Repo.insert!(%StackMember{stack_id: stack.id, deployment_id: deployment.id, role: role})
    end

    Stacks.get()
  end

  defp stack_env(role, context) do
    role
    |> StackRoles.env(context)
    |> Map.merge(StackRoles.secrets(role))
    |> env_vars(origin: :platform)
  end

  @doc "Has HIAB send to `config` since it started."
  def sending(config), do: put_env(Observability, config)

  @doc "Sets an application environment value until the test ends."
  def put_env(key, value) do
    previous = Application.fetch_env(:homelab, key)
    Application.put_env(:homelab, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:homelab, key, value)
        :error -> Application.delete_env(:homelab, key)
      end
    end)
  end
end
