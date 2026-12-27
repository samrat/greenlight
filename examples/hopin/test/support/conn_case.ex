defmodule HopinWeb.ConnCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint HopinWeb.Endpoint

      use HopinWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import Phoenix.LiveViewTest
      import HopinWeb.ConnCase
    end
  end

  setup tags do
    Hopin.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
