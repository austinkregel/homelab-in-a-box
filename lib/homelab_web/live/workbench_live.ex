defmodule HomelabWeb.WorkbenchLive do
  @moduledoc """
  The Workbench: author a Dockerfile plus supporting files, upload extra files
  into a disk-backed workspace joined to the build context, build the image
  locally, then quick-run it with volumes/networks/env wired for fast iteration.

  Quick-run containers are labeled `homelab.workbench=true` and deliberately
  **never** `homelab.managed=true` — the reconciler's orphan sweep only ever
  touches managed containers, so a Workbench run is never reaped out from under
  the user. Promoting a build to a real, managed deployment happens on the
  Catalog page (via `Configure & deploy`), which owns the deploy modal.
  """
  use HomelabWeb, :live_view

  alias Homelab.Catalog
  alias Homelab.Catalog.ImageBuilder
  alias Homelab.IndexedParams
  alias Homelab.Workbench
  alias Homelab.Tenants

  @run_poll_interval 3_000

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_user

    socket =
      socket
      |> assign(:page_title, "Workbench")
      |> assign(:tenants, Tenants.list_active_tenants())
      |> assign(:build_files, [%{name: "Dockerfile", content: "FROM alpine:latest\n"}])
      |> assign(:build_active, 0)
      |> assign(:build_name, "")
      |> assign(:build_tag, "latest")
      |> assign(:building, false)
      |> assign(:build_log, [])
      |> assign(:build_error, nil)
      |> assign(:built_template, nil)
      |> assign(:built_image, nil)
      |> assign(:workspace_files, Workbench.list_files(user.id))
      |> assign(:workspace_used, Workbench.total_size(user.id))
      |> assign(:workspace_quota, Workbench.quota_bytes())
      |> assign(:available_volumes, [])
      |> assign(:available_networks, [])
      |> assign(:run_volumes, [])
      |> assign(:run_envs, [])
      |> assign(:run_id, nil)
      |> assign(:run_name, nil)
      |> assign(:run_status, nil)
      |> assign(:run_logs, "")
      |> assign(:run_timer, nil)
      |> assign(:running, false)
      |> allow_upload(:context_files,
        accept: :any,
        max_entries: 20,
        max_file_size: Workbench.quota_bytes(),
        auto_upload: true,
        progress: &handle_progress/3
      )

    {:ok, socket}
  end

  # Auto-upload consumes each entry as it finishes, copying it into the user's
  # disk workspace. A quota rejection surfaces as a flash and the entry is dropped.
  defp handle_progress(:context_files, %{done?: false}, socket), do: {:noreply, socket}

  defp handle_progress(:context_files, entry, socket) do
    user_id = socket.assigns.current_user.id

    result =
      consume_uploaded_entry(socket, entry, fn %{path: path} ->
        {:ok, Workbench.add_file(user_id, entry.client_name, path)}
      end)

    socket =
      case result do
        {:ok, _file} ->
          refresh_workspace(socket)

        {:error, :quota_exceeded} ->
          put_flash(socket, :error, "#{entry.client_name} exceeds the workspace quota.")

        {:error, :invalid_name} ->
          put_flash(socket, :error, "#{entry.client_name} has an unsafe file name.")

        {:error, _reason} ->
          put_flash(socket, :error, "Could not add #{entry.client_name}.")
      end

    {:noreply, socket}
  end

  @impl true
  def terminate(_reason, socket) do
    # Best-effort cleanup: don't leave a quick-run container behind on disconnect.
    if socket.assigns[:run_id] do
      Homelab.Config.orchestrator().undeploy(socket.assigns.run_id)
    end

    :ok
  end

  # --- Build log + result (async from the ImageBuilder task) ---

  @impl true
  def handle_info({:build_log, event}, socket) do
    case build_log_line(event) do
      nil -> {:noreply, socket}
      line -> {:noreply, assign(socket, :build_log, socket.assigns.build_log ++ [line])}
    end
  end

  def handle_info({:build_result, {:ok, image_tag}}, socket) do
    name = socket.assigns.build_name
    slug = "built-#{slugify(name)}-#{System.unique_integer([:positive]) |> rem(10000)}"

    template_attrs = %{
      slug: slug,
      name: name,
      version: socket.assigns.build_tag,
      image: image_tag,
      description: "Built in Workbench",
      source: "built",
      source_id: image_tag,
      image_origin: built_image_origin(image_tag, socket.assigns.build_image_tag),
      required_env: [],
      default_env: %{},
      ports: [],
      volumes: []
    }

    case Catalog.create_app_template(template_attrs) do
      {:ok, template} ->
        {volumes, networks} = load_docker_resources()

        {:noreply,
         socket
         |> assign(:building, false)
         |> assign(:built_template, template)
         |> assign(:built_image, image_tag)
         |> assign(:available_volumes, volumes)
         |> assign(:available_networks, networks)
         |> assign(:run_volumes, [])
         |> assign(:run_envs, [])
         |> put_flash(:info, "Image built. Run it here or configure and deploy it.")}

      {:error, changeset} ->
        {:noreply,
         socket
         |> assign(:building, false)
         |> assign(:build_error, "Failed to register image: #{inspect(changeset.errors)}")}
    end
  end

  def handle_info({:build_result, {:error, reason}}, socket) do
    {:noreply,
     socket
     |> assign(:building, false)
     |> assign(:build_error, build_error_message(reason))}
  end

  # --- Quick-run log poll ---

  def handle_info(:poll_run, socket) do
    if socket.assigns.running && socket.assigns.run_id do
      orchestrator = Homelab.Config.orchestrator()

      status =
        case orchestrator.get_service(socket.assigns.run_id) do
          {:ok, service} -> service.state
          {:error, _} -> socket.assigns.run_status
        end

      logs =
        case orchestrator.logs(socket.assigns.run_id, tail: 200) do
          {:ok, lines} -> Enum.map_join(lines, "\n", & &1.text)
          {:error, _} -> socket.assigns.run_logs
        end

      timer = Process.send_after(self(), :poll_run, @run_poll_interval)

      {:noreply,
       socket
       |> assign(:run_status, status)
       |> assign(:run_logs, logs)
       |> assign(:run_timer, timer)}
    else
      {:noreply, assign(socket, :run_timer, nil)}
    end
  end

  # --- Build editor events ---

  @impl true
  def handle_event("select_build_file", %{"index" => idx}, socket) do
    {:noreply, assign(socket, :build_active, String.to_integer(idx))}
  end

  def handle_event("add_build_file", _params, socket) do
    files = socket.assigns.build_files
    new_files = files ++ [%{name: "file#{length(files)}", content: ""}]
    {:noreply, assign(socket, build_files: new_files, build_active: length(new_files) - 1)}
  end

  def handle_event("remove_build_file", %{"index" => idx}, socket) do
    idx = String.to_integer(idx)
    file = Enum.at(socket.assigns.build_files, idx)

    if file && file.name == "Dockerfile" do
      {:noreply, put_flash(socket, :error, "The Dockerfile is required and can't be removed.")}
    else
      files = List.delete_at(socket.assigns.build_files, idx)
      active = min(socket.assigns.build_active, max(length(files) - 1, 0))
      {:noreply, assign(socket, build_files: files, build_active: active)}
    end
  end

  def handle_event("update_build_file", params, socket) do
    idx = socket.assigns.build_active
    name = Map.get(params, "name", "")
    content = Map.get(params, "content", "")

    files =
      List.update_at(socket.assigns.build_files, idx, fn file ->
        new_name = if file.name == "Dockerfile", do: "Dockerfile", else: name
        %{file | name: new_name, content: content}
      end)

    {:noreply, assign(socket, :build_files, files)}
  end

  def handle_event("validate_upload", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_upload", %{"ref" => ref}, socket),
    do: {:noreply, cancel_upload(socket, :context_files, ref)}

  def handle_event("delete_workspace_file", %{"name" => name}, socket) do
    Workbench.delete_file(socket.assigns.current_user.id, name)
    {:noreply, refresh_workspace(socket)}
  end

  def handle_event("build_image", %{"name" => name, "tag" => tag}, socket) do
    files = socket.assigns.build_files
    dockerfile = Enum.find(files, &(&1.name == "Dockerfile"))

    cond do
      String.trim(name) == "" ->
        {:noreply, put_flash(socket, :error, "A name is required to build.")}

      dockerfile == nil or String.trim(dockerfile.content) == "" ->
        {:noreply, put_flash(socket, :error, "The Dockerfile can't be empty.")}

      true ->
        {merged, collisions} = merge_context_files(files, socket.assigns.workspace_files)

        socket =
          if collisions == [] do
            socket
          else
            put_flash(
              socket,
              :error,
              "Editor file(s) override uploaded file(s) with the same name: #{Enum.join(collisions, ", ")}"
            )
          end

        tag = if String.trim(tag) == "", do: "latest", else: String.trim(tag)
        image_tag = "homelab-built/#{slugify(name)}:#{tag}"
        lv = self()

        Task.start(fn ->
          result =
            ImageBuilder.build(merged, [tag: image_tag], fn ev -> send(lv, {:build_log, ev}) end)

          send(lv, {:build_result, result})
        end)

        {:noreply,
         socket
         |> assign(:building, true)
         |> assign(:build_name, name)
         |> assign(:build_tag, tag)
         |> assign(:build_image_tag, image_tag)
         |> assign(:build_log, [])
         |> assign(:build_error, nil)}
    end
  end

  # --- Run panel events ---

  def handle_event("add_run_volume", _params, socket) do
    {:noreply, assign(socket, :run_volumes, socket.assigns.run_volumes ++ [%{}])}
  end

  def handle_event("remove_run_volume", %{"index" => idx}, socket) do
    volumes = List.delete_at(socket.assigns.run_volumes, String.to_integer(idx))
    {:noreply, assign(socket, :run_volumes, volumes)}
  end

  def handle_event("add_run_env", _params, socket) do
    {:noreply, assign(socket, :run_envs, socket.assigns.run_envs ++ [%{}])}
  end

  def handle_event("remove_run_env", %{"index" => idx}, socket) do
    envs = List.delete_at(socket.assigns.run_envs, String.to_integer(idx))
    {:noreply, assign(socket, :run_envs, envs)}
  end

  def handle_event("run_image", params, socket) do
    image = socket.assigns.built_image

    if is_nil(image) do
      {:noreply, put_flash(socket, :error, "Build an image first.")}
    else
      env = parse_env_params(params["env"])
      volumes = parse_run_volume_params(params["volumes"])
      networks = parse_networks(params["networks"])

      name =
        "workbench-#{slugify(socket.assigns.build_name)}-#{System.unique_integer([:positive]) |> rem(100_000)}"

      spec = %{
        service_name: name,
        image: image,
        network: "homelab-workbench",
        env: env,
        # NEVER homelab.managed=true — the reconciler sweeps managed orphans.
        labels: %{"homelab.workbench" => "true"},
        memory_limit: 0,
        cpu_limit: 0,
        volumes: volumes,
        ports: [],
        replicas: 1,
        # A trial run ends when its command does.
        restart_policy: "on-failure",
        bridge_networks: networks
      }

      case Homelab.Config.orchestrator().deploy(spec) do
        {:ok, id} ->
          timer = Process.send_after(self(), :poll_run, @run_poll_interval)

          {:noreply,
           socket
           |> assign(:run_id, id)
           |> assign(:run_name, name)
           |> assign(:running, true)
           |> assign(:run_status, :pending)
           |> assign(:run_logs, "")
           |> assign(:run_timer, timer)
           |> put_flash(:info, "Run started.")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Run failed: #{inspect(reason)}")}
      end
    end
  end

  def handle_event("stop_run", _params, socket) do
    if socket.assigns.run_id do
      Homelab.Config.orchestrator().undeploy(socket.assigns.run_id)
    end

    if socket.assigns.run_timer, do: Process.cancel_timer(socket.assigns.run_timer)

    {:noreply,
     socket
     |> assign(:running, false)
     |> assign(:run_id, nil)
     |> assign(:run_name, nil)
     |> assign(:run_status, nil)
     |> assign(:run_logs, "")
     |> assign(:run_timer, nil)
     |> put_flash(:info, "Run stopped.")}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      page_title={@page_title}
      tenants={@tenants}
      current_user={@current_user}
      notification_count={@notification_count}
      notifications={@notifications}
      system_status={@system_status}
    >
      <.page_header id="workbench-header" title="Workbench">
        <:fact>
          {length(@build_files)} {if length(@build_files) == 1,
            do: "build file",
            else: "build files"}
        </:fact>
        <:fact>
          {length(@workspace_files)} {if length(@workspace_files) == 1,
            do: "workspace file",
            else: "workspace files"}
        </:fact>
      </.page_header>

      <div class="grid grid-cols-[repeat(auto-fit,minmax(min(100%,480px),1fr))] items-start gap-4">
        <section id="build-editor" class="hl-card" aria-label="Editor">
          <div class="hl-card-body hl-stack gap-3">
            <div class="hl-row justify-between">
              <div id="build-file-tabs" class="hl-seg" role="tablist" aria-label="Build files">
                <%= for {file, idx} <- Enum.with_index(@build_files) do %>
                  <button
                    id={"build-file-tab-#{idx}"}
                    type="button"
                    role="tab"
                    class="hl-tab"
                    aria-selected={to_string(@build_active == idx)}
                    phx-click="select_build_file"
                    phx-value-index={idx}
                  >
                    {file.name}
                  </button>
                  <button
                    :if={file.name != "Dockerfile"}
                    id={"build-file-remove-#{idx}"}
                    type="button"
                    class="hl-btn hl-btn-icon"
                    aria-label={"Remove #{file.name}"}
                    phx-click="remove_build_file"
                    phx-value-index={idx}
                  >
                    <.icon name="hero-x-mark" class="hl-icon size-4" />
                  </button>
                <% end %>
              </div>
              <button
                id="add-build-file"
                type="button"
                class="hl-btn hl-btn-sm hl-btn-secondary"
                phx-click="add_build_file"
              >
                <.icon name="hero-plus" class="hl-icon size-4" />Add file
              </button>
            </div>

            <% active = Enum.at(@build_files, @build_active) %>
            <form
              :if={active}
              id="build-file-form"
              phx-change="update_build_file"
              class="hl-stack gap-3"
            >
              <label class="hl-field">
                File name
                <input
                  id="build-file-name"
                  type="text"
                  name="name"
                  value={active.name}
                  disabled={active.name == "Dockerfile"}
                  placeholder="filename"
                  class="hl-input hl-mono"
                />
              </label>
              <label class="hl-field">
                Contents <textarea
                  id="build-file-content"
                  name="content"
                  spellcheck="false"
                  phx-debounce="300"
                  class="hl-input hl-mono h-auto min-h-[520px] resize-y p-3 leading-5"
                >{active.content}</textarea>
              </label>
            </form>
          </div>
        </section>

        <div class="hl-stack gap-4">
          <section id="workspace" aria-labelledby="workspace-heading" class="flex flex-col gap-3">
            <div class="hl-heading">
              <h2 id="workspace-heading">Workspace files</h2>
              <form
                id="upload-form"
                phx-change="validate_upload"
                phx-submit="validate_upload"
                class="contents"
              >
                <label
                  id="upload-button"
                  class="hl-btn hl-btn-sm hl-btn-secondary has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-primary-text"
                >
                  <.icon name="hero-arrow-up-tray" class="hl-icon size-4" />Upload files
                  <.live_file_input upload={@uploads.context_files} class="sr-only" />
                </label>
              </form>
            </div>

            <div id="workspace-quota">
              <div class="hl-row mb-1.5 justify-between">
                <span id="workspace-usage" class="hl-subtle">
                  {format_bytes(@workspace_used)} of {format_bytes(@workspace_quota)}
                </span>
              </div>
              <div
                class="hl-progress mt-0"
                role="progressbar"
                aria-label="Workspace quota"
                aria-valuemin="0"
                aria-valuemax="100"
                aria-valuenow={quota_percent(@workspace_used, @workspace_quota)}
              >
                <i style={"width: #{quota_percent(@workspace_used, @workspace_quota)}%"}></i>
              </div>
            </div>

            <p
              :for={err <- upload_errors(@uploads.context_files)}
              id={"upload-error-#{err}"}
              class="hl-err text-xs leading-4"
            >
              {upload_error_to_string(err)}
            </p>

            <%!-- A refused file stays in the upload's entries without being uploaded, so
                  each one is named here with why, until it is dismissed. --%>
            <ul
              :if={Enum.any?(@uploads.context_files.entries, &(not &1.valid?))}
              id="upload-entry-errors"
              class="flex flex-col gap-1"
            >
              <li
                :for={entry <- @uploads.context_files.entries}
                :if={not entry.valid?}
                id={"upload-entry-error-#{entry.ref}"}
                data-upload-entry={entry.client_name}
                class="hl-row justify-between gap-2 text-xs leading-4"
              >
                <span class="hl-err">
                  <span class="hl-mono">{entry.client_name}</span>: {Enum.map_join(
                    upload_errors(@uploads.context_files, entry),
                    " ",
                    &upload_error_to_string/1
                  )}
                </span>
                <button
                  type="button"
                  class="hl-btn hl-btn-icon size-6"
                  aria-label={"Dismiss #{entry.client_name}"}
                  phx-click="cancel_upload"
                  phx-value-ref={entry.ref}
                >
                  <.icon name="hero-x-mark" class="hl-icon size-3.5" />
                </button>
              </li>
            </ul>

            <.table_well
              :if={@workspace_files != []}
              id="workspace-files"
              rows={Enum.with_index(@workspace_files)}
              row_id={fn {_file, idx} -> "workspace-file-#{idx}" end}
              row_item={fn {file, _idx} -> file end}
            >
              <:col :let={file} label="File"><span class="hl-mono">{file.name}</span></:col>
              <:col :let={file} label="Size" num>{format_bytes(file.size)}</:col>
              <:action :let={file}>
                <button
                  type="button"
                  class="hl-btn hl-btn-icon size-6"
                  aria-label={"Remove #{file.name} from the workspace"}
                  phx-click="delete_workspace_file"
                  phx-value-name={file.name}
                  data-confirm={"Remove #{file.name} from the workspace?"}
                >
                  <.icon name="hero-x-mark" class="hl-icon size-3.5" />
                </button>
              </:action>
            </.table_well>

            <.empty_state
              :if={@workspace_files == []}
              id="workspace-empty"
              icon="hero-folder-open"
              title="No uploaded files yet"
            >
              Uploaded files join the build context.
            </.empty_state>
          </section>

          <section id="build" class="hl-card" aria-label="Build">
            <form id="build-form" phx-submit="build_image" class="hl-card-body hl-stack gap-3">
              <div class="hl-row flex-nowrap items-end">
                <label class="hl-field min-w-0 flex-1">
                  Image name
                  <input id="build-name" type="text" name="name" value={@build_name} class="hl-input" />
                </label>
                <label class="hl-field w-28">
                  Tag
                  <input
                    id="build-tag"
                    type="text"
                    name="tag"
                    value={@build_tag}
                    placeholder="latest"
                    class="hl-input hl-mono"
                  />
                </label>
              </div>
              <button
                id="build-submit"
                type="submit"
                disabled={@building}
                class="hl-btn hl-btn-primary w-full justify-center"
              >
                <span :if={@building} class="hl-spin">
                  <.icon name="hero-arrow-path" class="hl-icon size-4" />
                </span>
                {if(@building, do: "Building...", else: "Build image")}
              </button>
            </form>
          </section>

          <div
            :if={@building || @build_log != [] || @build_error}
            id="build-log"
            class="rounded-md border border-line bg-base-300 px-4 py-3"
          >
            <pre class="m-0 max-h-80 overflow-y-auto whitespace-pre-wrap font-mono text-xs leading-[18px] text-ink-muted">{Enum.join(@build_log, "\n")}</pre>
            <p :if={@build_error} id="build-error" class="mt-2 text-xs font-medium text-error-text">
              {@build_error}
            </p>
          </div>

          <div :if={@built_template} id="build-result" class="hl-notice hl-success" role="status">
            <.icon name="hero-check-circle" class="hl-icon size-5" />
            <div class="hl-row flex-1 flex-nowrap justify-between">
              <div class="min-w-0">
                <strong id="built-image" class="hl-mono text-[13px]">{@built_image}</strong>
                <p id="build-result-help" class="text-xs leading-4">
                  Quick-run it below to iterate, or configure ports/env and deploy it as a managed app.
                </p>
              </div>
              <.link
                id="configure-deploy"
                navigate={~p"/catalog?template=#{@built_template.id}"}
                class="hl-btn hl-btn-sm hl-btn-secondary"
              >
                <.icon name="hero-rocket-launch" class="hl-icon size-4" />Configure &amp; deploy
              </.link>
            </div>
          </div>
        </div>
      </div>

      <section
        :if={@built_template}
        id="quick-run"
        class="hl-card"
        aria-labelledby="quick-run-heading"
      >
        <div class="hl-card-head">
          <h2 id="quick-run-heading">Quick run</h2>
          <div class="hl-row flex-nowrap gap-3">
            <%= if @run_status do %>
              <span class="hl-subtle">Status</span>
              <.pill id="run-status" tone={run_status_tone(@run_status)}>{@run_status}</.pill>
            <% end %>
            <button
              :if={!@running}
              id="run-submit"
              type="submit"
              form="run-form"
              class="hl-btn hl-btn-sm hl-btn-primary"
            >
              <.icon name="hero-play" class="hl-icon size-4" />Run here
            </button>
            <button
              :if={@running}
              id="stop-run"
              type="button"
              class="hl-btn hl-btn-sm hl-btn-secondary"
              phx-click="stop_run"
            >
              <.icon name="hero-stop" class="hl-icon size-4" />Stop run
            </button>
          </div>
        </div>

        <div class="hl-card-body hl-stack gap-4">
          <form id="run-form" phx-submit="run_image" class="hl-stack gap-4">
            <div id="run-volumes" class="hl-stack gap-2">
              <h3 class="hl-caps">Volumes</h3>
              <div
                :for={{_vol, idx} <- Enum.with_index(@run_volumes)}
                id={"run-volume-#{idx}"}
                class="hl-row"
              >
                <select
                  name={"volumes[#{idx}][source]"}
                  aria-label="Volume"
                  class="hl-input w-60"
                >
                  <option value="">Select volume...</option>
                  <option :for={v <- @available_volumes} value={v.name}>{v.name}</option>
                </select>
                <.icon name="hero-arrow-right" class="hl-icon size-4 text-ink-faint" />
                <input
                  type="text"
                  name={"volumes[#{idx}][container_path]"}
                  placeholder="/data"
                  aria-label="Container path"
                  class="hl-input hl-mono w-60"
                />
                <button
                  type="button"
                  class="hl-btn hl-btn-icon"
                  aria-label="Remove volume"
                  phx-click="remove_run_volume"
                  phx-value-index={idx}
                >
                  <.icon name="hero-x-mark" class="hl-icon size-4" />
                </button>
              </div>
              <div>
                <button
                  id="add-run-volume"
                  type="button"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                  phx-click="add_run_volume"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add volume
                </button>
              </div>
            </div>

            <div id="run-networks" class="hl-stack gap-2">
              <h3 class="hl-caps">Networks</h3>
              <p :if={@available_networks == []} id="run-networks-empty" class="hl-subtle">
                No networks available.
              </p>
              <label
                :for={net <- @available_networks}
                class="hl-row text-sm text-ink"
              >
                <input
                  type="checkbox"
                  name="networks[]"
                  value={net.name}
                  class="size-4 accent-primary"
                />
                <span class="hl-mono">{net.name}</span>
              </label>
            </div>

            <div id="run-env" class="hl-stack gap-2">
              <h3 class="hl-caps">Environment</h3>
              <div
                :for={{_env, idx} <- Enum.with_index(@run_envs)}
                id={"run-env-#{idx}"}
                class="hl-row"
              >
                <input
                  type="text"
                  name={"env[#{idx}][key]"}
                  placeholder="KEY"
                  aria-label="Variable name"
                  class="hl-input hl-mono w-60"
                />
                <span class="hl-muted">=</span>
                <input
                  type="text"
                  name={"env[#{idx}][value]"}
                  placeholder="value"
                  aria-label="Variable value"
                  class="hl-input hl-mono min-w-[200px] flex-1"
                />
                <button
                  type="button"
                  class="hl-btn hl-btn-icon"
                  aria-label="Remove variable"
                  phx-click="remove_run_env"
                  phx-value-index={idx}
                >
                  <.icon name="hero-x-mark" class="hl-icon size-4" />
                </button>
              </div>
              <div>
                <button
                  id="add-run-env"
                  type="button"
                  class="hl-btn hl-btn-sm hl-btn-secondary"
                  phx-click="add_run_env"
                >
                  <.icon name="hero-plus" class="hl-icon size-4" />Add variable
                </button>
              </div>
            </div>
          </form>

          <div
            :if={@running || @run_logs != ""}
            id="run-log-viewer"
            phx-hook=".RunLogViewer"
            class="h-64 overflow-auto rounded-md bg-base-300 px-4 py-3"
          >
            <pre class="m-0 whitespace-pre-wrap break-all font-mono text-xs leading-[18px] text-ink-muted">{@run_logs}</pre>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".RunLogViewer">
              export default {
                updated() {
                  this.el.scrollTop = this.el.scrollHeight
                }
              }
            </script>
          </div>
        </div>
      </section>
    </Layouts.app>
    """
  end

  # --- Helpers ---

  defp refresh_workspace(socket) do
    user_id = socket.assigns.current_user.id

    socket
    |> assign(:workspace_files, Workbench.list_files(user_id))
    |> assign(:workspace_used, Workbench.total_size(user_id))
  end

  defp load_docker_resources do
    orchestrator = Homelab.Config.orchestrator()

    volumes =
      case orchestrator.list_volumes() do
        {:ok, list} -> list
        _ -> []
      end

    networks =
      case orchestrator.list_networks() do
        {:ok, list} -> list
        _ -> []
      end

    {volumes, networks}
  end

  # Combines editor files with workspace uploads. Editor files win on a name
  # collision; the overridden upload names are returned so the UI can warn.
  defp merge_context_files(text_files, workspace_files) do
    text_names = MapSet.new(text_files, & &1.name)

    {kept, collisions} =
      Enum.reduce(workspace_files, {[], []}, fn wf, {kept, coll} ->
        if MapSet.member?(text_names, wf.name) do
          {kept, [wf.name | coll]}
        else
          {[%{name: wf.name, path: wf.path} | kept], coll}
        end
      end)

    {text_files ++ Enum.reverse(kept), Enum.reverse(collisions)}
  end

  defp parse_env_params(nil), do: %{}

  defp parse_env_params(map) when is_map(map) do
    map
    |> Map.values()
    |> Enum.reduce(%{}, fn row, acc ->
      key = String.trim(row["key"] || "")
      if key == "", do: acc, else: Map.put(acc, key, row["value"] || "")
    end)
  end

  defp parse_run_volume_params(nil), do: []

  defp parse_run_volume_params(map) when is_map(map) do
    map
    |> IndexedParams.ordered()
    |> Enum.map(fn vol ->
      %{source: vol["source"], target: vol["container_path"], type: "volume"}
    end)
    |> Enum.reject(fn v ->
      v.source in [nil, ""] or v.target in [nil, ""]
    end)
  end

  defp parse_networks(nil), do: []
  defp parse_networks(list) when is_list(list), do: list
  defp parse_networks(value) when is_binary(value), do: [value]

  defp build_log_line(%{"stream" => text}) when is_binary(text) do
    case String.trim_trailing(text, "\n") do
      "" -> nil
      line -> line
    end
  end

  defp build_log_line(%{"error" => text}) when is_binary(text), do: "ERROR: #{text}"
  defp build_log_line(%{"status" => text}) when is_binary(text), do: text
  defp build_log_line(_), do: nil

  defp build_error_message({:build_failed, msg}), do: msg

  defp build_error_message({:context_failed, reason}),
    do: "Build context error: #{inspect(reason)}"

  defp build_error_message(:missing_dockerfile), do: "A Dockerfile is required."
  defp build_error_message(:unnamed_file), do: "Every file must have a name."
  defp build_error_message(reason), do: "Build failed: #{inspect(reason)}"

  # `ImageBuilder.build/3` hands back the tag it was asked to build when the image stayed
  # on this host, and the self-hosted registry's ref when it was pushed there.
  defp built_image_origin(local_tag, local_tag), do: :host_only
  defp built_image_origin(_registry_ref, _local_tag), do: :registry

  defp upload_error_to_string(:too_large), do: "File exceeds the workspace quota."
  defp upload_error_to_string(:too_many_files), do: "Too many files (max 20)."
  defp upload_error_to_string(:not_accepted), do: "File type not accepted."
  defp upload_error_to_string(err), do: to_string(err)

  defp slugify(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  # The orchestrator reports a service as :running, :pending, :failed or :stopped.
  defp run_status_tone(:running), do: "success"
  defp run_status_tone(:pending), do: "warning"
  defp run_status_tone(:failed), do: "error"
  defp run_status_tone(:stopped), do: "neutral"

  defp quota_percent(_used, quota) when quota in [nil, 0], do: 0

  defp quota_percent(used, quota) do
    min(round(used / quota * 100), 100)
  end

  defp format_bytes(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 1)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 1)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 1)} KB"
      true -> "#{bytes} B"
    end
  end

  defp format_bytes(_), do: "0 B"
end
