defmodule Homelab.LiveBrowser do
  @moduledoc """
  Opens `https://` addresses at the Traefik of an `:integration` test
  (`Homelab.LiveApp.start_traefik!/1`), from a container next to it: none of them is in DNS,
  and no certificate is for them.
  """

  alias Homelab.{LiveApp, StackDaemon, SwarmTestDaemon}
  alias Homelab.LiveStack

  @image "python:3-alpine"

  # Reads a request as JSON from its second argument and prints the answer as JSON, both in
  # base64. `flow` answers Authentik's sign-in pages the way the page of Authentik does.
  @script """
  import base64, http.client, http.cookiejar, json, re, ssl, sys
  import urllib.error, urllib.parse, urllib.request

  class Connection(http.client.HTTPSConnection):
      def connect(self):
          import socket
          context = ssl._create_unverified_context()
          raw = socket.create_connection(("homelab-traefik", 443), 30)
          self.sock = context.wrap_socket(raw, server_hostname=self.host)

  class Https(urllib.request.HTTPSHandler):
      def https_open(self, request):
          return self.do_open(Connection, request)

  class Stay(urllib.request.HTTPRedirectHandler):
      def redirect_request(self, *_):
          return None

  jar = http.cookiejar.CookieJar()
  opener = urllib.request.build_opener(Https(), Stay(), urllib.request.HTTPCookieProcessor(jar))

  def ask(method, url, headers, body=None):
      request = urllib.request.Request(url, data=body, headers=headers, method=method)
      try:
          answer = opener.open(request, timeout=30)
      except urllib.error.HTTPError as error:
          answer = error
      return answer.status, dict(answer.headers), answer.read()

  def flow(page, slug, query, answers):
      root = re.match(r"https://[^/]+", page).group(0)
      ask("GET", page, {"Accept": "text/html"})
      url = f"{root}/api/v3/flows/executor/{slug}/?" + urllib.parse.urlencode({"query": query})
      json_ = {"Accept": "application/json", "Content-Type": "application/json"}
      status, headers, body = ask("GET", url, json_)
      for _ in range(10):
          if status in (301, 302, 303):
              status, headers, body = ask("GET", urllib.parse.urljoin(url, headers["Location"]), json_)
              continue
          stage = json.loads(body)
          component = stage["component"]
          if component == "xak-flow-redirect":
              return urllib.parse.urljoin(root, stage["to"])
          if component not in answers:
              raise SystemExit(f"no answer to {component}: {stage}")
          csrf = next((c.value for c in jar if c.name == "authentik_csrf"), "")
          sent = json.dumps({"component": component, **answers[component]}).encode()
          status, headers, body = ask("POST", url, {**json_, "X-authentik-CSRF": csrf, "Referer": page}, sent)
      raise SystemExit(f"the flow did not end: {status} {body[:300]}")

  def browse(url, until, answers):
      visited = []
      for _ in range(20):
          if until and url.startswith(until):
              return {"url": url, "status": None, "body": "", "visited": visited}
          visited.append(url)
          status, headers, body = ask("GET", url, {"Accept": "text/html", "User-Agent": "Mozilla/5.0"})
          if status not in (301, 302, 303, 307, 308):
              return {"url": url, "status": status, "body": body.decode(errors="replace"), "visited": visited}
          url = urllib.parse.urljoin(url, headers["Location"])
          page = re.search(r"/if/flow/([^/]+)/\\?(.*)", url)
          if page:
              url = flow(url, page.group(1), page.group(2), answers)
      raise SystemExit(f"too many redirects: {visited}")

  asked = json.loads(base64.b64decode(sys.argv[2]))
  if sys.argv[1] == "ask":
      body = base64.b64decode(asked["body"]) or None
      status, headers, body = ask(asked["method"], asked["url"], asked["headers"], body)
      told = {"status": status, "headers": headers, "body": base64.b64encode(body).decode()}
  else:
      told = [browse(url, asked["until"], asked["answers"]) for url in asked["urls"]]
  print(base64.b64encode(json.dumps(told).encode()).decode())
  """

  @doc "Starts the container the addresses are opened from, and returns its id."
  def start! do
    SwarmTestDaemon.pull!(@image)

    LiveStack.start_container!("hiabtest-browser", %{
      "Image" => @image,
      "Cmd" => ["sleep", "100000"],
      "Env" => ["SCRIPT=#{@script}"],
      "HostConfig" => %{"NetworkMode" => LiveApp.ingress()}
    })
  end

  @doc "Has HIAB ask its sign-in provider from there too."
  def asks_the_provider!(browser) do
    StackDaemon.put_env(:sign_in_provider_req_options,
      plug: fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        answer =
          run!(browser, "ask", %{
            method: conn.method,
            url: "https://#{conn.host}#{conn.request_path}?#{conn.query_string}",
            headers: Map.new(conn.req_headers),
            body: Base.encode64(body)
          })

        type = answer["headers"]["Content-Type"] || "text/plain"

        conn
        |> Plug.Conn.put_resp_header("content-type", type)
        |> Plug.Conn.resp(answer["status"], Base.decode64!(answer["body"]))
      end
    )
  end

  @doc "Sends one request, and returns its `status`, `headers` and `body`."
  def ask!(browser, method, url, headers, body \\ "") do
    asked = %{method: method, url: url, headers: headers, body: Base.encode64(body)}
    Map.update!(run!(browser, "ask", asked), "body", &Base.decode64!/1)
  end

  @doc """
  Opens `urls` one after the other in one browser, going along with every redirect and
  signing in at Authentik with `username` and `password` where it asks. Stops at an address
  that starts with `until`. Returns for each the `url` it ended at, its `status` and `body`,
  and the addresses `visited`.
  """
  def open!(browser, urls, username, password, until \\ nil) do
    run!(browser, "browse", %{
      urls: urls,
      until: until,
      answers: %{
        "ak-stage-identification" => %{uid_field: username},
        "ak-stage-password" => %{password: password}
      }
    })
  end

  defp run!(browser, what, asked) do
    command = [
      "python",
      "-c",
      "import os; exec(os.environ['SCRIPT'])",
      what,
      asked |> Jason.encode!() |> Base.encode64()
    ]

    case LiveApp.exec!(browser, command) do
      {0, answer} -> answer |> Base.decode64!() |> Jason.decode!()
      {code, output} -> raise "#{what} ended with #{code}: #{output}"
    end
  end
end
