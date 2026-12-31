defmodule HomelabWeb.Api.V1.FallbackController do
  use HomelabWeb, :controller

  alias Homelab.Backups.Failure

  def call(conn, {:error, :not_found}) do
    conn
    |> put_status(:not_found)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error, status: 404, message: "Resource not found")
  end

  def call(conn, {:error, %Ecto.Changeset{} = changeset}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error, changeset: changeset)
  end

  def call(conn, {:error, {:missing_required_env, keys}}) do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error,
      status: 422,
      message: "Missing required environment variables: #{Enum.join(keys, ", ")}"
    )
  end

  def call(conn, {:error, {:undeploy_failed, reason}}) do
    conn
    |> put_status(:bad_gateway)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error, status: 502, message: "Container removal failed: #{inspect(reason)}")
  end

  def call(conn, {:error, {:dns_deletion_failed, failures}}) do
    conn
    |> put_status(:bad_gateway)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error,
      status: 502,
      message:
        "DNS records could not be deleted, so the deployment was kept: " <>
          Homelab.Networking.describe_deletion_failure(failures)
    )
  end

  def call(conn, {:error, :held_for_backup}) do
    conn
    |> put_status(:conflict)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error,
      status: 409,
      message: "A backup or restore of this deployment is running; try again when it is done"
    )
  end

  def call(conn, {:error, {:moving_to_own_network, _id}}) do
    conn
    |> put_status(:conflict)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error,
      status: 409,
      message:
        "This deployment is being moved onto a network of its own; try again when it is done"
    )
  end

  def call(conn, {:error, :restore_in_flight = reason}) do
    conn
    |> put_status(:conflict)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error, status: 409, message: Failure.describe(reason).summary)
  end

  def call(conn, {:error, reason}) when reason in [:no_archive_manifest, :no_mounts_recorded] do
    conn
    |> put_status(:unprocessable_entity)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error, status: 422, message: Failure.describe(reason).summary)
  end

  def call(conn, {:error, reason}) do
    conn
    |> put_status(:internal_server_error)
    |> put_view(json: HomelabWeb.Api.V1.ErrorJSON)
    |> render(:error, status: 500, message: inspect(reason))
  end
end
