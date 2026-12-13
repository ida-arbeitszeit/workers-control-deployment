{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.workers-control;
  backupCfg = cfg.backup;
  inherit (import ./constants.nix)
    user
    group
    databaseName
    stateDirectory
    ;
  postgresql = config.services.postgresql.package;
  backupDirectory = lib.escapeShellArg backupCfg.directory;
  migrateSection =
    if cfg.autoMigrate then
      ''
        echo "Running database migrations"
        systemctl restart workers-control-migrate.service
      ''
    else
      ''
        echo "autoMigrate is disabled. If the backup was made with an older"
        echo "version, run: workers-control-manage db upgrade head"
      '';
  restoreCommand = pkgs.writeShellApplication {
    name = "workers-control-restore";
    runtimeInputs = [
      postgresql
      pkgs.coreutils
      pkgs.util-linux
      config.systemd.package
    ];
    text = ''
      if [ "$#" -ne 1 ]; then
        echo "Usage: workers-control-restore <backup directory>" >&2
        echo >&2
        echo "Replaces the workers-control database and secrets with the" >&2
        echo "contents of <backup directory>, as written by" >&2
        echo "workers-control-backup.service." >&2
        exit 2
      fi
      source_directory="$1"
      dump="$source_directory/database.dump"
      if [ "$(id -u)" -ne 0 ]; then
        echo "workers-control-restore must be run as root" >&2
        exit 1
      fi
      if [ ! -s "$dump" ]; then
        echo "No database dump found at $dump" >&2
        exit 1
      fi

      echo "Stopping workers-control services"
      systemctl stop uwsgi.service workers-control-email-worker.service

      echo "Recreating database ${databaseName}"
      runuser -u postgres -- dropdb --force --if-exists ${databaseName}
      runuser -u postgres -- createdb --owner=${user} ${databaseName}

      echo "Restoring database from $dump"
      # The dump is passed on stdin so that the source directory may be
      # readable by root only.
      runuser -u ${user} -- pg_restore \
        --no-owner \
        --no-privileges \
        --exit-on-error \
        --dbname=${databaseName} \
        < "$dump"

      for name in secret_key password_salt; do
        if [ -e "$source_directory/$name" ]; then
          echo "Restoring $name"
          install -o ${user} -g ${group} -m 600 \
            "$source_directory/$name" "${stateDirectory}/$name"
        fi
      done

      ${migrateSection}
      echo "Starting workers-control services"
      systemctl start uwsgi.service workers-control-email-worker.service
    '';
  };
in
{
  options.services.workers-control.backup = {
    enable = lib.mkEnableOption ''
      dumps of the workers-control database and secrets for backups, and
      the `workers-control-restore` command
    '';
    directory = lib.mkOption {
      type = lib.types.str;
      default = "/var/backup/workers-control";
      description = ''
        Directory the dump is written to. It contains `database.dump`,
        `secret_key` and `password_salt`. Add this path to the `paths` of
        your backup job.
      '';
    };
    triggeredBy = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [
        "restic-backups-offsite.service"
        "borgbackup-job-nas.service"
      ];
      description = ''
        Systemd units, usually those of a backup job, that should create a
        fresh dump right before they run. If the dump fails, the unit is
        not started.
      '';
    };
  };
  config = lib.mkIf (cfg.enable && backupCfg.enable) {
    environment.systemPackages = [ restoreCommand ];
    systemd.tmpfiles.rules = [
      "d ${backupCfg.directory} 700 ${user} ${group}"
    ];
    systemd.services.workers-control-backup = {
      description = "Workers Control data dump for backup";
      requires = [ "postgresql.service" ];
      after = [ "postgresql.service" ];
      requiredBy = backupCfg.triggeredBy;
      before = backupCfg.triggeredBy;
      path = [
        postgresql
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        User = user;
        Group = group;
        UMask = "0077";
      };
      script = ''
        cd ${backupDirectory}
        pg_dump --format=custom --compress=0 --file=database.dump.tmp ${databaseName}
        mv database.dump.tmp database.dump
        for name in secret_key password_salt; do
          if [ -e "${stateDirectory}/$name" ]; then
            cp "${stateDirectory}/$name" "$name.tmp"
            mv "$name.tmp" "$name"
          fi
        done
      '';
    };
  };
}
