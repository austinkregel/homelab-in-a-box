defmodule Homelab.Deployments.EnvVar do
  @moduledoc """
  One environment variable of a deployment. `Homelab.Deployments.Environment` is the only
  reader and writer.

  `value` is always `Homelab.Crypto` ciphertext, whether or not the variable is `secret`.
  `secret` decides only whether the UI and the API mask it.

  `origin` is who set it, which decides what it takes precedence over and who may change it:

    * `:operator`: entered in HIAB or sent to the API.
    * `:platform`: set by HIAB, such as a generated password or one taken over from an
      imported container. A release step may write it again; it never overwrites an
      `:operator` value.
    * `:compose`: from a compose file imported before values were encrypted. It was a default
      of the app's template then, so what HIAB works out for the container (the OIDC, GPU and
      VPN firewall variables) still takes precedence over it.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{}

  schema "deployment_env" do
    field :key, :string
    field :value, :string, redact: true
    field :origin, Ecto.Enum, values: [:operator, :platform, :compose]
    field :secret, :boolean, default: true

    belongs_to :deployment, Homelab.Deployments.Deployment

    timestamps()
  end
end
