Workers Control deployment utilities
====================================

The `nix flake`_ defined in this repository provides a NixOS
module. This module allows NixOS administrators to setup a basic
instance of the workers control app (latest).


Management commands
====================

The NixOS module provides a management command, `workers-control-manage`,
which can be used by server admins to invite accountants to the app
and provides access to alembic, a tool for database migrations::

  workers-control-manage --help


Backup
======

``services.workers-control.backup`` writes a dump of
everything worth backing up into a directory for your backup tool
(e.g. ``services.restic.backups`` or ``services.borgbackup.jobs``) to
pick up:

- ``database.dump``: the PostgreSQL database
- ``secret_key`` and ``password_salt``

Example with restic and an S3 bucket::

  services.workers-control.backup = {
    enable = true;
    triggeredBy = [ "restic-backups-offsite.service" ];
  };
  services.restic.backups.offsite = {
    initialize = true;
    paths = [ config.services.workers-control.backup.directory ];
    repository = "s3:https://s3.eu-central-1.amazonaws.com/example-bucket/workers-control";
    passwordFile = "/run/secrets/restic-password";
    # Contains AWS_ACCESS_KEY_ID=... and AWS_SECRET_ACCESS_KEY=...
    environmentFile = "/run/secrets/restic-s3-credentials";
    timerConfig.OnCalendar = "daily";
    pruneOpts = [ "--keep-daily 7" "--keep-weekly 5" "--keep-monthly 12" ];
  };

To restore, get the backed up directory back onto the machine
and run ``workers-control-restore`` as root. It stops the app, replaces
the database and secrets, runs pending migrations (if ``autoMigrate``
is enabled) and starts the app again::

  restic-offsite restore latest --target /root/restore
  workers-control-restore /root/restore/var/backup/workers-control


Update dependencies
===================

The update process is as follows:

- Make sure that you have checked out the newest version of this
  repository on your local machine.
- Run ``nix flake update --commit-lock-file`` to update all the flake
  inputs
- Run the tests via ``nix flake check``
- Create a pull request on github

There is a python script in this repository
that creates a remote branch with updated flake inputs::

  nix develop
  python update_repository.py


License
=======

The code in this repository is distributed under the conditions of
the MIT license. For the full license text, see the file ``LICENSE``
contained in this repository.

This does not apply to the `workers control app`_ itself, which is
licensed separately under the AGPL-3.0-or-later.


.. _`nix flake`: https://nixos.wiki/wiki/Flakes
.. _`workers control app`: https://github.com/ida-arbeitszeit/workers-control
