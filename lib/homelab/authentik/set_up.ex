defmodule Homelab.Authentik.SetUp do
  @moduledoc """
  Sets up the Authentik a release installs and has HIAB use it, in parts, each a
  `:set_up_authentik` step whose handle names it:

    * `address` - waits until Authentik answers at its address with a certificate browsers
      trust, for everything after it goes through there
    * `access` - makes HIAB's account with the first token, and the property mapping for
      email, which that account may not make
    * `worker` - starts the worker again without the variables of the first token, which it
      would otherwise make again
    * `first_token` - deletes the first token
    * `client` - makes HIAB's own client, and reads which issuer its document names
    * `forward_auth` - makes the provider that checks the apps on SSO
    * `use` - has HIAB use this Authentik. HIAB's sign-in moves once somebody has signed in
      there, see `Homelab.SignInProvider.confirm/3`

  Until the last one, what the parts made is an encrypted setting of its own, and HIAB uses
  nothing of it. An install that fails is deleted whole, so only that setting, what `use` did
  and the worker's second container are taken back here.
  """

  @behaviour Homelab.Deployments.ReleaseStep.Handler

  alias Homelab.Authentik.Roles
  alias Homelab.{Config, Deployments, Settings, SignInProvider}
  alias Homelab.Deployments.Environment
  alias Homelab.Deployments.ReleaseSteps.{DeployContainer, VerifyPublicUrl}
  alias Homelab.SignInProviders.{Authentik, Http}

  # An empty database takes Authentik minutes to fill on a slow disk, and a certificate for a
  # name that is new to DNS takes as long as that name takes to spread.
  @await_health_ms 600_000
  @address_ms 600_000

  @doc "The `c:Homelab.CuratedStack.release/1` of an install."
  @spec release(%{atom() => Deployments.Deployment.t()}) :: keyword()
  def release(%{worker: worker}) do
    [
      await_health_ms: @await_health_ms,
      set_up: [
        step("address"),
        step("access", %{"worker_id" => worker.id}),
        step("worker", %{"deployment_id" => worker.id}),
        %{
          stage: :setup,
          type: :await_health,
          resource_handle: %{"deployment_id" => worker.id}
        },
        step("first_token"),
        step("client"),
        step("forward_auth"),
        step("use")
      ]
    ]
  end

  defp step(part, handle \\ %{}) do
    %{stage: :setup, type: :set_up_authentik, resource_handle: Map.put(handle, "part", part)}
  end

  @impl true
  def run(%{resource_handle: %{"part" => part} = handle} = step, ctx) do
    case part(part, step, ctx) do
      :ok -> {:ok, handle}
      {:ok, made} -> {:ok, Map.merge(handle, made)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp part("address", step, ctx) do
    timeout = Application.get_env(:homelab, :set_up_authentik_address_ms, @address_ms)
    step = put_in(step.resource_handle["timeout_ms"], timeout)

    with {:error, {:url_unreachable, domain, reason}} <- VerifyPublicUrl.run(step, ctx),
         do: {:error, "#{domain} did not become reachable: #{unreachable(reason)}"}
  end

  defp part("access", %{resource_handle: %{"worker_id" => worker}}, ctx) do
    {:ok, env} = Environment.values(worker)
    %{password: password, token: token} = Roles.first_variables()
    address = "https://#{ctx.deployment.domain}"
    # The same one at every try, for what an earlier one made has it.
    mark = Authentik.mark(env[token])
    first = %{"address" => address, "token" => env[token], "mark" => mark}

    patiently(fn ->
      with {:ok, own} <- Authentik.make_account(first),
           {:ok, mapping, _made?} <- Authentik.ensure_email_mapping(first),
           {:ok, defaults} <- Authentik.defaults(first),
           access =
             Map.merge(defaults, %{
               "address" => address,
               "token" => own,
               "mark" => mark,
               "email_mapping" => mapping
             }),
           {:ok, status} <- Authentik.status(access) do
        keep(ctx, %{
          "access" => access,
          "version" => status.version,
          "emails_verified" => status.emails_verified?,
          "first_token" => env[token],
          "admin_password" => env[password]
        })
      end
    end)
  end

  defp part("worker", %{resource_handle: %{"deployment_id" => id}} = step, ctx) do
    {:ok, _count} = Environment.delete_platform(id, Map.values(Roles.first_variables()))
    DeployContainer.run(step, ctx)
  end

  defp part("first_token", _step, ctx) do
    %{"access" => access, "first_token" => token} = made(ctx)
    first = %{"address" => access["address"], "token" => token}
    patiently(fn -> Authentik.delete_first_token(first) end)
  end

  defp part("client", _step, ctx) do
    create = fn access ->
      Authentik.create_client(access, SignInProvider.client_spec(made(ctx)["emails_verified"]))
    end

    with :ok <- make(ctx, "client", create),
         do: patiently(fn -> name_issuer(ctx, made(ctx)) end)
  end

  defp part("forward_auth", _step, ctx),
    do: make(ctx, "forward_auth", &SignInProvider.make_forward_auth(Authentik, &1))

  defp part("use", _step, ctx) do
    with :ok <- SignInProvider.alone(fn -> use_it(SignInProvider.current(), ctx) end),
         :ok <- forget(ctx) do
      {count, refused} = SignInProvider.redeploy_apps()
      {:ok, %{"redeployed" => count, "not_redeployed" => Enum.map(refused, &elem(&1, 0).id)}}
    else
      {:error, reason} -> {:error, describe(reason)}
    end
  end

  defp name_issuer(ctx, made) do
    with {:ok, client} <- SignInProvider.name_issuer(made["client"]),
         do: keep(ctx, %{made | "client" => client})
  end

  defp use_it(nil, ctx) do
    ctx
    |> made()
    |> Map.take(~w(access version emails_verified admin_password client forward_auth))
    |> Map.merge(%{
      "kind" => Authentik.driver_id(),
      "deployment_id" => ctx.deployment.id,
      "installed_by" => ctx.release.plan["installed_by"]
    })
    |> SignInProvider.use_provider()
  end

  # An attempt before this one got as far as that.
  defp use_it(%{"deployment_id" => id}, %{deployment: %{id: id}}), do: :ok
  defp use_it(_another, _ctx), do: {:error, :linked}

  # An attempt before this one may have made it already.
  defp make(ctx, what, fun) do
    made = made(ctx)

    if made[what], do: :ok, else: patiently(fn -> make_and_keep(ctx, made, what, fun) end)
  end

  defp make_and_keep(ctx, made, what, fun) do
    with {:ok, object} <- fun.(made["access"]), do: keep(ctx, Map.put(made, what, object))
  end

  # Authentik answers 502 to 504 for moments after it started, and its worker is still busy.
  # What it refuses stays refused.
  defp patiently(fun) do
    patience = Application.get_env(:homelab, :set_up_authentik_patience_ms, 120_000)
    patiently(fun, System.monotonic_time(:millisecond) + patience)
  end

  defp patiently(fun, deadline) do
    with {:error, problem} <- fun.() do
      if Http.answer_lost?(problem) and System.monotonic_time(:millisecond) < deadline do
        Process.sleep(Application.get_env(:homelab, :set_up_authentik_interval_ms, 3_000))
        patiently(fun, deadline)
      else
        {:error, describe(problem)}
      end
    end
  end

  defp describe(reason), do: SignInProvider.describe(reason, Roles.name())

  # -- what the parts made so far --

  defp made(ctx), do: ctx |> setting() |> Settings.get() |> Jason.decode!()

  defp keep(ctx, made),
    do: Settings.put_all([{setting(ctx), Jason.encode!(made), encrypt: true, category: "auth"}])

  defp forget(ctx), do: Settings.put_all([{:delete, setting(ctx)}])

  # Of this install only, for what another one made is another Authentik's.
  defp setting(%{deployment: %{id: id}}), do: "auth_provider_install:#{id}"

  @impl true
  def compensate(%{resource_handle: %{"part" => "access"}}, ctx), do: forget(ctx)

  def compensate(
        %{resource_handle: %{"part" => "worker", "external_id" => id, "deployment_id" => worker}},
        _ctx
      ) do
    with :ok <- Config.orchestrator().undeploy(id),
         {:ok, _} <-
           worker
           |> Deployments.get_deployment!()
           |> Deployments.update_deployment(%{status: :stopped, external_id: nil}),
         do: :ok
  end

  def compensate(%{resource_handle: %{"part" => "use"}}, ctx),
    do: SignInProvider.alone(fn -> stop_using(SignInProvider.current(), ctx.deployment.id) end)

  def compensate(_step, _ctx), do: :ok

  defp stop_using(%{"deployment_id" => id} = provider, id) do
    if SignInProvider.active?(provider),
      do: {:error, "HIAB signs people in at this Authentik, so it was not removed"},
      else: SignInProvider.unlink(leave: true)
  end

  defp stop_using(_none_or_another, _id), do: :ok

  # -- words --

  @doc "What a part is about, for the page that shows the release."
  @spec label(String.t()) :: String.t()
  def label("address"), do: "its address"
  def label("access"), do: "HIAB's account"
  def label("worker"), do: "the worker without the first token"
  def label("first_token"), do: "the first token"
  def label("client"), do: "HIAB's sign-in client"
  def label("forward_auth"), do: "forward auth"
  def label("use"), do: "HIAB's provider"

  defp unreachable(:certificate_pending), do: "there is no certificate for it yet."

  defp unreachable({:certificate_does_not_cover, _domain}),
    do: "the certificate served there is for another name."

  defp unreachable({:tls_handshake_failed, reason}),
    do: "nothing answers over HTTPS (#{inspect(reason)})."

  defp unreachable({:holding, _state}), do: "Traefik has no route to Authentik."

  defp unreachable({:request_failed, reason}),
    do: "Authentik does not answer there (#{inspect(reason)})."
end
