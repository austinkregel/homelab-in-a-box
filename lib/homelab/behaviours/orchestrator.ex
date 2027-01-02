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
          # Called while a deploy waits on the orchestrator, with what the orchestrator
          # says is holding it up each time that changes, and with nil once nothing is.
          optional(:on_wait) => (String.t() | nil -> term()),
          optional(:network_aliases) => [String.t()],
          optional(:command) => [String.t()] | nil,
          optional(:entrypoint) => [String.t()] | nil,
          optional(:user) => String.t() | nil,
          # The id of the workload the deployment has now. Docker Engine replaces it even
          # when it runs under another name, which it does once the slug of its space was
          # changed. Docker Swarm cannot rename a service and does not read it.
          optional(:replaces) => String.t() | nil,
          # The record of this deployment's previous version, set aside (`set_aside/1`).
          # The deploy leaves that version for the caller to remove or reinstate: Docker
          # Engine creates the new container on the free name, and Docker Swarm posts the
          # update once, even when the deploy is run again after a crash.
          optional(:set_aside) => set_aside_record(),
          # How many times Docker Engine may start the new container again before a replace
          # gives up on it (`Access.restarts_allowed/1`). Docker Swarm's updater decides
          # that by itself.
          optional(:restarts_allowed) => pos_integer() | nil,
          # How long a deploy beside a version set aside waits for the new container to be
          # up, in milliseconds, or false not to wait. Docker Swarm's updater decides that
          # by itself and does not read it.
          optional(:await_up) => pos_integer() | false,
          # The id `pull/1` returned when this deploy's release pulled `:image`. Docker
          # Engine deploys that image without pulling again, and fails the deploy if
          # `:image` names a different image by then. Docker Swarm runs the service on
          # the digest that pull resolved.
          optional(:image_id) => String.t(),
          # `:image_id` came from `running_image/2`: the deploy keeps the image the
          # workload runs. Docker Engine then deploys it even when `:image` names a
          # different one by now.
          optional(:keep_image) => boolean()
        }

  @type service_status :: %{
          :id => service_id(),
          :name => String.t(),
          # `:restarting`: it exited, and Docker Engine is waiting to start it again.
          # `list_services/0` reports it; `get_service/1` reports such a container as
          # `:running` with no `:started_at`, as the daemon does.
          :state => :running | :stopped | :failed | :pending | :restarting,
          :replicas => non_neg_integer(),
          :image => String.t(),
          :labels => map(),
          optional(:health) => :healthy | :unhealthy | :starting | :none,
          # When the latest of its current runs started; nil when none runs, or when the
          # driver cannot tell. `AwaitHealth.up?/3` counts the time from it.
          optional(:started_at) => DateTime.t() | nil,
          # One term per run going now (a container's start, a Swarm task), the same term
          # for as long as that run lasts and never again for another: a restart ends a
          # run and begins a new one.
          optional(:runs) => [term()],
          # Docker Engine, from `list_services/0`: the names of the networks the container is
          # attached to, or will be once it is started.
          optional(:networks) => [String.t()],
          # Docker Engine: the id of the container whose network this one was created to use,
          # or nil for one with a network of its own.
          optional(:network_of) => String.t() | nil,
          # Docker Engine: what a container that is not running exited with.
          optional(:exit_code) => non_neg_integer() | nil,
          # Docker Engine, from `get_service/1`: how often the restart policy has started
          # the container again since someone last started it.
          optional(:restarts) => non_neg_integer()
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

  Returns what identifies the image pulled, which a caller that pulled passes to
  `deploy/1` as the spec's `:image_id`: on Docker Engine the id of the image now on the
  host under `:image`; on Docker Swarm `:image` pinned to the digest the pull resolved
  (`name:tag@sha256:…`), which every node can pull, or the image's id on this host for
  an image no registry serves.

  Reads only `:image` and `:image_source`, so a full service spec or
  `SpecBuilder.image_spec/1` will do.
  """
  @callback pull(%{
              required(:image) => String.t(),
              optional(:image_source) => term(),
              optional(atom()) => term()
            }) :: {:ok, image_id :: String.t()} | {:error, term()}

  @doc """
  What identifies the image a workload runs, in the form `pull/1` returns, for a release
  that replaces a container without changing its version. `:other_image` when the workload
  was not created from `image`, or when nothing on this host says which image it runs.
  `{:error, :not_found}` when there is no such workload.
  """
  @callback running_image(service_id(), image :: String.t()) ::
              {:ok, image_id :: String.t()} | :other_image | {:error, term()}

  @doc """
  Grants external reachability by attaching the WORKLOAD to the network Traefik
  resolves it on, its route network (`Deployments.RouteNetwork`). Idempotent.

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
  once — its private tenant network, its route network, and anything the operator has
  multi-homed it onto.

  Not every routed deployment can be attached, either: a container living in ANOTHER
  container's network namespace has no endpoint of its own, and the daemon rejects the
  connect outright. Its route is served by its donor. `Deployments.publish_deployment/2`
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
  @callback restart(service_id()) :: :ok | {:error, term()}
  @callback list_services() :: {:ok, [service_status()]} | {:error, term()}
  @callback get_service(service_id()) :: {:ok, service_status()} | {:error, term()}
  @callback health_check(service_id()) :: {:ok, :healthy | :unhealthy} | {:error, term()}
  @callback logs(service_id(), opts :: keyword()) ::
              {:ok, [Homelab.Docker.LogLine.t()]} | {:error, term()}
  @callback stats(service_id()) :: {:ok, map()} | {:error, term()}

  @typedoc """
  A workload set aside while a release replaces it. On Docker Engine: the container's id,
  the name it ran under, its `homelab.deployment_id` label, its restart policy and whether
  it was running. On Docker Swarm: the service's id, its name and a digest of its spec.
  String keys, because a release step stores it as its handle.
  """
  @type set_aside_record :: %{required(String.t()) => term()}

  @doc """
  Reads what `set_aside/1` and `reinstate/1` need to know about a workload, before
  anything is done to it. `{:error, :not_found}` when there is no such workload.

  This and the three callbacks after it are for a release that has to be able to bring the
  previous version back after the new one is up (`ReleaseSteps.SetAsideStack`).
  """
  @callback set_aside_record(service_id()) :: {:ok, set_aside_record()} | {:error, term()}

  @doc """
  Keeps the previous version until `reinstate/1` or `remove_set_aside/1`. Safe to call
  again for one already set aside.

  Docker Engine stops the container, turns its restart policy off and moves it off its
  name. Docker Swarm keeps the spec an update replaces by itself, so it does nothing.
  """
  @callback set_aside(set_aside_record()) :: :ok | {:error, term()}

  @doc """
  Brings the previous version back. Docker Engine removes the replacement of the same
  deployment holding the container's name, gives the container back its name and restart
  policy, and starts it if it was running. Docker Swarm rolls the service back to the
  spec the record names, and fails when it no longer holds that spec.

  `"created"` in the record are ids and names of what the deploy may have created besides.
  Each that belongs to the same deployment, and is not the version to bring back, is
  removed first.
  """
  @callback reinstate(set_aside_record()) :: :ok | {:error, term()}

  @doc "Removes a set-aside version once its replacement is proven. Gone already is done."
  @callback remove_set_aside(set_aside_record()) :: :ok | {:error, term()}

  @typedoc """
  One mount of a running workload. `source` is the volume's name for a `"volume"` and the
  host path for a `"bind"`; a mount with nothing behind it on the host has none.
  """
  @type mount :: %{
          type: String.t(),
          source: String.t() | nil,
          target: String.t(),
          read_only: boolean()
        }

  @doc """
  Every mount the workload really has, including any its image declares that the
  deployment does not. `{:error, :not_found}` when there is no such workload.
  """
  @callback mounts(service_id()) :: {:ok, [mount()]} | {:error, term()}

  @typedoc """
  What `pause/1` and `resume/1` need to know about a workload. String keys, because a
  backup stores it before it pauses anything (`Homelab.Backups.Hold`).
  """
  @type pause_record :: %{required(String.t()) => term()}

  @doc """
  Reads what `pause/1` and `resume/1` need, before anything is done to the workload.
  `{:error, :not_found}` when there is no such workload, and an error when pausing it
  would not leave its data still and readable from this host.
  """
  @callback pause_record(service_id()) :: {:ok, pause_record()} | {:error, term()}

  @doc """
  Stops the workload in place, returning once nothing of it is running. It keeps its id,
  configuration and volumes. Pausing one that is not running does nothing.
  """
  @callback pause(pause_record()) :: :ok | {:error, term()}

  @doc """
  Starts a paused workload again, as it was. One that was not running when its record was
  read is left as it is. `{:error, :not_found}` when it no longer exists.
  """
  @callback resume(pause_record()) :: :ok | {:error, term()}

  @type network :: %{name: String.t(), driver: String.t(), labels: map()}
  @type volume :: %{name: String.t(), driver: String.t(), labels: map()}

  @doc "Lists the Docker networks available for wiring workloads to."
  @callback list_networks() :: {:ok, [network()]} | {:error, term()}

  @doc "Lists the Docker volumes available for mounting into workloads."
  @callback list_volumes() :: {:ok, [volume()]} | {:error, term()}
end
