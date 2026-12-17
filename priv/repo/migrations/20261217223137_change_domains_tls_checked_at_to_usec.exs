defmodule Homelab.Repo.Migrations.ChangeDomainsTlsCheckedAtToUsec do
  use Ecto.Migration

  # `tls_checked_at` is when the handshake started, and `TlsObserver` keeps the newest
  # handshake by comparing it. At whole seconds two checks started in the same second
  # tie, and the one that finished last would win whichever started first.
  def change do
    alter table(:domains) do
      modify :tls_checked_at, :utc_datetime_usec, from: :utc_datetime
    end
  end
end
