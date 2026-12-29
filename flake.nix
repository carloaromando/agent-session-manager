{
  description = "agent-session-manager";

  outputs = { self }: {
    # An extension of the Emacs package set, not of nixpkgs: the package is
    # built with `trivialBuild' and needs `agent-shell' and `transient', which
    # live in `emacsPackages' and have no top-level counterpart.  Apply it
    # where that scope is, such as the `override' of
    # `emacsWithPackagesFromUsePackage'.
    overlays.emacsPackages = final: prev: {
      agent-session-manager = final.callPackage ./default.nix { };
    };
  };
}
