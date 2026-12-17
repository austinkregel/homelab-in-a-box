defmodule Homelab.Behaviours.Orchestrator do
  @moduledoc """
  Behaviour for container orchestrators (Docker Swarm, K8s, etc.).

  Implementations translate orchestrator-agnostic service specs into
  platform-specific API calls. Each driver must declare its identity
  via `driver_id/0`, `display_name/0`, and `description/0`.
  """

  @type service_id :: String.t()

  @type service_spec :: %{
          :service_name => String.t(),
          :image => String.t(),
          :env => map(),
          :volumes => [map()],
          :network => String.t(),
          :labels => map(),
          :replicas => pos_integer(),
          :memory_limit => pos_integer(),
          :cpu_limit => pos_integer(),
          :tenant_id => String.t(),
          :deployment_id => String.t(),
          optional(:bridge_networks) => [String.t()],
          optional(:ports) => [map()],
          optional(:service_mode) => boolean(),
          optional(:health_check) => map() | nil,
          # A normalized `Homelab.Deployments.GpuSpec`. Each driver satisfies it with
          # its OWN mechanism -- Engine passes the device directly, Swarm can only
          # reserve a generic resource and let a runtime hook do the injection -- so
          # this stays vendor-intent, not an API payload.
          optional(:gpu) => map() | nil,
          optional(:network_aliases) => [String.t()],
          optional(:command) => [String.t()] | nil,
          optional(:entrypoint) => [String.t()] | nil,
          optional(:user) => String.t() | nil
        }

  @type service_status :: %{
          :id => service_id(),
          :name => String.t(),
          :state => :running | :stopped | :failed | :pending,
          :replicas => non_neg_integer(),
          :image => String.t(),
          :labels => map(),
          optional(:health) => :healthy | :unhealthy | :starting | :none
        }

  @callback driver_id() :: String.t()
  @callback display_name() :: String.t()
  @callback description() :: String.t()

  @callback deploy(service_spec()) :: {:ok, service_id()} | {:error, term()}
  @callback undeploy(service_id()) :: :ok | {:error, term()}

  @doc """
  Puts the spec's image on the host — the same pull `deploy/1` starts with, and with
  the same meaning when it fails (`Homelab.Deployments.ImageOrigin`). For a caller that
  has to do something irreversible to a running container before it can deploy, so the
  image is known to be there first.

  Reads only `:image` and `:image_source`, so a full service spec or
  `SpecBuilder.image_spec/1` will do.
  """
  @callback pull(%{
              required(:image) => String.t(),
              optional(:image_source) => term(),
              optional(atom()) => term()
            }) :: :ok | {:error, term()}

  @doc """
  Grants external reachability by attaching the WORKLOAD to the shared ingress
  network — the one Traefik resolves backends on. Called only after the deployment
  is verified ready. Idempotent.

  These two used to take a NETWORK name, and were handed `homelab_<tenant>_<app>_net`
  — a per-deployment network nothing is ever attached to (`SpecBuilder`'s moduledoc
  calls it vestigial). Connecting and disconnecting Traefik from an empty network
  changes nothing, so the reconciler's ingress invariant, its "route severed" alerts
  and `PublishIngress.compensate/2` all reported success having done nothing: Traefik
  kept routing to unhealthy apps and to rolled-back releases.

  Traefik discovers a backend by the container's IP on the network named in its
  `traefik.docker.network` label, so the container's MEMBERSHIP of that network is
  what actually decides reachability. That is what these now operate on.

  The NETWORK stays a parameter rather than becoming a constant inside the driver. It
  is whatever that label names, and a workload is routinely on several networks at
  once — its private tenant network, the ingress network, and anything the operator has
  multi-homed it onto. Hardcoding one name would make a second ingress, or a workload
  reached over a different private network, inexpressible.

  Not every routed deployment can be attached, either: a container living in ANOTHER
  container's network namespace has no endpoint of its own, and the daemon rejects the
  connect outright. Its route is served by its donor. `Deployments.publish_deployment/1`
  is what knows the difference.
  """
  @callback publish(service_id(), network :: String.t()) :: :ok | {:error, term()}

  @doc """
  Revokes external reachability by detaching the workload from the given network.
  Idempotent — detaching something already detached is a no-op.

  Detaches from THAT network only. A routed workload is multi-homed, and severing its
  public route must not cut it off from its own datastores.
  """
  @callback unpublish(service_id(), network :: String.t()) :: :ok | {:error, term()}
  @callback update(service_id(), service_spec()) :: :ok | {:error, term()}
  @callback restart(service_id()) :: :ok | {:error, term()}
  @callback list_services() :: {:ok, [service_status()]} | {:error, term()}
  @callback get_service(service_id()) :: {:ok, service_status()} | {:error, term()}
  @callback health_check(service_id()) :: {:ok, :healthy | :unhealthy} | {:error, term()}
  @callback logs(service_id(), opts :: keyword()) ::
              {:ok, [Homelab.Docker.LogLine.t()]} | {:error, term()}
  @callback stats(service_id()) :: {:ok, map()} | {:error, term()}

  @type network :: %{name: String.t(), driver: String.t(), labels: map()}
  @type volume :: %{name: String.t(), driver: String.t(), labels: map()}

  @doc "Lists the Docker networks available for wiring workloads to."
  @callback list_networks() :: {:ok, [network()]} | {:error, term()}

  @doc "Lists the Docker volumes available for mounting into workloads."
  @callback list_volumes() :: {:ok, [volume()]} | {:error, term()}
end
