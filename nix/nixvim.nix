{ self }:
{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.plugins.mdw;
  plugin = import ./plugin.nix { inherit lib pkgs self; };
  graphEnabled = (cfg.settings.graph.enabled or false) == true;
  graphPkg = self.packages.${pkgs.stdenv.hostPlatform.system}.graph;
  toLua =
    value:
    if lib ? nixvim && lib.nixvim ? toLuaObject then
      lib.nixvim.toLuaObject value
    else
      throw "Import mdw.nixvimModules.default from a NixVim configuration.";
in
{
  options.plugins.mdw = {
    enable = lib.mkEnableOption "mdw.nvim";

    settings = lib.mkOption {
      type = lib.types.attrs;
      default = { };
      example = {
        search.picker = "auto";
        format.format_on_save = false;
        graph.enabled = true;
      };
      description = "Argument passed to require(\"mdw\").setup().";
    };

    extraPackages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ pkgs.rumdl ]";
      description = ''
        Packages added to Neovim's PATH. Use this for rumdl, git, or the
        Obsidian CLI. mdw does not download them on its own. When
        settings.graph.enabled = true, mdw-graph is added automatically.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    extraPlugins = [ plugin ];
    extraPackages = cfg.extraPackages ++ lib.optional graphEnabled graphPkg;
    extraConfigLua = ''
      require("mdw").setup(${toLua cfg.settings})
    '';
  };
}
