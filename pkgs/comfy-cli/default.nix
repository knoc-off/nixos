{
  lib,
  python3Packages,
  fetchPypi,
}:

# comfy-cli is not in nixpkgs. Pinned to a PyPI release; bump version and hash together.
# blake3 and mixpanel are relaxed because nixpkgs is one patch behind blake3 (1.0.8,
# upstream wants >=1.0.9) and on mixpanel 5 (upstream wants <5). semver is relaxed
# because nixpkgs 26.11 has 3.1.0 and upstream pins ~=3.0.2. Remove once they line up.
python3Packages.buildPythonApplication rec {
  pname = "comfy-cli";
  version = "1.26.0";
  pyproject = true;

  src = fetchPypi {
    pname = "comfy_cli";
    inherit version;
    hash = "sha256-eff7OVt3ag5NEiRlyDcvnEeXNZSy+bRkAZaWEyz+dJ0=";
  };

  build-system = [ python3Packages.setuptools ];

  dependencies = with python3Packages; [
    blake3
    certifi
    charset-normalizer
    cookiecutter
    gitpython
    httpx
    imageio-ffmpeg
    mixpanel
    packaging
    pathspec
    posthog
    psutil
    pyyaml
    questionary
    requests
    rich
    ruff
    semver
    tomlkit
    typer
    typing-extensions
    uv
    websocket-client
  ];

  pythonRelaxDeps = [
    "blake3"
    "mixpanel"
    "semver"
  ];

  pythonImportsCheck = [ "comfy_cli" ];

  meta = {
    description = "Command-line tool for ComfyUI installs and the Comfy developer platform";
    homepage = "https://github.com/Comfy-Org/comfy-cli";
    license = lib.licenses.gpl3Only;
    mainProgram = "comfy";
  };
}
