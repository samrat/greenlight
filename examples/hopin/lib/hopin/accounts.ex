defmodule Hopin.Accounts do
  @moduledoc """
  Rider and corporate company accounts for the HopIn ride-hailing demo.
  """

  import Ecto.Query
  alias Hopin.Accounts.{Company, Rider}
  alias Hopin.Repo

  def list_companies do
    from(c in Company, order_by: [asc: c.name])
    |> Repo.all()
  end

  def get_company(id), do: Repo.get(Company, id)
  def get_company_by_slug(slug), do: Repo.get_by(Company, slug: slug)

  def create_company(attrs) do
    %Company{}
    |> Company.changeset(attrs)
    |> Repo.insert()
  end

  def list_riders do
    from(r in Rider, order_by: [asc: r.name], preload: [:company, :home_city])
    |> Repo.all()
  end

  def get_rider(id) do
    Rider
    |> Repo.get(id)
    |> Repo.preload([:company, :home_city])
  end

  def get_rider_by_email(email) do
    Rider
    |> Repo.get_by(email: email)
    |> Repo.preload([:company, :home_city])
  end

  def create_rider(attrs) do
    %Rider{}
    |> Rider.changeset(attrs)
    |> Repo.insert()
  end
end
