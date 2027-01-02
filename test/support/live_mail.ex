defmodule Homelab.LiveMail do
  @moduledoc """
  What Stalwart needs around it on a real daemon, and a mail app to ask it with, for the
  `:integration` tests of it: a certificate authority of our own (Pebble) that Traefik
  orders from, and Python's mail clients in a container on another network.
  """

  import ExUnit.Assertions
  import Homelab.LiveStack, only: [start_container!: 2]

  alias Homelab.Docker.{Client, HelperContainer}
  alias Homelab.{LiveApp, SwarmTestDaemon}

  @pebble "ghcr.io/letsencrypt/pebble:2.10.3"
  @python "python:3-alpine"
  @app "hiabtest-mail-app"

  @doc "Starts the certificate authority. It takes every name for proven."
  def start_authority! do
    SwarmTestDaemon.pull!(@pebble)
    assert :ok = Homelab.Infrastructure.ensure_internal_network()

    start_container!("hiabtest-pebble", %{
      "Image" => @pebble,
      "Cmd" => ["-config", "/test/config/pebble-config.json"],
      "Env" => ["PEBBLE_VA_ALWAYS_VALID=1", "PEBBLE_VA_NOSLEEP=1"],
      "HostConfig" => %{"NetworkMode" => LiveApp.ingress()},
      "NetworkingConfig" => %{
        "EndpointsConfig" => %{LiveApp.ingress() => %{"Aliases" => ["pebble"]}}
      }
    })
  end

  @doc """
  Starts a Traefik that orders its certificates there, with a resolver of the name HIAB's
  has. One that is started again has ordered none.
  """
  def start_traefik!(authority, aliases) do
    LiveApp.start_traefik!(
      aliases,
      [
        "--certificatesresolvers.letsencrypt.acme.email=ops@example.com",
        "--certificatesresolvers.letsencrypt.acme.storage=/letsencrypt/acme.json",
        "--certificatesresolvers.letsencrypt.acme.caserver=https://pebble:14000/dir",
        "--certificatesresolvers.letsencrypt.acme.httpchallenge.entrypoint=web"
      ],
      env: ["LEGO_CA_CERTIFICATES=/authority.pem"],
      files: [
        {"authority.pem", file!(authority, "/test/certs/pebble.minica.pem")},
        {"letsencrypt/.keep", ""}
      ]
    )
  end

  defp file!(container, path) do
    assert {:ok, tar} = Client.get("/containers/#{container}/archive?path=#{path}")
    assert {:ok, [{_name, contents}]} = :erl_tar.extract({:binary, tar}, [:memory])
    contents
  end

  @doc """
  Starts a mail app on `network`, which is one the server is not on by default. `hosts` are
  names of the machine the server's ports are published on.
  """
  def start_app!(hosts, name \\ @app, network \\ "bridge") do
    SwarmTestDaemon.pull!(@python)

    assert {:ok, %{"IPAM" => %{"Config" => [%{"Gateway" => gateway} | _]}}} =
             Client.get("/networks/bridge")

    start_container!(name, %{
      "Image" => @python,
      "Cmd" => ["sleep", "100000"],
      "HostConfig" => %{
        "NetworkMode" => network,
        "ExtraHosts" => for(host <- hosts, do: "#{host}:#{gateway}")
      }
    })
  end

  @doc "The address of the daemon's machine, as it is outside of it."
  def machine! do
    id =
      start_container!("hiabtest-host", %{
        "Image" => HelperContainer.image(),
        "Cmd" => ["sleep", "100000"],
        "HostConfig" => %{"NetworkMode" => "host"}
      })

    assert {0, addresses} = LiveApp.exec!(id, ["ip", "-4", "-o", "addr", "show", "eth0"])
    assert [_, daemon] = Regex.run(~r/inet ([\d.]+)/, addresses)
    {:ok, address} = :inet.parse_address(String.to_charlist(daemon))
    address
  end

  @doc """
  Greets the server at port 25 of `machine` from here, outside the daemon, as a device on the
  network does. Returns its greeting and the address it was greeted from.
  """
  def greet_from_outside!(machine) do
    assert {:ok, socket} = :gen_tcp.connect(machine, 25, [:binary, active: false], 10_000)
    assert {:ok, {own, _port}} = :inet.sockname(socket)
    assert {:ok, "220 " <> greeting} = :gen_tcp.recv(socket, 0, 30_000)
    :ok = :gen_tcp.send(socket, "EHLO outside.example.net\r\n")
    assert {:ok, "250" <> _} = :gen_tcp.recv(socket, 0, 30_000)
    :ok = :gen_tcp.close(socket)
    {greeting, own |> :inet.ntoa() |> to_string()}
  end

  @doc "Signs in at port 465 of `machine` from here. An address that is blocked is hung up on."
  def sign_in_from_outside(machine, {user, password}) do
    auth = Base.encode64("\0#{user}\0#{password}")

    with {:ok, socket} <-
           :ssl.connect(machine, 465, [:binary, active: false, verify: :verify_none], 10_000),
         {:ok, _greeting} <- :ssl.recv(socket, 0, 30_000),
         :ok <- :ssl.send(socket, "EHLO outside.example.net\r\n"),
         {:ok, _offers} <- :ssl.recv(socket, 0, 30_000),
         :ok <- :ssl.send(socket, "AUTH PLAIN #{auth}\r\n"),
         {:ok, answer} <- :ssl.recv(socket, 0, 30_000) do
      :ssl.close(socket)
      if String.starts_with?(answer, "235"), do: :signed_in, else: :refused
    else
      {:error, _reason} -> :hung_up
    end
  end

  @doc "Runs a Python script in a mail app, with `arguments`, and returns what it printed."
  def app!(script, arguments, app \\ @app) do
    assert :ok = HelperContainer.put_files(app, [{"script.py", script}])
    assert {0, output} = LiveApp.exec!(app, ["python", "/script.py" | arguments])
    output
  end

  @many """
  import smtplib, sys, time
  from concurrent.futures import ThreadPoolExecutor

  host, count = sys.argv[1], int(sys.argv[2])
  started = time.time()

  def one(number):
      time.sleep(max(0, started + number * 0.3 - time.time()))
      try:
          server = smtplib.SMTP(host, 25, timeout=30)
          server.ehlo("app.example.net")
          server.mail("news@example.net")
          return server.rcpt("sam@example.org")[0]
      except (OSError, smtplib.SMTPException):
          return "hung up"

  with ThreadPoolExecutor(count) as pool:
      print(*pool.map(one, range(count)), sep=",")
  """

  @doc """
  Sends to `count` recipients at another domain, each in a session, and returns how often
  there was each answer. The server hangs up on more than five sessions a second, and takes
  five seconds to refuse one.
  """
  def many_refused!(host, count) do
    # Ten at a time, which is done before the daemon's answer is given up on.
    for(_ten <- 1..div(count, 10), do: app!(@many, [host, "10"]))
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.frequencies()
  end

  @push """
  import base64, json, sys, urllib.error, urllib.request

  url, user, password, to = sys.argv[1:5]
  create = {"deviceClientId": "device", "url": to, "types": ["Email"]}
  request = urllib.request.Request(
      url + "/jmap/",
      json.dumps({
          "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
          "methodCalls": [["PushSubscription/set", {"create": {"a": create}}, "0"]],
      }).encode(),
      {
          "Content-Type": "application/json",
          "Authorization": "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode(),
      },
  )
  print(json.dumps(json.load(urllib.request.urlopen(request, timeout=30))["methodResponses"][0]))
  """

  @doc "Asks the server at `url` to tell `to` of new mail. Returns its answer."
  def ask_for_push!(url, {user, password}, to, app),
    do: @push |> app!([url, user, password, to], app) |> Jason.decode!()

  @smtp """
  import smtplib, ssl, sys

  host, port, sender, recipient, user, password, subject = sys.argv[1:8]
  loose = ssl._create_unverified_context()
  if port == "465":
      server = smtplib.SMTP_SSL(host, 465, timeout=30, context=loose)
  else:
      server = smtplib.SMTP(host, int(port), timeout=30)
      if port == "587":
          server.starttls(context=loose)
  server.ehlo("app.example.net")
  if user:
      server.login(user, password)
  server.mail(sender)
  code, answer = server.rcpt(recipient)
  if code == 250:
      code, answer = server.data(f"From: {sender}\\r\\nTo: {recipient}\\r\\nSubject: {subject}\\r\\n\\r\\nHello\\r\\n")
  print(code, answer.decode())
  """

  @doc """
  Sends a message, signed in when `login` is `{user, password}`. Returns the answer to its
  recipient when that was refused, and to the message otherwise, as `{code, text}`.
  """
  def send!(host, port, from, to, login \\ {"", ""}, subject \\ "Hello") do
    {user, password} = login
    output = app!(@smtp, [host, "#{port}", from, to, user, password, subject])
    assert [code, text] = String.split(output, " ", parts: 2)
    {String.to_integer(code), text}
  end

  @sign_in """
  import smtplib, ssl, sys

  host, user, password = sys.argv[1:4]
  loose = ssl._create_unverified_context()
  print(smtplib.SMTP_SSL(host, 465, timeout=30, context=loose).login(user, password)[0])
  """

  @doc "Signs in to send mail, as `app` does on port 465. Returns the code of the answer."
  def sign_in_to_send!(host, {user, password}, app),
    do: @sign_in |> app!([host, user, password], app) |> String.to_integer()

  @imap """
  import imaplib, ssl, sys

  host, user, password = sys.argv[1:4]
  box = imaplib.IMAP4_SSL(host, 993, ssl_context=ssl._create_unverified_context(), timeout=30)
  box.login(user, password)
  box.select("INBOX")
  for number in box.search(None, "ALL")[1][0].split():
      print(box.fetch(number, "(BODY.PEEK[HEADER.FIELDS (SUBJECT)])")[1][0][1].decode().strip())
  """

  @doc "The subjects in the inbox of an account."
  def subjects!(host, {user, password}, app \\ @app) do
    for "Subject: " <> subject <- String.split(app!(@imap, [host, user, password], app), "\r\n"),
        do: subject
  end

  @certificate """
  import ssl, sys

  print(ssl.get_server_certificate((sys.argv[1], int(sys.argv[2])), timeout=30))
  """

  @doc "The certificate that is served at `port`, as PEM without its line breaks."
  def certificate!(host, port), do: plain(app!(@certificate, [host, "#{port}"]))

  @doc "The first certificate of `pem`, without its line breaks."
  def plain(pem) do
    [first | _] = String.split(pem, "-----END CERTIFICATE-----")
    String.replace(first, ["\r", "\n"], "")
  end
end
