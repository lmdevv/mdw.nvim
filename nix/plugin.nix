{
  lib,
  pkgs,
  self,
}:
pkgs.vimUtils.buildVimPlugin {
  pname = "mdw-nvim";
  version = "0.2.0";
  src = lib.cleanSourceWith {
    src = self;
    filter =
      path: type:
      baseNameOf path != ".scratch"
      && !(type == "directory" && baseNameOf path == "graph")
      && lib.cleanSourceFilter path type;
  };
  doCheck = false;
}
