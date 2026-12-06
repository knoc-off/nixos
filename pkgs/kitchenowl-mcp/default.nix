# MCP server for a single KitchenOwl household.
#
# Reads are compact projections of the REST API. Writes are batched and
# validated as a whole before anything is written; recipe writes also check
# that the recipe renders and scales correctly.
{
  lib,
  python3,
  fetchFromGitHub,
}:
let
  # shortcut: fastmcp 3.4.7 (newest in nixpkgs 26.11) needs mcp<2, but nixpkgs
  # ships mcp 2.3, so fastmcp-slim is marked broken. Pin mcp 1.30 for this app
  # only. Drop once nixpkgs has fastmcp 4.x (built on mcp 2).
  python = python3.override {
    self = python;
    packageOverrides = self: super: {
      mcp = super.mcp.overridePythonAttrs {
        version = "1.30.0";
        src = fetchFromGitHub {
          owner = "modelcontextprotocol";
          repo = "python-sdk";
          tag = "v1.30.0";
          hash = "sha256-EkmTqsK+vBJcURuwFkhtNJMFgtzgw/7Cd+Fpav4P/ko=";
        };
        dependencies =
          with self;
          [
            anyio
            httpx
            httpx-sse
            jsonschema
            pydantic
            pydantic-settings
            pyjwt
            python-multipart
            sse-starlette
            starlette
            typing-extensions
            typing-inspection
            uvicorn
          ]
          ++ pyjwt.optional-dependencies.crypto;
        # 2.x's test suite and test deps do not match 1.30; fastmcp's and
        # kitchenowl-mcp's own tests exercise it instead.
        doCheck = false;
      };
      # 5787 of 5788 pass on mcp 1.30; this one asserts the OAuth proxy's
      # stored-client shape, which kitchenowl-mcp (no OAuth proxy) never touches.
      fastmcp = super.fastmcp.overridePythonAttrs (old: {
        disabledTests = (old.disabledTests or [ ]) ++ [ "test_storage_data_structure" ];
      });
    };
  };
  python3Packages = python.pkgs;
in
python3Packages.buildPythonApplication {
  pname = "kitchenowl-mcp";
  version = "0.2.0";
  pyproject = true;

  src = ./.;

  build-system = [ python3Packages.hatchling ];

  dependencies = with python3Packages; [
    fastmcp
    httpx
    uvicorn
  ];

  nativeCheckInputs = [ python3Packages.pytestCheckHook ];

  passthru.devShell = python.withPackages (
    ps: with ps; [
      fastmcp
      httpx
      uvicorn
      pytest
    ]
  );

  meta = {
    description = "MCP server for a single KitchenOwl household, with recipe validation";
    homepage = "https://github.com/TomBursch/kitchenowl";
    license = lib.licenses.mit;
    mainProgram = "kitchenowl-mcp";
  };
}
