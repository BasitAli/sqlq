let
  pkgs = (builtins.getFlake "nixpkgs").legacyPackages.${builtins.currentSystem};
in
pkgs.mkShell {
  packages = [
    pkgs.postgresql
    (pkgs.python3.withPackages (ps: [ ps.psycopg ]))
  ];
}
