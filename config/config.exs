# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :asciinema, version: System.get_env("VERSION")

config :asciinema, :session_opts,
  store: :cookie,
  key: "_asciinema_key",
  signing_salt: "qJL+3s0T",
  same_site: "Lax"

config :asciinema,
  ecto_repos: [Asciinema.Repo],
  generators: [timestamp_type: :utc_datetime]

# Configures the public endpoint
config :asciinema, AsciinemaWeb.Endpoint,
  adapter: Phoenix.Endpoint.Cowboy2Adapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [
      html: AsciinemaWeb.ErrorHTML,
      json: AsciinemaWeb.ErrorJSON,
      txt: AsciinemaWeb.ErrorTEXT,
      svg: AsciinemaWeb.ErrorTEXT,
      xml: AsciinemaWeb.ErrorTEXT
    ],
    layout: false
  ],
  live_view: [signing_salt: "F3BMP7k9SZ-Y2SMJ"],
  pubsub_server: Asciinema.PubSub

# Configures the admin endpoint
config :asciinema, AsciinemaAdmin.Endpoint,
  adapter: Phoenix.Endpoint.Cowboy2Adapter,
  url: [host: "localhost"],
  render_errors: [
    formats: [html: AsciinemaAdmin.ErrorHTML],
    layout: false
  ],
  live_view: [signing_salt: "F3BMP7k9SZ-Y2SMJ"],
  pubsub_server: Asciinema.PubSub

# Serving the admin panel at /admin on the main endpoint is opt-in
config :asciinema, AsciinemaWeb.Plug.AdminGate, enabled: false

# Configures Elixir's Logger
config :logger, :console,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

config :asciinema, :logger, [
  {:handler, :sentry, Sentry.LoggerHandler,
   %{
     config: %{
       metadata: [:file, :line],
       rate_limiting: [max_events: 10, interval: _1_second = 1_000]
     }
   }}
]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["password", "run_token"]

config :phoenix_template, :format_encoders,
  cast: Jason,
  svg: Phoenix.HTML.Engine,
  xml: Phoenix.HTML.Engine

config :mime, :types, %{
  "application/x-asciicast" => ["cast"]
}

config :asciinema, Asciinema.Emails.Mailer, adapter: Swoosh.Adapters.Local

config :sentry,
  environment_name: config_env(),
  client: Sentry.HackneyClient,
  enable_source_code_context: true,
  root_source_code_paths: [File.cwd!()],
  tags: %{env: config_env()},
  in_app_module_allow_list: [Asciinema],
  before_send: {Asciinema.SentryFilter, :before_send}

config :asciinema, Asciinema.FileStore, adapter: Asciinema.FileStore.Local
config :asciinema, Asciinema.FileStore.Local, path: "uploads/"

config :asciinema, Asciinema.FileCache,
  path: "cache/",
  buckets: [
    cast: 60 * 60 * 24 * 30,
    cast_zst: 60 * 60 * 24 * 30,
    cast_gz: 60 * 60 * 24 * 30,
    txt: 60 * 60 * 24 * 30,
    txt_zst: 60 * 60 * 24 * 30,
    txt_gz: 60 * 60 * 24 * 30,
    svg: 60 * 60 * 24 * 30,
    svg_zst: 60 * 60 * 24 * 30,
    svg_gz: 60 * 60 * 24 * 30,
    png: 60 * 60 * 24 * 30
  ]

config :asciinema, AsciinemaWeb.PngGenerator, font_family: "monospace"

config :asciinema, AsciinemaWeb.DefaultAvatar, adapter: AsciinemaWeb.DefaultAvatar.Identicon

config :asciinema, Oban,
  repo: Asciinema.Repo,
  queues: [default: 5, emails: 5, maintenance: 5],
  pruner: [max_age: {1, :hour}],
  cron: [
    crontab: [
      {"0 * * * *", Asciinema.Workers.DeleteUnclaimedRecordings},
      {"* * * * *", Asciinema.Workers.MarkOfflineStreams},
      {"* * * * *", Asciinema.Workers.RescheduleStreams},
      {"0 3 * * *", Asciinema.Workers.RecomputePopularityScores},
      {"*/5 * * * *", Asciinema.Workers.RecomputeDirtyPopularityScores}
    ]
  ],
  lifeline: Oban.Lifeline,
  reindexer: Oban.Reindexer

config :tzdata, :autoupdate, :disabled

config :elixir, :time_zone_database, Tzdata.TimeZoneDatabase

librejs_license =
  "/* @license magnet:?xt=urn:btih:8e4f440f4c65981c5bf93c76d35135ba5064d8b7&dn=apache-2.0.txt Apache-2.0 */"

librejs_license_end = "/* @license-end */"

# Keep the version in sync with the nixpkgs esbuild (see flake.nix).
# MIX_ESBUILD_PATH, set by the nix shells, skips the binary download.
config :esbuild,
  version: "0.27.2",
  path: System.get_env("MIX_ESBUILD_PATH"),
  default: [
    args:
      ~w(js/app.js js/iframe.js --bundle --target=es2022 --outdir=../priv/static/assets --external:/fonts/* --external:/images/*) ++
        ["--banner:js=#{librejs_license}", "--footer:js=#{librejs_license_end}"],
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ],
  admin: [
    args:
      ~w(js/admin.js css/admin.css --bundle --target=es2022 --outdir=../priv/static/assets --entry-names=[name] --external:/fonts/* --external:/images/*) ++
        ["--banner:js=#{librejs_license}", "--footer:js=#{librejs_license_end}"],
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => Path.expand("../deps", __DIR__)}
  ],
  # Browser targets support light-dark(); esbuild lowers newer CSS syntax as needed.
  css: [
    args:
      ~w(css/app.css css/iframe.css --bundle --target=chrome123,firefox120,safari17.5 --outdir=../priv/static/assets --entry-names=[name] --external:/fonts/* --external:/images/*),
    cd: Path.expand("../assets", __DIR__)
  ]

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
