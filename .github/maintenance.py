import base64
import json
import os
import re
from pathlib import Path
from urllib.parse import quote, urlencode
from urllib.request import Request, urlopen


repository = os.environ["GITHUB_REPOSITORY"]
default_branch = os.environ["DEFAULT_BRANCH"]
repo_api = f"/repos/{repository}"
repo_url = f"https://github.com/{repository}"


def github(path, **query):
    api_url = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    url = f"{api_url}{path}"
    if query:
        url += f"?{urlencode(query)}"
    headers = {"Accept": "application/vnd.github+json"}
    if path.startswith(f"{repo_api}/") and (token := os.getenv("GH_TOKEN")):
        headers["Authorization"] = f"Bearer {token}"
    with urlopen(Request(url, headers=headers), timeout=30) as response:
        return json.load(response)


print("# Maintenance report")
print("\n## GitHub Actions")
workflows = sorted(Path(".github/workflows").glob("*.yml"))
workflow_text = "\n".join(path.read_text() for path in workflows)
actions = re.findall(
    r"^\s*-\s+uses:\s*([\w.-]+/[\w.-]+)@([^\s#]+)", workflow_text, re.M
)
for action, ref in sorted(set(actions)):
    latest = github(f"/repos/{action}/releases/latest")
    tag = latest["tag_name"]
    up_to_date = tag == ref or tag.startswith(f"{ref}.")
    metadata = github(f"/repos/{action}/contents/action.yml", ref=ref)
    manifest = base64.b64decode(metadata["content"]).decode()
    runtime = re.search(r"^\s+using:\s*['\"]?([\w-]+)", manifest, re.M)
    version_status = "current" if up_to_date else "review update"
    runtime_status = runtime[1] if runtime else "unknown runtime"
    if runtime_status in {"node12", "node16", "node20"}:
        runtime_status += " is retired"
    print(
        f"- `{action}@{ref}` uses {runtime_status}. "
        f"Latest is [{tag}]({latest['html_url']}). {version_status.capitalize()}."
    )

print("\n## Nix")
nixpkgs = json.loads(Path("flake.lock").read_text())["nodes"]["nixpkgs"]
upstream = nixpkgs["original"]
nixpkgs_repo = f"{upstream['owner']}/{upstream['repo']}"
nixpkgs_branch = upstream["ref"]
locked = nixpkgs["locked"]["rev"]
head = github(f"/repos/{nixpkgs_repo}/commits/{quote(nixpkgs_branch, safe='')}")
latest_rev = head["sha"]
if locked == latest_rev:
    print(f"- The `nixpkgs` pin is current at [`{locked[:7]}`]({head['html_url']}).")
else:
    compare = f"https://github.com/{nixpkgs_repo}/compare/{locked}...{latest_rev}"
    print(f"- The `nixpkgs` pin can move from [`{locked[:7]}` to `{latest_rev[:7]}`]({compare}).")

print("\n## Neovim CI")
ci = Path(".github/workflows/ci.yml").read_text()
matrix = re.search(r"^\s+neovim:\s*\[([^\n\]]+)\]", ci, re.M)
help_text = Path("doc/mdw.txt").read_text()
minimum = re.search(r"^Neovim (\d+\.\d+(?:\.\d+)?) or newer\.", help_text, re.M)
latest = github("/repos/neovim/neovim/releases/latest")
if matrix:
    versions = [value.strip(" '\"") for value in matrix[1].split(",")]
    print("- CI tests " + " and ".join(f"`{version}`" for version in versions) + ".")
    if minimum:
        minimum_version = f"v{minimum[1]}"
        if minimum[1].count(".") == 1:
            minimum_version += ".0"
        if minimum_version not in versions:
            print(f"- Review CI coverage for the documented minimum `{minimum_version}`.")
else:
    print("- Review the Neovim matrix in `.github/workflows/ci.yml`.")
print(f"- Latest stable Neovim is [{latest['tag_name']}]({latest['html_url']}).")
ci_runs = github(
    f"{repo_api}/actions/workflows/ci.yml/runs",
    branch=default_branch,
    status="completed",
    per_page=1,
)
if ci_runs["workflow_runs"]:
    run = ci_runs["workflow_runs"][0]
    print(
        f"- Latest completed CI run on `{default_branch}` returned "
        f"[{run['conclusion']}]({run['html_url']})."
    )
else:
    print(f"- No completed CI runs on `{default_branch}`.")

print("\n## Releases and pull requests")
tags = github(f"{repo_api}/tags", per_page=1)
releases = github(f"{repo_api}/releases", per_page=10)
published = next(
    (item for item in releases if not item["draft"] and not item["prerelease"]), None
)
if tags:
    newest_tag = tags[0]["name"]
    print(f"- Newest tag [`{newest_tag}`]({repo_url}/tree/{quote(newest_tag, safe='')}).")
if published:
    print(
        f"- The most recent published stable release is "
        f"[{published['tag_name']}]({published['html_url']})."
    )
else:
    print("- No published stable releases in the latest ten release entries.")
pulls = github(f"{repo_api}/pulls", state="open", base=default_branch, per_page=1)
if pulls:
    query = urlencode({"q": f"is:pr is:open base:{default_branch}"})
    print(f"- [Open pull requests]({repo_url}/pulls?{query}).")
else:
    print(f"- No open pull requests targeting `{default_branch}`.")
