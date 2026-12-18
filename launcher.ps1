# One sign-in on a fresh Windows 11: the public launcher of a new fleet host (Akirapl/gpw-tracker#4178,
# epic #3458). It is published in an open repository and downloaded alone, because the first command a
# new host needs cannot come from this private one. The profile name is the only parameter a person
# types:
#
#   powershell -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create((Invoke-RestMethod https://raw.githubusercontent.com/Akirapl/00100100/main/launcher.ps1))) -Profile <profile>"
#
# One run does, in order:
#
#   1. self-elevates (the WSL features and the scheduled tasks need administrator rights) and enables
#      the WSL2 features; when Windows needs the reboot that enabling them causes, it registers the
#      run-once task GPW-Launcher-Resume-<profile> at the next logon and stops there, so the run
#      continues by itself after the reboot - the mechanism of infra/hosts/join.ps1 (#4128);
#   2. makes sure the WSL2 distro exists, resolves its Linux user (the existing default one, the first
#      regular account, or one created here from the Windows account name), enables systemd in it and
#      makes that user the distro's default, so the later `wsl -d <Distro>` of the join lands in the
#      same account that holds this host's identity;
#   3. inside the distro installs Tailscale from its official apt repository and logs in with
#      `--advertise-tags=tag:gpw-host` (#4134, #4176): the login URL is printed for the person at the
#      machine - this is the one sign-in that proves the owner - and the run stops unless the device
#      then carries that tag in its own `tailscale status --json`;
#   4. gets this host an identity and a checkout before any of it exists: one single-use `host-updater`
#      enrollment code from the onboarding sidecar `http://donbot-onboard` (`POST /onboard/host`, no
#      token - the sidecar dials the vault instance from its own network namespace, so 127.0.0.1 is the
#      one peer the vault trusts, #4171, #4446, #4449), the exchange at `POST /enroll` on donbot for the
#      node token in `~/.gpw/node-token` (mode 0600), a short-lived `host-updater` installation token at
#      `POST /mint/github` and a `git clone` of this private repository into C:\gpw\gpw-tracker. That
#      is the protocol of infra/hosts/signin.py (#4174), carried inside this file: a host that has no
#      checkout cannot read a private repository, so the first script must be the published one;
#   5. hands over to infra/hosts/join.ps1 from that checkout with the profile named on the command
#      line - the Windows + Linux onboarding itself (#4128), which the updater keeps from then on.
#
# What this file may not contain, because it is published in the open: a token, a key, a password, an
# address or a name of a person, a name of a fleet host. The two fleet details it carries are the donbot
# address over the tailnet and the service name of the onboarding sidecar - an address and a tailnet
# service name, not a credential, and the sidecar serves one route (`/onboard/`) to the tailnet only
# (#4446, #4449). Everything else comes from the run: the enrollment code, the node token and the
# installation token live in memory or in the 0600 node token file, no value of them is printed, written
# into the checkout or put on an argv, and git receives the installation token in its own environment. The
# passwordless sudo drop-in it writes is the WSL2 situation, not a new right: the distro runs beside an
# administrator Windows account, and every installer the join runs needs root inside it with nobody at
# the keyboard. tests/test_fleet_launcher.py fails when this file starts to carry a secret-like string
# or to depend on a file next to it.
#
# 00100100
[CmdletBinding()]
param(
    [string]$Profile = "",     # profile name of this host: infra/hosts/<name>.toml of the checkout (the only parameter)
    [switch]$Resumed           # internal: this run comes from the run-once task registered before the reboot
)

$ErrorActionPreference = "Continue"
$script:Failed = $false

# Addresses and paths of the launcher itself. None of them is a secret: the first one is the public
# copy of this very file (it has to be re-runnable after the reboot and from the elevated child), the
# second is the vault over the tailnet for /enroll and the GitHub mint, the third is the onboarding
# sidecar's own tailnet name (the only place the enrollment code comes from, #4449), the fourth is where
# the checkout lands on the Windows side.
$LauncherUrl = "https://raw.githubusercontent.com/Akirapl/00100100/main/launcher.ps1"
$Vault = "http://100.67.145.91:8096"
$Onboard = "http://donbot-onboard"
$Distro = "Ubuntu"
$CheckoutRoot = Join-Path $env:SystemDrive "gpw\gpw-tracker"

function Say([string]$Text) { Write-Host $Text }
function Step([string]$Title, [string]$Detail) { Say ("[run] {0} - {1}" -f $Title, $Detail) }
function Fail([string]$Title, [string]$Detail) { $script:Failed = $true; Say ("[FAIL] {0} - {1}" -f $Title, $Detail) }
function Manual([string]$Title, [string]$Detail) { Say ("[manual] {0} - {1}" -f $Title, $Detail) }

# A payload for the distro as one command-line word: the text is base64 in the argument, decoded and
# run there, so no newline, quote or `$` of bash or Python has to survive the Windows command line.
function ConvertTo-Payload([string]$Text) {
    [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
}

# Runs bash or python inside the distro as root. `$Payload` is the script text, `$Rest` the shell words
# that follow `bash -s --` (or `python3 -`).
function Invoke-InDistro([string]$Payload, [string]$Rest = "", [string]$AsUser = "", [switch]$Python, [switch]$Live) {
    $decoded = "printf %s '$(ConvertTo-Payload $Payload)' | base64 -d"
    if ($Python) { $command = "$decoded | python3 - $Rest" } else { $command = "$decoded | bash -s -- $Rest" }
    $wslArgs = @("-d", $Distro)
    if ($AsUser) { $wslArgs += @("-u", $AsUser) } else { $wslArgs += @("-u", "root") }
    $wslArgs += @("--", "bash", "-c", $command)
    if ($Live) { & wsl.exe @wslArgs 2>&1 | ForEach-Object { Write-Host "$_" } } else { & wsl.exe @wslArgs }   # -Live: show the output, return only the exit code (an array compared with -ne 0 is always true)
    return $LASTEXITCODE
}

# The run-once resume (#4128 point 3): one task at the next logon, the same launcher and profile plus
# -Resumed, removed when the run finishes so it fires once and never again.
function Register-LauncherResume {
    $inner = "& ([scriptblock]::Create((Invoke-RestMethod $LauncherUrl))) -Profile $Profile -Resumed"
    Step "resume task" "registering the run-once task '$resumeTaskName' (next logon, the same launcher and profile)"
    try {
        $user = "$env:USERDOMAIN\$env:USERNAME"
        $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -ExecutionPolicy Bypass -Command `"$inner`""
        $trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
        Register-ScheduledTask -TaskName $resumeTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description "GPW fleet launcher (Akirapl/gpw-tracker#4178): continues the join after the Windows reboot; removed when the run finishes." -Force | Out-Null
        $registered = Get-ScheduledTask -TaskName $resumeTaskName -ErrorAction Stop
        Step "resume task" "registered and verified: state=$($registered.State) - reboot Windows once now and log in, the run continues by itself"
    } catch {
        Fail "resume task" "could not register or verify '$resumeTaskName': $($_.Exception.Message)"
    }
}

function Remove-LauncherResume {
    if (Get-ScheduledTask -TaskName $resumeTaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $resumeTaskName -Confirm:$false -ErrorAction SilentlyContinue
        Step "resume task" "removed '$resumeTaskName' - the launcher does not run again at the next logon"
    }
}

# 0. The profile name is the only thing the person types, and it names a profile in the checkout. It is
#    a name, not a path: it is validated before it ever reaches a path.
if (-not $Profile) {
    Fail "profile" "-Profile <name> is required, e.g. -Profile <name> (the file infra\hosts\<name>.toml of this checkout)"
    Say "launcher: nothing was done."
    exit 1
}
if ($Profile -notmatch "^[a-z0-9][a-z0-9._-]*$") {
    Fail "profile" "'$Profile' is not a profile name: lowercase letters, digits, dot, dash and underscore"
    Say "launcher: nothing was done."
    exit 1
}
$resumeTaskName = "GPW-Launcher-Resume-$Profile"

# 1. Self-elevation. This file usually arrives as a script block built from the downloaded text, so it
#    has no command path of its own to re-launch: the elevated child downloads the same public address again.
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    $inner = "& ([scriptblock]::Create((Invoke-RestMethod $LauncherUrl))) -Profile $Profile"
    if ($Resumed) { $inner = "$inner -Resumed" }
    Step "elevation" "not elevated - re-launching this launcher elevated with the same arguments"
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -Command `"$inner`"" | Out-Null
    Say "launcher: continue in the elevated window; this one stops here."
    exit 0
}
if ($Resumed) {
    Step "resume" "continuing after the Windows reboot (started by the run-once task '$resumeTaskName')"
}

# 2. The Windows features. Enabling one answers "restart needed": nothing after it can work before the
#    reboot, so the run registers its resume task, asks for the reboot and stops - exactly as
#    infra/hosts/join.ps1 does with bootstrap-wsl.ps1's 3010 (ERROR_SUCCESS_REBOOT_REQUIRED).
$needsReboot = $false
foreach ($feature in @("Microsoft-Windows-Subsystem-Linux", "VirtualMachinePlatform")) {
    $state = (Get-WindowsOptionalFeature -Online -FeatureName $feature).State
    if ($state -eq "Enabled") {
        Step $feature "already enabled"
        continue
    }
    Step $feature "enabling (no restart yet)"
    try {
        Enable-WindowsOptionalFeature -Online -FeatureName $feature -All -NoRestart | Out-Null
        $needsReboot = $true
    } catch {
        Fail $feature "could not be enabled: $($_.Exception.Message) - if it refuses, turn on CPU virtualisation (Intel VT-x / AMD SVM) in BIOS/UEFI"
    }
}
if ($needsReboot) {
    Register-LauncherResume
    Manual "Windows reboot" "reboot Windows once now and log in; the run-once task '$resumeTaskName' continues this launcher with the same profile"
    Say "launcher: Windows needs a reboot for the features just enabled - nothing was changed inside the distro yet."
    exit 0
}

# 3. The distro: installed here without a prompt when it is missing (--no-launch leaves the start to
#    this script, which needs no interactive Ubuntu setup), then its Linux user and systemd.
$distros = (& wsl.exe -l -q 2>$null) -split "`r?`n" | ForEach-Object { $_ -replace "`0", "" } | Where-Object { $_.Trim() }
if ($Distro -notin $distros) {
    Step "$Distro distro" "missing - installing it: wsl.exe --install -d $Distro --no-launch"
    & wsl.exe --install -d $Distro --no-launch
    if ($LASTEXITCODE -ne 0) {
        Fail "$Distro distro" "wsl.exe --install exited with $LASTEXITCODE - install the distro from the Microsoft Store or run this launcher again and read the output above"
        Say "launcher: nothing was done inside the distro."
        exit 1
    }
} else {
    Step "$Distro distro" "registered"
}

# The Linux user of this distro: the one the distro already defaults to, else its first regular
# account, else one created from the Windows account name (lowercased to a legal Linux login). The
# payload answers `linux_user=<name>` and is idempotent, so a second run keeps the user it found.
$userSetup = @'
set -eu
want="$1"
conf=/etc/wsl.conf
user=""
if [ -f "$conf" ]; then
  user=$(sed -n 's/^[[:space:]]*default[[:space:]]*=[[:space:]]*\([A-Za-z0-9._-]*\).*/\1/p' "$conf" | head -1)
fi
if [ -z "$user" ]; then
  user=$(getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ {print $1; exit}')
fi
created=0
if [ -z "$user" ]; then
  user="$want"
  if ! getent passwd "$user" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash "$user"
    created=1
  fi
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$user" > /etc/sudoers.d/90-gpw-launcher
  chmod 0440 /etc/sudoers.d/90-gpw-launcher
fi
touch "$conf"
grep -q '^\[boot\]' "$conf" || printf '[boot]\n' >> "$conf"
grep -q '^[[:space:]]*systemd[[:space:]]*=' "$conf" || sed -i '/^\[boot\]/a systemd=true' "$conf"
if [ "$created" -eq 1 ]; then
  grep -q '^\[user\]' "$conf" || printf '\n[user]\n' >> "$conf"
  grep -q '^[[:space:]]*default[[:space:]]*=' "$conf" || sed -i "/^\[user\]/a default=$user" "$conf"
fi
printf 'linux_user=%s created=%s\n' "$user" "$created"
'@
$linuxName = ($env:USERNAME.ToLowerInvariant() -replace "[^a-z0-9._-]", "_")
if (-not $linuxName -or $linuxName -notmatch "^[a-z0-9]") { $linuxName = "gpw" }
if ($linuxName.Length -gt 30) { $linuxName = $linuxName.Substring(0, 30) }
Step "Linux user" "resolving the distro's account (creating '$linuxName' only when the distro has none)"
$answered = (Invoke-InDistro -Payload $userSetup -Rest $linuxName 2>&1 | ForEach-Object { "$_" })
$linuxUser = ($answered | Where-Object { $_ -match "^linux_user=" } | Select-Object -First 1) -replace "^linux_user=", "" -split " " | Select-Object -First 1
if (-not $linuxUser) {
    Fail "Linux user" "the distro did not answer with a user name ($($answered -join ' ' -replace "\s+", ' '))"
    Say "launcher: nothing was done inside the distro."
    exit 1
}
Step "Linux user" "$linuxUser (the distro's default account; it holds this host's node token)"
# systemd and the default user take effect after a restart of the distro, not of Windows.
& wsl.exe --terminate $Distro 2>$null | Out-Null

# 4. Tailscale: the official apt repository (the codename is computed inside the distro, never expanded
#    in a nested quoted command - the lesson of #3898) and the one login that proves the owner.
$tailscaleSetup = @'
set -eu
if command -v tailscale >/dev/null 2>&1 && [ -f /etc/apt/sources.list.d/tailscale.list ]; then
  echo "tailscale: package and apt source already present"
else
  . /etc/os-release
  suite="${VERSION_CODENAME:?/etc/os-release carries no VERSION_CODENAME}"
  install -m 0755 -d /usr/share/keyrings
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${suite}.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg
  chmod a+r /usr/share/keyrings/tailscale-archive-keyring.gpg
  curl -fsSL "https://pkgs.tailscale.com/stable/ubuntu/${suite}.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list
  if ! apt-get update; then
    rm -f /etc/apt/sources.list.d/tailscale.list
    echo "tailscale: apt-get update failed with the new source - removed it again, so it cannot break later updates" >&2
    exit 1
  fi
  apt-get install -y tailscale
fi
command -v git >/dev/null 2>&1 || apt-get install -y git
systemctl enable --now tailscaled
tailscale version >/dev/null
echo "tailscale: $(tailscale version | head -1) ready"
'@
if ((Invoke-InDistro -Payload $tailscaleSetup -Live) -ne 0) {
    Fail "Tailscale" "the install inside $Distro failed (its output is above); nothing was enrolled"
    Say "launcher: fix what it named and run this launcher again with the same profile."
    Remove-LauncherResume
    exit 1
}
Step "Tailscale" "installed and the daemon is up"

# The login itself: `tailscale up` prints the authorisation URL for the person at this machine and
# waits for it. The tag is the fleet's host tag, and the run fails closed when the device does not
# carry it afterwards - an untagged host reaches the vault as an unapproved caller (#4176).
$tailscaleLogin = @'
set -eu
tag="tag:gpw-host"
if tailscale status --json >/dev/null 2>&1; then
  echo "tailscale: this host is already logged in"
else
  echo "tailscale: open the URL printed next to authenticate this host as $tag (the one sign-in of the join)"
fi
tailscale up --advertise-tags="$tag" || true
tags=$(tailscale status --json | python3 -c 'import json,sys; self_=(json.load(sys.stdin).get("Self") or {}); print(" ".join(self_.get("Tags") or []))')
case " $tags " in
  *" $tag "*) echo "tailscale: this host carries $tag" ;;
  *)
    echo "tailscale: this host does not carry $tag (tags: ${tags:-none}) - the login must be repeated with the tag, and the tag has to be allowed for this account in the tailnet policy" >&2
    exit 1
    ;;
esac
'@
if ((Invoke-InDistro -Payload $tailscaleLogin -Live) -ne 0) {
    Fail "Tailscale login" "this host is not logged in to the tailnet as tag:gpw-host, so the vault cannot recognise it"
    Say "launcher: fix the login above and run the launcher again with the same profile."
    Remove-LauncherResume
    exit 1
}
Step "Tailscale login" "logged in as tag:gpw-host"

# 5. Identity and checkout: the protocol of infra/hosts/signin.py (#4174), carried here because no
#    checkout exists yet. Only the enrollment code comes from the onboarding sidecar; the exchange and the
#    GitHub mint keep the donbot address (#4449). The payload's seams (`send`, `shell`, `say`, `warn`) are
#    what the test replaces.
$identity = @'
"""Identity and checkout for a host that has nothing yet (Akirapl/gpw-tracker#4178, #4449, epic #3458)."""
from __future__ import annotations

import argparse
import base64
import json
import os
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ONBOARD_PATH = "/onboard/host"     # #4172: the vault mints one code for the calling host
ONBOARD_URL = "http://donbot-onboard"   # #4449: the sidecar in the vault's namespace, not the donbot address
ENROLL_PATH = "/enroll"
MINT_PATH = "/mint/github"
ROLE = "host-updater"              # the fleet identity of a host (infra/gh-apps/manifests.json)
TOKEN_PATH = "~/.gpw/node-token"   # the path infra/hosts/bootstrap.py and the updaters read
CHECKOUT_PATH = "~/gpw-tracker"    # where the launcher clones when nobody names a place
ORIGIN = "https://github.com/Akirapl/gpw-tracker.git"
BRANCH = "main"
KEEP = 300                         # characters of git stderr a message may carry


class Refused(RuntimeError):
    """A refusal or a failure; the message never carries a code, a token or a key."""


def post(url: str, token: str | None, body: dict, timeout: float = 20.0) -> tuple[int, dict]:
    """One JSON POST as `(status, answer)`; the transport seam a test replaces."""
    headers = {"Content-Type": "application/json"}
    if token:
        headers["X-Token"] = token
    request = urllib.request.Request(url, data=json.dumps(body).encode(), method="POST", headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            return int(answer.status), json.loads(answer.read() or b"{}")
    except urllib.error.HTTPError as error:
        return int(error.code), {}
    except (OSError, ValueError) as error:
        raise Refused(f"donbot unreachable at {url} ({type(error).__name__})") from None


def write_private(path: Path, text: str) -> None:
    """Writes `text` to `path` atomically with mode 0600, in a directory only this user may read."""
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = path.with_name(f"{path.name}.{os.getpid()}.new")
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as handle:
        handle.write(text)
    os.replace(tmp, path)


def onboard_code(url: str, send=post) -> str:
    """One single-use `host-updater` enrollment code, minted through the onboarding sidecar (#4449).

    The request goes to the sidecar's own tailnet name, never to the donbot address of the other two
    steps: the sidecar shares the network namespace of the vault instance, so the route is reached from
    127.0.0.1, the only peer `DONBOT_ONBOARD_PROXY` trusts (#4171, #4172, #4446).
    """
    try:
        status, answer = send(f"{url}{ONBOARD_PATH}", None, {})
    except Refused as error:
        raise Refused(
            f"{error}; this host has to resolve the tailnet name in {url} (MagicDNS) and the "
            f"onboarding sidecar has to be up (#4446)") from None
    code = str((answer or {}).get("code") or "").strip()
    if status != 200 or not code:
        raise Refused(
            f"the onboarding sidecar refused to mint an enrollment code (HTTP {status}) at {url}: the "
            f"tailnet-gated {ONBOARD_PATH} route must be deployed behind it (#4172, #4446) and this host "
            "must reach that name over the tailnet; nothing was enrolled")
    return code


def enroll(url: str, code: str, out: Path, send=post) -> dict:
    """Exchanges the code for this machine's node token in `out` (0600); the answer without the token."""
    status, answer = send(f"{url}{ENROLL_PATH}", None, {"code": code})
    token = str((answer or {}).get("token") or "")
    if status != 200 or not token:
        raise Refused(f"enrollment code refused (HTTP {status}); it is single use and lives 15 minutes")
    write_private(out, token + "\n")
    return {key: value for key, value in answer.items() if key != "token"}


def github_token(url: str, node_token: str, send=post, task: str = "") -> str:
    """A short-lived `host-updater` installation token, minted with the node identity of this host."""
    body = {"role": ROLE}
    if task:
        body["task"] = task
    status, answer = send(f"{url}{MINT_PATH}", node_token, body)
    token = str((answer or {}).get("token") or "")
    if status != 200 or not token:
        raise Refused(f"the vault refused the GitHub token (HTTP {status})")
    return token


def basic_header(token: str) -> str:
    """`AUTHORIZATION: basic ...` for git, the form a GitHub App installation token needs."""
    return "AUTHORIZATION: basic " + base64.b64encode(f"x-access-token:{token}".encode()).decode()


def git_env(token: str) -> dict:
    """The environment of one git call: the token in `GIT_CONFIG_*`, nothing on argv or on disk."""
    env = {"PATH": os.environ.get("PATH", ""), "HOME": os.environ.get("HOME", ""),
           "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}
    if token:
        env.update({"GIT_CONFIG_COUNT": "1",
                    "GIT_CONFIG_KEY_0": "http.https://github.com/.extraheader",
                    "GIT_CONFIG_VALUE_0": basic_header(token)})
    return env


def clone(origin: str, dest: Path, token: str, branch: str = BRANCH, shell=None) -> bool:
    """`git clone` of the private repository into `dest`; False when a checkout was already there."""
    shell = shell or subprocess.run
    dest = Path(dest)
    if (dest / ".git").exists():
        return False
    dest.parent.mkdir(parents=True, exist_ok=True)
    result = shell(["git", "clone", "--branch", branch, "--single-branch", origin, str(dest)],
                   env=git_env(token), cwd=str(dest.parent))
    if getattr(result, "returncode", 1) != 0:
        output = ((getattr(result, "stderr", "") or getattr(result, "stdout", "")) or "").strip()
        if token:
            output = output.replace(token, "***").replace(basic_header(token), "***")
        raise Refused(f"git clone failed: {output[-KEEP:]}")
    return True


def main(argv: list[str] | None = None, env: dict | None = None, send=post, shell=None, say=print,
         warn=None) -> int:
    """The identity and the checkout, in order; 0 on success and 1 on a refusal."""
    warn = warn or (lambda text: print(text, file=sys.stderr))
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(prog="launcher-identity", description=__doc__.splitlines()[0])
    parser.add_argument("--donbot-url", required=True, help="the vault address over the tailnet")
    parser.add_argument("--onboard-url", default=ONBOARD_URL,
                        help=f"the onboarding sidecar (default {ONBOARD_URL})")
    parser.add_argument("--checkout", default=CHECKOUT_PATH)
    parser.add_argument("--origin", default=ORIGIN)
    parser.add_argument("--branch", default=BRANCH)
    args = parser.parse_args(argv)
    checkout = Path(os.path.expanduser(args.checkout))
    url = str(args.donbot_url or "").strip().rstrip("/")
    onboard = str(args.onboard_url or "").strip().rstrip("/")
    token_file = Path(os.path.expanduser(str(env.get("GPW_NODE_TOKEN_FILE") or TOKEN_PATH)))
    try:
        if not url:
            raise Refused("no vault address: the launcher passes --donbot-url")
        if not onboard:
            raise Refused("no onboarding sidecar address: the launcher passes --onboard-url")
        if token_file.exists():
            say(f"identity: this host already holds a node token ({token_file}) - no enrollment needed")
        else:
            code = onboard_code(onboard, send=send)
            try:
                done = enroll(url, code, token_file, send=send)
            finally:
                code = ""           # the code is single use; it does not outlive the exchange
            say(f"identity: enrolled {done.get('name') or 'this host'}; the node token is in "
                f"{token_file} (mode 0600) and its value was never printed")
        if (checkout / ".git").exists():
            say(f"identity: checkout already present at {checkout} - nothing to clone")
            return 0
        node_token = token_file.read_text(encoding="utf-8").strip()
        if not node_token:
            raise Refused(f"the node token file {token_file} is empty")
        add_token = github_token(url, node_token, send=send, task="launcher:host")
        try:
            clone(args.origin, checkout, add_token, args.branch, shell=shell)
        finally:
            add_token = ""          # a short-lived token: it dies with this run
        say(f"identity: cloned {args.origin} (branch {args.branch}) into {checkout}; the installation "
            "token was not written anywhere")
        return 0
    except Refused as error:
        warn(f"identity: {error}")
        return 1
    except OSError as error:
        warn(f"identity: {type(error).__name__}: {error}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
'@
$checkoutLinux = "/mnt/" + ($CheckoutRoot.Substring(0, 1).ToLowerInvariant()) + "/gpw/gpw-tracker"
Step "identity + checkout" "inside $Distro as $linuxUser`: mint the code at $Onboard, enroll at $Vault, clone into $checkoutLinux"
if ((Invoke-InDistro -Payload $identity -Rest "--donbot-url $Vault --onboard-url $Onboard --checkout $checkoutLinux" -AsUser $linuxUser -Python -Live) -ne 0) {
    Fail "identity + checkout" "the host did not get a checkout at $CheckoutRoot (its output is above) - fix what it named and run the launcher again"
    Remove-LauncherResume
    Say "launcher: unfinished checks above."
    exit 1
}

# 6. The handover: the checkout's own entry command does the rest of the join (the Windows side again,
#    systemd, the auto-start task, Docker Engine, the enrollment of bootstrap.py, the CI runners and
#    the worker kit), so this launcher deliberately repeats none of it.
$joinScript = Join-Path $CheckoutRoot "infra\hosts\join.ps1"
$profilePath = Join-Path $CheckoutRoot "infra\hosts\$Profile.toml"
if (-not (Test-Path -LiteralPath $profilePath -PathType Leaf)) {
    Fail "profile" "no $profilePath in the fresh checkout - the profile name '$Profile' does not exist in this repository"
    Manual "next step" "run this launcher again with a profile that exists in infra\hosts\ (the file '<name>.toml')"
    Remove-LauncherResume
    Say "launcher: the host has an identity and a checkout, but no profile to join with."
    exit 1
}
Step "handover" "join.ps1 -Profile $profilePath -Checkout $checkoutLinux"
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $joinScript -Profile $profilePath -Checkout $checkoutLinux
$joinCode = $LASTEXITCODE

# 7. Whatever the join achieved, the run-once task must not fire again at a later logon.
Remove-LauncherResume
if ($joinCode -ne 0) {
    Fail "join" "join.ps1 exited with $joinCode (its output is above) - fix what it named and run the launcher again"
}
if ($script:Failed) {
    Say "launcher: unfinished checks above."
    exit 1
}
Say "launcher: $Profile joined ($Distro) - verify it in the ops room (/ops $Profile status)."
exit 0
