defmodule Asciinema.Repo.Migrations.AddRunTokenToStreams do
  use Ecto.Migration

  def change do
    alter table(:streams) do
      add :run_token, :string
    end
  end
end
