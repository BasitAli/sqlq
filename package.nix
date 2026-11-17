{ writers, python3Packages }:

# The query tool. Reads its config from the `sqlq` systemd credential, which only the
# per-query unit started by module.nix receives; sqlq.py documents the read-only layers.
writers.writePython3Bin "sqlq" {
  libraries = [ python3Packages.psycopg ];
  flakeIgnore = [ "E501" ];
} (builtins.readFile ./sqlq.py)
