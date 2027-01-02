# Development

## Running from source

Elixir 1.19.5 and Erlang/OTP 28.3.3 (see [.tool-versions](../.tool-versions)).

```bash
# Both databases: the app does not start without the Oban one
docker compose up -d postgres oban-postgres

mix setup
mix phx.server
```

Open <http://localhost:4000>. In development the app uses the Docker socket of your own machine.

To run the whole app in Docker, with the source mounted and the two databases beside it:

```bash
HOMELAB_BASE_DOMAIN=homelab.example.com docker compose up --build
```

`HOMELAB_BASE_DOMAIN` is required, in `.env` or the environment. The `app` service:

- finds the databases by service name (`DB_HOST`, `DB_PORT`, `DB_OBAN_HOST`, `DB_OBAN_PORT`). `config/dev.exs` reads those, and defaults to `localhost:5433` and `5434` for `mix phx.server`
- listens on `0.0.0.0`, because `HOMELAB_DEV_LISTEN_ALL=true`
- mounts the host's `/var/run/docker.sock`
- never makes a Postgres of its own; only production does

`./build_from_scratch.sh dev` runs the same stack, after [deleting what HIAB made on this machine](operations.md#starting-over).

## Tests

```bash
mix test              # or: mix test --failed
mix precommit         # warnings as errors, unused deps, format, tests
```

`mix test` leaves out the tests tagged `:integration`. Most of those create and remove containers, networks and Swarm services on a real Docker daemon. Run them against two throwaway `docker:27-dind` daemons, one that is a Swarm manager and one that is not, never against the host's `/var/run/docker.sock`. `DnsReadinessTest` and `TlsProbeTest` reach the internet (example.com and github.com).

The daemons need a DNS server of their own and no search domain, as below. Otherwise they take your machine's search domain, and if that has wildcard DNS, the name of a container that isn't up yet leads the tests to a real server.

```bash
docker run -d --privileged --name hiab-test-dind --dns 1.1.1.1 --dns-search . \
  -p 127.0.0.1:2375:2375 -e DOCKER_TLS_CERTDIR= docker:27-dind
timeout 60 sh -c 'until docker -H tcp://127.0.0.1:2375 info > /dev/null 2>&1; do sleep 1; done'
docker -H tcp://127.0.0.1:2375 swarm init

docker run -d --privileged --name hiab-test-dind-plain --dns 1.1.1.1 --dns-search . \
  -p 127.0.0.1:2376:2375 -e DOCKER_TLS_CERTDIR= docker:27-dind
timeout 60 sh -c 'until docker -H tcp://127.0.0.1:2376 info > /dev/null 2>&1; do sleep 1; done'

HOMELAB_TEST_DOCKER_URL=http://127.0.0.1:2375 HOMELAB_TEST_PLAIN_DOCKER_URL=http://127.0.0.1:2376 \
  mix test --only integration

docker rm -f hiab-test-dind hiab-test-dind-plain
```

CI runs them the same way, in the "Integration (Docker)" job of [ci.yml](../.github/workflows/ci.yml).

## Screenshots in the docs

The images in `docs/images/` come from a throwaway install at `homelab.example.com`, with made-up names. Use the same kind of install to replace one: never a real one, because its hostnames, addresses and people would be in the picture.

## Playbooks

Playbooks for contributors and coding agents are in [docs/agent/](agent/README.md) and [AGENTS.md](../AGENTS.md).
