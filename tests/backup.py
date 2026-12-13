def psql(query: str) -> str:
    return machine.succeed(
        f'sudo -u arbeitszeitapp psql --no-align --tuples-only arbeitszeitapp -c "{query}"'
    ).strip()


machine.wait_for_unit("multi-user.target")
machine.wait_for_unit("uwsgi.service")
machine.wait_for_open_port(80)
assert "Workers Control" in machine.succeed("curl -fL localhost/")

psql("CREATE TABLE backup_marker (value text)")
psql("INSERT INTO backup_marker VALUES ('made before backup')")
alembic_version = psql("SELECT version_num FROM alembic_version")
assert alembic_version, "database migrations should have run"
secret_key = machine.succeed("cat /var/lib/arbeitszeitapp/secret_key")

# Starting the backup tool must create a fresh dump first
machine.succeed("systemctl start fake-backup-tool.service")
for name in ["database.dump", "secret_key", "password_salt"]:
    machine.succeed(f"test -s /var/backup/workers-control/{name}")
machine.fail("sudo -u nobody ls /var/backup/workers-control")

# Simulate a backup restored from external storage into a directory
# that only root can read
machine.succeed("cp -a /var/backup/workers-control /root/restore-src")
machine.succeed("chown -R root:root /root/restore-src")

# Lose all state
machine.succeed("systemctl stop uwsgi.service workers-control-email-worker.service")
machine.succeed("sudo -u postgres dropdb arbeitszeitapp")
machine.succeed("sudo -u postgres createdb -O arbeitszeitapp arbeitszeitapp")
machine.succeed(
    "rm /var/lib/arbeitszeitapp/secret_key /var/lib/arbeitszeitapp/password_salt"
)

machine.succeed("workers-control-restore /root/restore-src")

assert psql("SELECT value FROM backup_marker") == "made before backup"
assert psql("SELECT version_num FROM alembic_version") == alembic_version
assert machine.succeed("cat /var/lib/arbeitszeitapp/secret_key") == secret_key
machine.wait_for_unit("uwsgi.service")
machine.wait_for_unit("workers-control-email-worker.service")
assert "Workers Control" in machine.succeed("curl -fL localhost/")
