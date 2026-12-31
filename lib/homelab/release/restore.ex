defmodule Homelab.Release.Restore do
  @moduledoc """
  Restores HIAB itself from one of its own backups, on a machine that has none of its data.
  HIAB must not be running. With the compose file:

      docker compose -f docker-compose.prod.yml run --rm homelab eval 'Homelab.Release.Restore.run()'

  It asks for the recovery key and where the backups are, lists them, and restores the one
  that is picked. `Homelab.Backups.Instance.Restore` does the work, and refuses before it
  has changed anything. docs/operations.md has the whole recovery.
  """

  alias Homelab.Backups.{Failure, Instance, Keys, StoredManifest, TargetConfig}
  alias Homelab.Backups.Instance.{Interrupted, Restore}
  alias Homelab.Bootstrap
  alias HomelabWeb.DeploymentLive.Components

  @applications [:logger, :ssl, :ecto_sql, :postgrex, :req]

  # Storage can take minutes to answer, and says nothing until it does.
  @say_waiting_every :timer.seconds(15)

  @doc """
  The command. Exits with 1 when nothing was restored.
  """
  def run do
    start!()

    case converse() do
      :ok -> :ok
      :error -> exit({:shutdown, 1})
    end
  end

  # What HIAB has up by the time it answers, that a restore needs: its database, which it
  # makes and starts when it runs its own, and one connection to it.
  defp start! do
    :ok = Application.ensure_loaded(:homelab)
    Logger.configure(level: :error)
    for application <- @applications, do: {:ok, _} = Application.ensure_all_started(application)

    IO.puts("Connecting to HIAB's database…")

    with {:error, reason} <- Bootstrap.ensure_infrastructure() do
      IO.puts("HIAB's database could not be started: #{inspect(reason)}")
      exit({:shutdown, 1})
    end

    {:ok, _} = Interrupted.start_command_repo()
  end

  @doc """
  Asks what to restore and restores it, saying how it went. `run/0` without the start.

    * `:say_waiting_every` - how often to say that the storage has not answered yet, in
      milliseconds
  """
  @spec converse(keyword()) :: :ok | :error
  def converse(opts \\ []) do
    every = Keyword.get(opts, :say_waiting_every, @say_waiting_every)

    with {:ok, server} <- Restore.check(),
         :ok <- say_what_happens(),
         {:ok, key} <- ask_key(),
         {:ok, target, config} <- ask_destination(),
         :ok <- say("\nLooking for backups of HIAB…"),
         {:ok, backups} <- waiting(every, fn -> list(target, config, key) end),
         {:ok, manifest} <- pick(backups),
         :ok <- say("Reading the backup from end to end…"),
         {:ok, plan} <-
           waiting(every, fn -> Restore.prepare(manifest, target, config, key, server) end),
         :ok <- say("Restoring it…"),
         {:ok, summary} <- Restore.finish(plan) do
      say_done(summary, config)
    else
      {:error, reason} -> say_refused(reason)
    end
  rescue
    error in DBConnection.ConnectionError ->
      say_refused({:database_stopped, Exception.message(error)})
  catch
    :ended -> say_refused(:nothing_typed)
  end

  defp waiting(every, work) do
    ticker = spawn_link(fn -> say_waiting(every) end)

    try do
      work.()
    after
      Process.unlink(ticker)
      Process.exit(ticker, :kill)
    end
  end

  defp say_waiting(every) do
    receive do
    after
      every ->
        say("Still waiting for the storage…")
        say_waiting(every)
    end
  end

  defp say_what_happens do
    say("""

    This restores HIAB's spaces, apps, settings and passwords from one of its own backups.
    Nothing changes until the backup you pick has been read from end to end.
    """)
  end

  # -- questions --

  defp ask_key do
    case "Recovery key: " |> ask() |> Keys.parse() do
      {:ok, key} ->
        {:ok, key}

      {:error, :checksum} ->
        say("That key has a character wrong somewhere. Check it and type it again.")
        ask_key()

      {:error, :malformed} ->
        say("That is not a recovery key. It is 56 letters and digits, in groups of four.")
        ask_key()
    end
  end

  defp ask_destination do
    say("""

    Where are the backups?
      1  A folder on this machine
      2  S3-compatible storage
    """)

    keys = TargetConfig.settings_keys()

    case ask("1 or 2: ") do
      "1" ->
        root = ask("Folder", System.get_env("HOMELAB_BACKUP_ROOT", "/srv/homelab/backups"))
        resolve(%{keys.kind => "local_disk", keys.root => root})

      "2" ->
        resolve(%{
          keys.kind => "s3",
          keys.s3.endpoint => ask("Endpoint: "),
          keys.s3.bucket => ask("Bucket: "),
          keys.s3.region => ask("Region", "us-east-1"),
          keys.s3.prefix => ask("Prefix, or nothing: "),
          keys.s3.access_key_id => ask("Access key: "),
          keys.s3.secret_access_key => ask("Secret key: ")
        })

      _other ->
        ask_destination()
    end
  end

  defp resolve(typed) do
    case TargetConfig.resolve(&typed[&1]) do
      {:ok, target, config} ->
        {:ok, target, config}

      {:error, reason} ->
        %{summary: summary, fix: _settings} = Failure.describe(reason)
        say(summary)
        ask_destination()
    end
  end

  defp list(target, config, key) do
    case Instance.stored(target, config, key) do
      {:ok, []} -> {:error, {:no_instance_backups, place(config)}}
      {:ok, backups} -> {:ok, backups}
      {:error, reason} -> {:error, {:destination_unreadable, reason}}
    end
  end

  defp pick(backups) do
    {unreadable, readable} = Enum.split_with(backups, &match?({:unreadable, _, _}, &1))

    cond do
      Enum.all?(backups, &match?({:unreadable, _, :manifest_other_key}, &1)) ->
        {:error, :wrong_key}

      readable == [] ->
        say_not_listed(unreadable)
        {:error, {:no_readable_instance_backups, length(unreadable)}}

      true ->
        say_not_listed(unreadable)
        readable |> number() |> pick_one()
    end
  end

  defp say_not_listed(unreadable) do
    for {:unreadable, key, reason} <- unreadable,
        do: say("\nNot listed: #{printable(key)}. #{Failure.describe(reason).summary}")
  end

  # Whoever can write to the destination chooses the names there, and a terminal does what a
  # control character tells it to.
  defp printable(name) do
    name
    |> inspect(binaries: :as_strings, printable_limit: :infinity)
    |> String.slice(1..-2//1)
  end

  defp number(backups) do
    say("\nBackups of HIAB, newest first:")
    numbered = backups |> Enum.with_index(1) |> Map.new(fn {backup, n} -> {"#{n}", backup} end)

    for {backup, n} <- Enum.with_index(backups, 1) do
      size = Components.format_bytes(backup["plaintext_bytes"])
      say("  #{n}  #{time(backup)}  #{size}  HIAB #{backup["hiab_version"]}")
    end

    numbered
  end

  defp pick_one(numbered) do
    case numbered[ask("Which one", "1")] do
      nil -> pick_one(numbered)
      manifest -> {:ok, manifest}
    end
  end

  defp ask(question, default) do
    case ask("#{question} [#{default}]: ") do
      "" -> default
      answer -> answer
    end
  end

  defp ask(prompt) do
    case IO.gets(prompt) do
      answer when is_binary(answer) -> String.trim(answer)
      _end_of_input -> throw(:ended)
    end
  end

  # -- answers --

  defp say_done(summary, config) do
    say("""

    Restored: HIAB as it was on #{time(%{"created_at" => summary.created_at})}.
    Spaces: #{summary.spaces}. Apps: #{summary.apps}. The charts start empty.
    """)

    for {names, before} <- [
          {summary.schedules_off,
           "Their daily backups are now off, until you turn them on again:"},
          {summary.deploys_failed,
           "They were being deployed when the backup was made, and are marked failed:"}
        ],
        names != [],
        do: say("#{before}\n#{Enum.map_join(names, "\n", &"  #{&1}")}\n")

    if summary.sweep_disarmed?,
      do:
        say("""
        The orphan sweep was armed, and is now sever_only. A container made after the backup
        is an orphan to HIAB, and armed would delete it.
        """)

    for path <- summary.set_aside, do: say("The key that was here is kept as #{path}.")
    say_destination(summary.destination, config)

    say("""

    What is next depends on whether the apps are still on this machine. Look with

      docker ps --all

    If it lists your apps, their data is here too, and newer than any backup:
      1. Start HIAB.
      2. Do not deploy the apps again for this, and do not restore them. A restore would
         put their data back to the day of the backup.
      3. Turn their daily backups on again.

    If it lists none of them, this is a new machine:
      1. Start HIAB.
      2. Deploy each app again, which makes its volumes, empty. A folder of the machine
         that an app uses has to be there first.
      3. Restore each app from its newest backup, on the Backups page. The ones made after
         this backup of HIAB are there too.
      4. Turn its daily backups on again.
    """)
  end

  # The next backup goes where the restored settings say, which can be a disk or a bucket
  # of the machine that is gone.
  defp say_destination(settings, config) do
    case restored_destination(settings) do
      {:ok, _target, restored} ->
        if TargetConfig.place(restored) != TargetConfig.place(config),
          do: say_other_destination(restored)

      {:error, reason} ->
        say("HIAB's settings have no destination for its next backup: #{inspect(reason)}")
    end
  end

  defp restored_destination(settings) do
    # The credentials are encrypted, and which place it is does not depend on them.
    keys = TargetConfig.settings_keys().s3
    credentials = %{keys.access_key_id => "-", keys.secret_access_key => "-"}
    TargetConfig.resolve(&Map.merge(settings, credentials)[&1])
  end

  defp say_other_destination(config) do
    say("""
    HIAB's settings write backups to #{place(config)}, not to where this one was.
    Change it under Settings › Backups if that is gone.
    """)
  end

  defp place(%{root: root}), do: root
  defp place(%{endpoint: endpoint, bucket: bucket, prefix: ""}), do: "#{bucket} at #{endpoint}"

  defp place(%{endpoint: endpoint, bucket: bucket, prefix: prefix}),
    do: "#{bucket}/#{prefix} at #{endpoint}"

  defp say_refused(reason) do
    %{summary: summary, fix: fix, detail: detail} = Failure.describe(reason)
    say("\n#{summary}")
    if fix, do: say(fix)
    say("\n#{detail}")
    :error
  end

  defp time(manifest),
    do: manifest |> StoredManifest.made_at() |> Calendar.strftime("%Y-%m-%d %H:%M UTC")

  defp say(text), do: IO.puts(text)
end
