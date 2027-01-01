defmodule Homelab.Behaviours.SignInProvider do
  @moduledoc """
  A kind of sign-in provider HIAB can register clients at: what it may do there, and the
  OpenID Connect clients it makes, changes and deletes.

  HIAB changes and deletes only what it made. An implementation is given the client it
  returned from `c:create_client/2`, never one it looked up, and makes sure that what is
  there under that id is still HIAB's.

  Every `access` and `client` is a map with string keys that can be stored as JSON. What is
  in them is the implementation's own, besides the keys a `t:client/0` names.
  """

  alias Homelab.SignInProviders.Http

  @typedoc "Where the provider is and what HIAB signs in to its API with."
  @type access :: %{String.t() => term()}

  @typedoc """
  A client as it has to be: what people see it as, the id HIAB would like it to have, the
  addresses a sign-in may come back to, and whether the provider may say that email
  addresses are verified.
  """
  @type spec :: %{
          name: String.t(),
          slug: String.t(),
          redirect_uris: [String.t()],
          post_logout_redirect_uris: [String.t()],
          verified_emails?: boolean()
        }

  @typedoc """
  A client HIAB made. Has `"issuer"`, `"client_id"`, `"client_secret"` and
  `"redirect_uris"`, and what the implementation needs to change or delete it.
  """
  @type client :: %{String.t() => term()}

  @typedoc """
    * `version` - the provider's version, when it says
    * `missing` - what the access may not do, each as a phrase such as "create applications"
    * `left_over` - what a check made to find that out and could not delete
    * `emails_verified?` - whether the provider's email addresses are ones people can't
      give themselves
  """
  @type report :: %{
          required(:version) => String.t() | nil,
          required(:missing) => [String.t()],
          required(:left_over) => [String.t()],
          required(:emails_verified?) => boolean(),
          optional(atom()) => term()
        }

  @typedoc """
  Why something was not done. `{:not_ours, name}` is about an object that is there in the
  place of HIAB's, `{:left_over, names, problem}` is a problem that leaves behind what is
  named, and `{:may_be_left_over, name, problem}` one where the provider's answer was lost.
  """
  @type problem ::
          Http.problem()
          | {:not_ours, String.t()}
          | {:left_over, [String.t()], problem()}
          | {:may_be_left_over, String.t(), problem()}

  @callback driver_id() :: String.t()
  @callback display_name() :: String.t()

  @doc "Asks the provider what it is and what the access may do there."
  @callback check(access()) :: {:ok, report()} | {:error, problem()}

  @doc "Asks a provider HIAB uses whether it answers, without making anything there."
  @callback status(access()) ::
              {:ok, %{version: String.t() | nil, emails_verified?: boolean()}}
              | {:error, problem()}

  @callback create_client(access(), spec()) :: {:ok, client()} | {:error, problem()}

  @doc "The client with the secret it has there now, which somebody may have changed."
  @callback read_client(access(), client()) :: {:ok, client()} | {:error, problem()}

  @doc "Makes the client what `spec` says. Returns it with the secret it has there now."
  @callback change_client(access(), client(), spec()) :: {:ok, client()} | {:error, problem()}

  @doc "Deletes the client. One that is gone already is deleted."
  @callback delete_client(access(), client()) :: :ok | {:error, problem()}
end
