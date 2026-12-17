defmodule Homelab.Repo.Migrations.WidenTlsIssuerAndMatchedName do
  use Ecto.Migration

  # Both are copied from the certificate a domain serves: the issuer's distinguished name
  # and the subject alternative name that covered the domain. X.509 puts no 255-character
  # limit on either, and at varchar(255) a longer one could never be recorded.
  def change do
    alter table(:domains) do
      modify :tls_matched_name, :text, from: :string
      modify :tls_issuer, :text, from: :string
    end
  end
end
