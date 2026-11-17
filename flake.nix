{
  description = "sqlq: read-only SQL for agents, with credentials agents cannot read";

  # No inputs: the module builds with the host's nixpkgs.
  outputs =
    { self }:
    {
      nixosModules.default = ./module.nix;
    };
}
