{
  overlay,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.workers-control;
  inherit (import ./constants.nix)
    user
    group
    databaseName
    stateDirectory
    ;
  databaseUri = "postgresql+psycopg:///${databaseName}";
  socketDirectory = "/run/workers-control";
  socketPath = "${socketDirectory}/workers-control.sock";
  mailConfigSection = ''
    path = "${cfg.emailConfigurationFile}"
    with open(path) as handle:
        mail_config = json.load(handle)
    MAIL_SERVER = mail_config["MAIL_SERVER"]
    MAIL_PORT = mail_config["MAIL_PORT"]
    MAIL_USERNAME = mail_config["MAIL_USERNAME"]
    MAIL_PASSWORD = mail_config["MAIL_PASSWORD"]
    MAIL_DEFAULT_SENDER = mail_config["MAIL_DEFAULT_SENDER"]
    MAIL_ADMIN = mail_config["MAIL_ADMIN"]
    MAIL_ENCRYPTION_TYPE = "${cfg.emailEncryptionType}"
  '';
  pythonEnv = pkgs.python3.withPackages (p: [
    p.workers-control
    p.psycopg
    p.flask
    p.alembic
  ]);
  configFile = pkgs.writeText "workers-control.cfg" ''
    import secrets
    import json
    import os

    def load_or_create(path):
        try:
            with open(path) as handle:
                result = handle.read()
        except FileNotFoundError:
            result = secrets.token_hex(50)
            with open(path, "w") as handle:
                handle.write(result)
            os.chmod(path, 0o600)
        return result

    SECRET_KEY = load_or_create("${stateDirectory}/secret_key")
    SECURITY_PASSWORD_SALT = load_or_create("${stateDirectory}/password_salt")
    SQLALCHEMY_DATABASE_URI = "${databaseUri}"
    FORCE_HTTPS = ${if cfg.enableHttps then "True" else "False"}
    SERVER_NAME = "${cfg.hostName}";
    AUTO_MIGRATE = ${if cfg.autoMigrate then "True" else "False"}
    DEFAULT_USER_TIMEZONE = "${cfg.defaultUserTimezone}"
    ALLOWED_OVERDRAW_MEMBER = "${toString cfg.allowedOverdrawMember}"
    ACCEPTABLE_RELATIVE_ACCOUNT_DEVIATION = ${toString cfg.acceptableRelativeAccountDeviation}
    PAYOUT_FACTOR_CALCULATION_WINDOW = ${toString cfg.payoutFactorCalculationWindow}
    ${mailConfigSection}
  '';

  manageCommand = pkgs.writeShellApplication {
    name = "workers-control-manage";
    runtimeInputs = [ pythonEnv ];
    text = ''
      cd ${stateDirectory}
      FLASK_APP=workers_control.flask.wsgi:app \
      MPLCONFIGDIR=${stateDirectory} \
      WOCO_CONFIGURATION_PATH=${configFile} \
      flask "$@"
    '';
  };
in
{
  imports = [ ./backup.nix ];
  options.services.workers-control = {
    enable = lib.mkEnableOption "workers-control";
    enableHttps = lib.mkEnableOption "HTTPS connections to workers-control app";
    emailConfigurationFile = lib.mkOption {
      type = lib.types.str;
      description = ''
        Path to a json file containing the mail configuration in the
        following format:

        {
          "MAIL_SERVER": "mail.server.example",
          "MAIL_PORT": "465",
          "MAIL_USERNAME": "username@mail.server.example",
          "MAIL_PASSWORD": "my secret mail password",
          "MAIL_DEFAULT_SENDER": "sender.address@mail.server.example",
          "MAIL_ADMIN": "admin.address@mail.server.example"
        }

        This must be a runtime path (e.g. "/run/secrets/mail.json"). Do NOT assign a
        Nix path literal (e.g. ./mail.json) or the result of
        pkgs.writeText: those expressions cause the file to be copied
        into the world-readable Nix store. Path literals and writeText
        are only acceptable inside test VMs.
      '';
    };
    emailEncryptionType = lib.mkOption {
      type = lib.types.enum [
        "ssl"
        "tls"
      ];
      description = ''
        The encryption scheme that will be used when sending email.
      '';
    };
    hostName = lib.mkOption {
      type = lib.types.str;
      description = ''
        Hostname where the server can be reached.
      '';
      example = "my.server.example";
    };
    defaultUserTimezone = lib.mkOption {
      type = lib.types.str;
      description = ''
        The default timezone for users. This must be a valid timezone
        string as found in the tz database.
      '';
      example = "Europe/Berlin";
      default = "UTC";
    };
    allowedOverdrawMember = lib.mkOption {
      type = lib.types.either lib.types.ints.unsigned (lib.types.enum [ "unlimited" ]);
      description = ''
        How many hours a member's account may be overdrawn when they
        register a consumption. Set to "unlimited" to allow
        unlimited overdraw.
      '';
      example = "unlimited";
      default = 0;
    };
    acceptableRelativeAccountDeviation = lib.mkOption {
      type = lib.types.ints.unsigned;
      description = ''
        The deviation of an account's balance from zero that is still
        deemed acceptable, in percent of the account's expected
        transfer value. For example, a company with a balance of -1000
        hours on its means-of-production account and plans whose
        means-of-production costs total 10000 hours deviates by 10%.
        The application may highlight accounts that deviate by more
        than this.
      '';
      default = 33;
    };
    payoutFactorCalculationWindow = lib.mkOption {
      type = lib.types.ints.positive;
      description = ''
        The time window in days over which the payout factor is
        calculated.
      '';
      default = 180;
    };
    autoMigrate = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to run database migrations automatically. When enabled, a
        oneshot systemd service runs `workers-control-manage db upgrade
        head` before uwsgi and the email worker start, and AUTO_MIGRATE
        is set to True in the application configuration. When disabled,
        no migrations are performed automatically; operators must run
        them via `workers-control-manage db upgrade head`.
      '';
    };
  };
  config = lib.mkIf cfg.enable {
    nixpkgs.overlays = [ overlay ];
    environment.systemPackages = [
      manageCommand
    ];
    services.postgresql = {
      enable = true;
      ensureDatabases = [ databaseName ];
      ensureUsers = [
        {
          name = user;
          ensureDBOwnership = true;
        }
      ];
    };
    services.nginx = {
      enable = true;
      recommendedGzipSettings = true;
      virtualHosts."${cfg.hostName}" = {
        forceSSL = cfg.enableHttps;
        enableACME = cfg.enableHttps;
        locations."/".extraConfig = ''
          uwsgi_pass unix:${socketPath};
          uwsgi_read_timeout 300;
        '';
      };
    };
    services.uwsgi = {
      enable = true;
      plugins = [ "python3" ];
      capabilities = [ "CAP_NET_BIND_SERVICE" ];
      instance = {
        type = "emperor";
        vassals.workers-control = {
          env = [
            "WOCO_CONFIGURATION_PATH=${configFile}"
            "MPLCONFIGDIR=${stateDirectory}"
          ];
          type = "normal";
          enable-threads = true;
          master = true;
          workers = 1;
          socket = "${socketPath}";
          chmod-socket = 660;
          chown-socket = "${user}:nginx";
          module = "workers_control.flask.wsgi:app";
          pythonPackages =
            self: with self; [
              workers-control
              psycopg
            ];
          immediate-uid = user;
          need-app = true;
        };
      };
    };
    systemd.tmpfiles.rules = [
      "d ${stateDirectory} 770 ${user} ${group}"
      "d ${socketDirectory} 770 ${user} ${group}"
    ];
    systemd.services.postgresql = {
      wantedBy = [ "uwsgi.service" ];
      before = [ "uwsgi.service" ];
    };
    systemd.services.workers-control-migrate = lib.mkIf cfg.autoMigrate {
      description = "Workers Control database migrations";
      wantedBy = [
        "uwsgi.service"
        "workers-control-email-worker.service"
      ];
      before = [
        "uwsgi.service"
        "workers-control-email-worker.service"
      ];
      after = [ "postgresql.service" ];
      requires = [ "postgresql.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = user;
        Group = group;
        ExecStart = "${lib.getExe manageCommand} db upgrade head";
      };
    };
    systemd.services.workers-control-email-worker = {
      description = "Workers Control email sending worker";
      wantedBy = [ "multi-user.target" ];
      after = [
        "network.target"
        "postgresql.service"
      ];
      requires = [ "postgresql.service" ];
      environment = {
        WOCO_CONFIGURATION_PATH = "${configFile}";
        MPLCONFIGDIR = "${stateDirectory}";
      };
      serviceConfig = {
        Type = "simple";
        User = user;
        Group = group;
        WorkingDirectory = stateDirectory;
        ExecStart = "${pythonEnv}/bin/flask --app workers_control.flask.wsgi:app send-emails";
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };
    users = {
      users.nginx.extraGroups = [ group ];
      users.${user} = {
        isSystemUser = true;
        home = stateDirectory;
        inherit group;
      };
      groups.${group} = { };
    };
  };
}
